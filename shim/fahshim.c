// fahshim: loaded by a converted CPU core in place of libSystem (which it
// re-exports). It lets the core, written as a stand-alone process, run inside the app:
//  - exit()/abort() on the core thread jump back to fahshim_run() instead of killing the app
//  - signal handlers the core installs are recorded, not installed process-wide; the app
//    stops the core by calling the recorded SIGINT handler (core checkpoints and exits)
//  - nice()/setpriority() of the whole process are ignored (they would slow the app's interface)
//  - Gestalt() (macOS CoreServices) is provided for the core's OS version report
//  - the step the core is at can be read while it runs (core2dylib makes it leave it in memory)
//  - next to a GPU unit, the core's threads sleep instead of spinning while they wait for each other
//  - the core can run any number of times in one process: dyld loads it once (with its static
//    initializers disabled by core2dylib), the shim saves its pristine __DATA segment, and
//    before every run restores it and runs the initializers itself. Exit handlers the core
//    registers (atexit/__cxa_atexit) are kept per run and run when the core exits, as they
//    would at the end of a real process (this also shuts down its OpenMP thread pool).
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
#include <errno.h>
#include <dlfcn.h>
#include <pthread.h>
#include <sys/sysctl.h>
#include <sys/resource.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread/qos.h>
#include <mach/mach.h>
#include <time.h>

#define EXPORT __attribute__((visibility("default")))

typedef void (*fahshim_log_fn)(int level, const char *msg);
static fahshim_log_fn g_log;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_t g_core_thread;
static volatile int g_core_running;
static sigjmp_buf g_core_jmp;
static volatile int g_exit_code;
static volatile int g_exit_how; // 0 none, 1 exit, 2 abort, 3 return

#define NSIGS 32
static struct sigaction g_handlers[NSIGS];
static int g_has_handler[NSIGS];

static void slog(int level, const char *fmt, ...) {
  char buf[1024];
  va_list ap; va_start(ap, fmt); vsnprintf(buf, sizeof(buf), fmt, ap); va_end(ap);
  if (g_log) g_log(level, buf);
  else fprintf(stderr, "fahshim: %s\n", buf);
}

static void *real_sym(const char *name) {
  static void *libsys;
  if (!libsys) libsys = dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOW | RTLD_NOLOAD);
  if (!libsys) libsys = dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOW);
  return dlsym(libsys, name);
}

static int on_core_thread(void) {
  return g_core_running && pthread_equal(pthread_self(), g_core_thread);
}

// ---------------------------------------------------------------- exit handlers
typedef struct { void (*fn)(void *); void *arg; int plain; } exit_handler;
static exit_handler *g_atexit;
static size_t g_natexit, g_capatexit;

static int add_exit_handler(void (*fn)(void *), void *arg, int plain) {
  pthread_mutex_lock(&g_lock);
  if (g_natexit == g_capatexit) {
    size_t cap = g_capatexit ? g_capatexit * 2 : 64;
    exit_handler *n = realloc(g_atexit, cap * sizeof(*n));
    if (!n) { pthread_mutex_unlock(&g_lock); return -1; }
    g_atexit = n; g_capatexit = cap;
  }
  g_atexit[g_natexit++] = (exit_handler){fn, arg, plain};
  pthread_mutex_unlock(&g_lock);
  return 0;
}

// Only the core binds to these (its libSystem is this shim), so every call is the core's.
EXPORT int __cxa_atexit(void (*fn)(void *), void *arg, void *dso) {
  (void)dso;
  return add_exit_handler(fn, arg, 0);
}
EXPORT int atexit(void (*fn)(void)) { return add_exit_handler((void (*)(void *))fn, NULL, 1); }

// ---------------------------------------------------------------- core threads
// Every thread the core starts goes through here (its libSystem is this shim). We keep a
// send right to each one for the CPU limiter below.
#define MAX_CORE_THREADS 256
static mach_port_t g_threads[MAX_CORE_THREADS];
static pthread_t g_pthreads[MAX_CORE_THREADS];
static volatile int g_nthreads;

// Priority: while the GPU works, iOS keeps what the app runs off the performance cores. Threads with a fixed priority, as
// games use for those that must not wait, do get them: iOS fills those cores with such threads first, puts the ones that
// are left on efficiency cores, and moves them over as soon as a performance core has nothing to do. The core gives all
// of its threads the same work, so all of them need it: the others would hold up the ones on performance cores. There
// is no way back from a fixed priority until the core starts again.
enum { FIXED_PRIORITY = 47 };   // the lowest that iOS treats so
static volatile int g_fixed;
static pthread_mutex_t g_priority_lock = PTHREAD_MUTEX_INITIALIZER;

static void fix_priority(int i) {   // with g_priority_lock held
  struct sched_param p = {.sched_priority = FIXED_PRIORITY};
  int rc = pthread_setschedparam(g_pthreads[i], SCHED_RR, &p);
  if (rc && rc != ESRCH) slog(2, "fixed priority of core thread %d: error %d", i, rc);   // ESRCH: it has ended
}

static void register_thread(void) {
  pthread_mutex_lock(&g_priority_lock);
  int i = g_nthreads;
  if (i < MAX_CORE_THREADS) {
    g_threads[i] = mach_thread_self(); // +1 send right, ours
    g_pthreads[i] = pthread_self();
    g_nthreads = i + 1;
    if (g_fixed) fix_priority(i);
  }
  pthread_mutex_unlock(&g_priority_lock);
}

static void forget_threads(void) {
  pthread_mutex_lock(&g_priority_lock);
  for (int i = 0; i < g_nthreads; i++) mach_port_deallocate(mach_task_self(), g_threads[i]);
  g_nthreads = 0;
  pthread_mutex_unlock(&g_priority_lock);
}

typedef struct { void *(*fn)(void *); void *arg; } thread_tramp;

static void *thread_trampoline(void *p) {
  thread_tramp t = *(thread_tramp *)p;
  free(p);
  register_thread();
  return t.fn(t.arg);
}

static int (*real_pthread_create)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);

EXPORT int pthread_create(pthread_t *th, const pthread_attr_t *attr, void *(*fn)(void *), void *arg) {
  if (!real_pthread_create)
    real_pthread_create = (int (*)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *))real_sym("pthread_create");
  if (!g_core_running) return real_pthread_create(th, attr, fn, arg);
  thread_tramp *t = malloc(sizeof(*t));
  if (!t) return real_pthread_create(th, attr, fn, arg);
  t->fn = fn; t->arg = arg;
  int rc = real_pthread_create(th, attr, thread_trampoline, t);
  if (rc) free(t);
  return rc;
}

// ---------------------------------------------------------------- waiting
// The core's threads split up every step and wait for each other many times in it. LLVM's OpenMP spins meanwhile, for
// up to 200 ms, and calls sched_yield() all the time. On iOS that puts the thread behind everything else that wants
// the core, for up to 10 ms, and the threads that feed the GPU want one 3000 times a second. So next to a GPU unit a
// thread spins for 1 ms without yielding, and then sleeps until the others are done.
static volatile int g_sparing;

EXPORT int sched_yield(void) {
  static int (*real)(void);
  if (g_sparing) return 0;
  if (!real) real = (int (*)(void))real_sym("sched_yield");
  return real();
}

// Where OpenMP looks for its settings, when it starts
EXPORT char ***_NSGetEnviron(void) {
  static char *sparing[] = {"KMP_BLOCKTIME=1", NULL}, **env = sparing;
  static char ***(*real)(void);
  if (g_sparing) return &env;
  if (!real) real = (char ***(*)(void))real_sym("_NSGetEnviron");
  return real();
}

// ---------------------------------------------------------------- CPU limiter
// Duty cycle: in every 200 ms window the core's threads run for g_duty percent of the time
// and are suspended (thread_suspend) for the rest; g_paused suspends them until resumed.
// The governor thread never allocates memory or logs while threads are suspended (a
// suspended thread may hold the malloc lock).
#define DUTY_PERIOD_US 200000
static volatile int g_duty = 100;
static volatile int g_paused;
static int g_governor_started;
static unsigned char g_suspended[MAX_CORE_THREADS];

static int suspend_core(void) {
  int n = g_nthreads < MAX_CORE_THREADS ? g_nthreads : MAX_CORE_THREADS;
  for (int i = 0; i < n; i++) {
    g_suspended[i] = thread_suspend(g_threads[i]) == KERN_SUCCESS;
  }
  return n;
}

static void resume_core(int n) {
  for (int i = 0; i < n; i++)
    if (g_suspended[i]) { thread_resume(g_threads[i]); g_suspended[i] = 0; }
}

static void *governor(void *x) {
  (void)x;
  for (;;) {
    int duty = g_duty, paused = g_paused;
    if (!g_core_running || (duty >= 100 && !paused)) { usleep(50000); continue; }
    if (!paused) usleep((useconds_t)(DUTY_PERIOD_US * (duty < 5 ? 5 : duty) / 100));
    if (!g_core_running) continue;
    int n = suspend_core();
    if (g_paused) {
      while (g_paused && g_core_running) usleep(50000);
    } else {
      usleep((useconds_t)(DUTY_PERIOD_US * (100 - (duty < 5 ? 5 : duty)) / 100));
    }
    resume_core(n);
  }
  return NULL;
}

static void start_governor(void) {
  if (g_governor_started) return;
  if (!real_pthread_create)
    real_pthread_create = (int (*)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *))real_sym("pthread_create");
  pthread_t t;
  pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
  pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INTERACTIVE, 0);
  if (real_pthread_create(&t, &a, governor, NULL) == 0) g_governor_started = 1;
  pthread_attr_destroy(&a);
}

// ---------------------------------------------------------------- interposed libc
// The core fclose()s stdout and stderr when a unit finishes; in the app those streams belong
// to the whole process (and later core runs freopen them), so only flush them.
EXPORT int fclose(FILE *f) {
  static int (*real)(FILE *);
  if (f == stdout || f == stderr) { fflush(f); return 0; }
  if (!real) real = (int (*)(FILE *))real_sym("fclose");
  return real(f);
}

// GROMACS writes md.log through a fully buffered stream, so the newest step only reaches the
// file every few kilobytes (or at checkpoints). With line buffering the app can read it there.
EXPORT FILE *fopen(const char *path, const char *mode) {
  static FILE *(*real)(const char *, const char *);
  if (!real) real = (FILE *(*)(const char *, const char *))real_sym("fopen");
  FILE *f = real(path, mode);
  if (f && path && mode && (mode[0] == 'w' || mode[0] == 'a' || strchr(mode, '+'))) {
    size_t n = strlen(path);
    if (n >= 6 && !strcmp(path + n - 6, "md.log")) {
      setvbuf(f, NULL, _IOLBF, 0);
      slog(0, "line-buffered %s", path);
    }
  }
  return f;
}

EXPORT void exit(int code) {
  if (on_core_thread()) {
    slog(1, "core called exit(%d)", code);
    fflush(NULL);
    g_exit_code = code; g_exit_how = 1;
    siglongjmp(g_core_jmp, 1);
  }
  if (g_core_running) {
    // another core thread asked to exit: park it, the main core thread will finish
    slog(2, "exit(%d) from a non-main core thread; parking it", code);
    g_exit_code = code;
    pthread_exit(NULL);
  }
  void (*real)(int) = (void (*)(int))real_sym("exit");
  real(code);
  __builtin_unreachable();
}

EXPORT void abort(void) {
  if (on_core_thread()) {
    slog(3, "core called abort()");
    fflush(NULL);
    g_exit_code = 134; g_exit_how = 2;
    siglongjmp(g_core_jmp, 1);
  }
  void (*real)(void) = (void (*)(void))real_sym("abort");
  real();
  __builtin_unreachable();
}

static int is_captured(int sig) {
  switch (sig) {
  case SIGINT: case SIGTERM: case SIGHUP: case SIGQUIT: case SIGUSR1: case SIGUSR2:
  case SIGSEGV: case SIGBUS: case SIGFPE: case SIGILL: case SIGABRT: case SIGALRM:
  case SIGTRAP: case SIGSYS: case SIGXCPU: case SIGXFSZ:
    return 1;
  default: return 0;
  }
}

EXPORT int sigaction(int sig, const struct sigaction *act, struct sigaction *old) {
  if (sig > 0 && sig < NSIGS && is_captured(sig)) {
    pthread_mutex_lock(&g_lock);
    if (old) {
      if (g_has_handler[sig]) *old = g_handlers[sig];
      else memset(old, 0, sizeof(*old));
    }
    if (act) {
      g_handlers[sig] = *act; g_has_handler[sig] = 1;
      slog(0, "recorded core handler for signal %d", sig);
    }
    pthread_mutex_unlock(&g_lock);
    return 0;
  }
  int (*real)(int, const struct sigaction *, struct sigaction *) =
    (int (*)(int, const struct sigaction *, struct sigaction *))real_sym("sigaction");
  return real(sig, act, old);
}

EXPORT void (*signal(int sig, void (*fn)(int)))(int) {
  struct sigaction sa, old;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = fn;
  if (sigaction(sig, &sa, &old)) return SIG_ERR;
  return old.sa_handler;
}

static int deliver(int sig) {
  struct sigaction sa;
  pthread_mutex_lock(&g_lock);
  int have = g_has_handler[sig];
  if (have) sa = g_handlers[sig];
  pthread_mutex_unlock(&g_lock);
  if (!have || sa.sa_handler == SIG_DFL || sa.sa_handler == SIG_IGN) return -1;
  if (sa.sa_flags & SA_SIGINFO) {
    siginfo_t info; memset(&info, 0, sizeof(info));
    info.si_signo = sig; info.si_pid = getpid();
    sa.sa_sigaction(sig, &info, NULL);
  } else sa.sa_handler(sig);
  return 0;
}

EXPORT int kill(pid_t pid, int sig) {
  if (pid == getpid() && sig > 0 && sig < NSIGS && is_captured(sig)) {
    slog(1, "core sent signal %d to itself", sig);
    return deliver(sig) ? 0 : 0;
  }
  int (*real)(pid_t, int) = (int (*)(pid_t, int))real_sym("kill");
  return real(pid, sig);
}

EXPORT int raise(int sig) { return kill(getpid(), sig); }

EXPORT int nice(int inc) {
  slog(0, "ignored nice(%d)", inc);
  return 0;
}

EXPORT int setpriority(int which, id_t who, int prio) {
  if (which == PRIO_PROCESS && (who == 0 || who == (id_t)getpid())) {
    slog(0, "ignored setpriority(PRIO_PROCESS, %d)", prio);
    return 0;
  }
  int (*real)(int, id_t, int) = (int (*)(int, id_t, int))real_sym("setpriority");
  return real(which, who, prio);
}

// fork/exec are not available to iOS apps; make failures explicit and logged
EXPORT pid_t fork(void) { slog(2, "core tried fork()"); errno = ENOSYS; return -1; }
EXPORT pid_t vfork(void) { slog(2, "core tried vfork()"); errno = ENOSYS; return -1; }
EXPORT int execv(const char *p, char *const a[]) { slog(2, "core tried execv(%s)", p); errno = ENOSYS; return -1; }
EXPORT int execvp(const char *p, char *const a[]) { slog(2, "core tried execvp(%s)", p); errno = ENOSYS; return -1; }
EXPORT FILE *popen(const char *c, const char *m) { slog(2, "core tried popen(%s)", c); errno = ENOSYS; return NULL; }

// ---------------------------------------------------------------- CoreServices
typedef int32_t SInt32; typedef uint32_t OSType; typedef int16_t OSErr;
EXPORT OSErr Gestalt(OSType sel, SInt32 *resp) {
  char ver[32] = {0}; size_t len = sizeof(ver) - 1;
  int maj = 0, min = 0, bug = 0;
  if (!sysctlbyname("kern.osproductversion", ver, &len, NULL, 0))
    sscanf(ver, "%d.%d.%d", &maj, &min, &bug);
  switch (sel) {
  case 'sys1': *resp = maj; return 0;
  case 'sys2': *resp = min; return 0;
  case 'sys3': *resp = bug; return 0;
  case 'sysv': *resp = 0x1000 | ((min > 15 ? 15 : min) << 4) | (bug > 15 ? 15 : bug); return 0;
  default: *resp = 0; return -5551; // gestaltUndefSelectorErr
  }
}

// ---------------------------------------------------------------- Security (re-exported)
// Cores built with newer cbang (a9) link Security.framework for cbang's TLS code, which the core
// never uses. The one macOS-only call gets a stub; everything else is iOS's own Security.
EXPORT int32_t SecTrustCopyAnchorCertificates(const void **anchors) {
  if (anchors) *anchors = NULL;
  return -4;  // errSecUnimplemented
}

// ---------------------------------------------------------------- IOKit (re-exported)
// With these cbang keeps a Mac awake and finds out whether it runs on battery. Both are the app's business here, and iOS
// doesn't document them for apps. So nothing is kept awake, and there are no power sources.
EXPORT int IOPMAssertionCreateWithName(const void *type, uint32_t level, const void *name, uint32_t *id) {
  if (id) *id = 0;
  return (int)0xe00002c7;   // kIOReturnUnsupported
}
EXPORT int IOPMAssertionRelease(uint32_t id) { return 0; }
EXPORT const void *IOPSCopyPowerSourcesInfo(void) { return NULL; }
EXPORT const void *IOPSCopyPowerSourcesList(const void *info) { return NULL; }
EXPORT const void *IOPSGetPowerSourceDescription(const void *info, const void *source) { return NULL; }

// ---------------------------------------------------------------- API for the app
EXPORT void fahshim_set_log(fahshim_log_fn fn) { g_log = fn; }

// Ask the running core to stop (it writes a checkpoint and exits with INTERRUPTED)
EXPORT int fahshim_interrupt(void) {
  if (!g_core_running) return -1;
  if (g_paused) { g_paused = 0; usleep(60000); }  // it must run to write its checkpoint
  slog(1, "delivering SIGINT to the core");
  return deliver(SIGINT);
}

EXPORT int fahshim_is_running(void) { return g_core_running; }

// CPU limit in percent (5..100) of wall time the core's threads may run
EXPORT void fahshim_set_cpu_limit(int percent) {
  if (percent < 5) percent = 5;
  if (percent > 100) percent = 100;
  if (percent != g_duty) slog(1, "CPU limit %d%%", percent);
  g_duty = percent;
  if (percent < 100) start_governor();
}

// Whether the core's threads get the performance cores before anything else, from the next run on. See fix_priority().
EXPORT void fahshim_set_fixed(int on) {
  if (on && !g_fixed) slog(1, "the core's threads get a fixed priority, for the performance cores");
  g_fixed = on;
}

// Whether the core's threads share the processors with a GPU unit. How long they spin is settled when the core starts.
EXPORT void fahshim_set_sparing(int on) { g_sparing = on; }

// The step the running core is at, which only counts up to 2^32, or 0 if that is not known (yet)
static volatile uint32_t *g_step;
EXPORT uint32_t fahshim_step(void) { return g_core_running && g_step ? *g_step : 0; }

// Suspend (1) or resume (0) the running core in place, without checkpointing
EXPORT void fahshim_pause(int paused) {
  if (paused == g_paused) return;
  slog(1, "core %s", paused ? "paused" : "resumed");
  if (paused) start_governor();
  g_paused = paused;
}

typedef int (*main_fn)(int, char **, char **, char **);
typedef void (*init_fn)(int, char **, char **, char **, const void *);

// ---------------------------------------------------------------- core image state
// Several cores (a8, a9, ...) can be loaded; each gets its own record. dyld never unloads
// them (they use thread-local variables), so each is reset in place before every run.
#define MAX_SEGS 4
#define MAX_IMAGES 4
typedef struct {
  const struct mach_header_64 *mh;
  char name[64];                   // file name, e.g. libFahCore_a9.dylib
  struct { uint8_t *addr; size_t len; void *snapshot; } seg[MAX_SEGS];  // writable segments
  int nseg;                        // (__DATA, __DATA_DIRTY) right after dyld's fixups
  init_fn *inits;                  // __mod_init_func (not run by dyld, see core2dylib.py)
  const uint32_t *init_offsets;    // or __init_offsets (newer linkers): offsets from the header
  size_t ninits;
  volatile uint32_t *step;         // where it leaves the step it is at (core2dylib.py), or NULL
  int runs;
} core_image;
static core_image g_images[MAX_IMAGES];
static int g_nimages;
static struct timespec g_last_end;

static core_image *image_setup(const struct mach_header *mh0, const char *name, char *errbuf, size_t errlen) {
  const struct mach_header_64 *mh = (const struct mach_header_64 *)mh0;
  for (int i = 0; i < g_nimages; i++) if (g_images[i].mh == mh) return &g_images[i];
  if (g_nimages >= MAX_IMAGES) { snprintf(errbuf, errlen, "too many cores loaded"); return NULL; }
  core_image *img = &g_images[g_nimages];
  memset(img, 0, sizeof(*img));
  snprintf(img->name, sizeof(img->name), "%s", name);
  uint64_t text_vmaddr = 0;
  const uint8_t *p = (const uint8_t *)(mh + 1);
  for (uint32_t i = 0; i < mh->ncmds; i++) {
    const struct load_command *lc = (const struct load_command *)p;
    if (lc->cmd == LC_SEGMENT_64 && !strncmp(((const struct segment_command_64 *)p)->segname, "__TEXT", 16))
      text_vmaddr = ((const struct segment_command_64 *)p)->vmaddr;
    p += lc->cmdsize;
  }
  intptr_t slide = (intptr_t)mh - (intptr_t)text_vmaddr;
  uint32_t code_start = 0;
  p = (const uint8_t *)(mh + 1);
  for (uint32_t i = 0; i < mh->ncmds; i++) {
    const struct load_command *lc = (const struct load_command *)p;
    if (lc->cmd == LC_SEGMENT_64) {
      const struct segment_command_64 *sg = (const struct segment_command_64 *)p;
      // writable segments hold the globals; __DATA_CONST becomes read-only after fixups
      if ((sg->initprot & VM_PROT_WRITE) && sg->vmsize && strncmp(sg->segname, "__DATA_CONST", 16) &&
          strncmp(sg->segname, "__LINKEDIT", 16)) {
        if (img->nseg >= MAX_SEGS) { snprintf(errbuf, errlen, "core has too many writable segments"); return NULL; }
        img->seg[img->nseg].addr = (uint8_t *)(sg->vmaddr + slide);
        img->seg[img->nseg].len = sg->vmsize;
        img->nseg++;
      }
      const struct section_64 *sc = (const struct section_64 *)(sg + 1);
      for (uint32_t k = 0; k < sg->nsects; k++) {
        if (!strncmp(sc[k].sectname, "__text", 16)) code_start = sc[k].offset;
        if (!strncmp(sc[k].sectname, "__mod_init_func", 16) || !strncmp(sc[k].sectname, "__init_offsets", 16)) {
          uint32_t type = sc[k].flags & SECTION_TYPE;
          if (type == S_MOD_INIT_FUNC_POINTERS || type == 0x16 /* S_INIT_FUNC_OFFSETS */) {
            snprintf(errbuf, errlen, "%s was converted by an older core2dylib.py (dyld runs its initializers); rebuild it", name);
            return NULL;
          }
          if (sc[k].sectname[2] == 'i') {
            img->init_offsets = (const uint32_t *)(sc[k].addr + slide); img->ninits = sc[k].size / 4;
          } else {
            img->inits = (init_fn *)(sc[k].addr + slide); img->ninits = sc[k].size / sizeof(void *);
          }
        }
      }
    }
    p += lc->cmdsize;
  }
  // between the load commands and the code
  for (uint32_t at = (sizeof(*mh) + mh->sizeofcmds + 15) & ~15u; at + 16 <= code_start; at += 16)
    if (!memcmp((const char *)mh + at, "FAHSTEP1", 8)) {
      img->step = (volatile uint32_t *)((const char *)mh + *(const uint64_t *)((const char *)mh + at + 8));
      break;
    }
  if (!img->nseg) { snprintf(errbuf, errlen, "%s has no writable segment", name); return NULL; }
  size_t total = 0;
  for (int i = 0; i < img->nseg; i++) {
    img->seg[i].snapshot = malloc(img->seg[i].len);
    if (!img->seg[i].snapshot) { snprintf(errbuf, errlen, "out of memory"); return NULL; }
    memcpy(img->seg[i].snapshot, img->seg[i].addr, img->seg[i].len);
    total += img->seg[i].len;
  }
  img->mh = mh;
  g_nimages++;
  slog(1, "%s: globals (%zu KiB in %d segment%s) saved, %zu static initializers", name, total / 1024,
       img->nseg, img->nseg == 1 ? "" : "s", img->ninits);
  return img;
}

// Runs (and forgets) the exit handlers the core registered during this run, newest first,
// the way libc does at the end of a process. They run on the core thread with exit()/abort()
// still intercepted.
static void run_exit_handlers(void) {
  int code = g_exit_code, how = g_exit_how;
  size_t n = g_natexit, failed = 0;
  slog(0, "running %zu core exit handlers", n);
  while (g_natexit > 0) {
    exit_handler h = g_atexit[--g_natexit];
    if (!sigsetjmp(g_core_jmp, 0)) { if (h.plain) ((void (*)(void))h.fn)(); else h.fn(h.arg); }
    else failed++;
  }
  if (failed) slog(2, "%zu core exit handlers called exit/abort", failed);
  g_exit_code = code; g_exit_how = how;
}

// Load the core (if needed) and run its main() on the calling thread. Returns the core's
// exit code (100 = FINISHED_UNIT, 102 = INTERRUPTED, ...) or -1 on load errors (errbuf).
EXPORT int fahshim_run(const char *core_path, unsigned long entryoff, const char *cwd,
                       int argc, char **argv, char *errbuf, size_t errlen) {
  void *h = dlopen(core_path, RTLD_NOW | RTLD_LOCAL);
  if (!h) { snprintf(errbuf, errlen, "dlopen: %s", dlerror()); return -1; }

  // find this exact image
  const char *base = strrchr(core_path, '/'); base = base ? base + 1 : core_path;
  const struct mach_header *mh = NULL;
  for (uint32_t i = 0; i < _dyld_image_count() && !mh; i++) {
    const char *n = _dyld_get_image_name(i);
    const char *nb = n ? strrchr(n, '/') : NULL; nb = nb ? nb + 1 : n;
    if (!nb || strcmp(nb, base)) continue;
    void *h2 = dlopen(n, RTLD_NOW | RTLD_NOLOAD);
    if (h2 == h) mh = _dyld_get_image_header(i);
    if (h2) dlclose(h2);
  }
  if (!mh) { snprintf(errbuf, errlen, "core image %s not found after dlopen", base); return -1; }
  core_image *img = image_setup(mh, base, errbuf, errlen);
  if (!img) return -1;
  if (g_nimages > 1 || img->runs > 0) {
    // give threads of the previous run a moment to park before their globals are reset
    struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
    double since = (now.tv_sec - g_last_end.tv_sec) + (now.tv_nsec - g_last_end.tv_nsec) / 1e9;
    if (since < 1.0) usleep((useconds_t)((1.0 - since) * 1e6));
    if (img->runs > 0) {
      for (int i = 0; i < img->nseg; i++) memcpy(img->seg[i].addr, img->seg[i].snapshot, img->seg[i].len);
      slog(1, "%s globals reset for its run %d", base, img->runs + 1);
    }
  }
  img->runs++;
  g_natexit = 0;
  main_fn core_main = (main_fn)((const char *)mh + entryoff);
  slog(1, "core loaded at %p, main at %p", (void *)mh, (void *)core_main);

  if (cwd && chdir(cwd)) { snprintf(errbuf, errlen, "chdir(%s): %s", cwd, strerror(errno)); return -1; }

  char *envp[] = {NULL};
  char *apple[] = {"executable_path=FahCore_a8", NULL};
  memset(g_has_handler, 0, sizeof(g_has_handler));
  g_exit_how = 0; g_exit_code = 0;
  g_core_thread = pthread_self();
  forget_threads();
  register_thread();
  g_paused = 0;
  g_step = img->step;
  if (!g_step) slog(1, "%s does not tell its step", base);
  // The core redirects stdout/stderr into its science.log (part of the results). Keep the
  // app's own descriptors so they can be put back once the core is done.
  int saved_out = dup(1), saved_err = dup(2);
  fflush(stdout); fflush(stderr);
  g_core_running = 1;
  int rc;
  static int vars_argc; static char **vars_argv; static char **vars_env; static const char *vars_prog;
  vars_argc = argc; vars_argv = argv; vars_env = envp; vars_prog = argv[0];
  struct { const void *mh; int *argc; char ***argv; char ***env; const char **prog; } vars =
    {mh, &vars_argc, &vars_argv, &vars_env, &vars_prog};
  if (!sigsetjmp(g_core_jmp, 0)) {
    for (size_t i = 0; i < img->ninits; i++) {
      init_fn f = img->inits ? img->inits[i] : (init_fn)((const char *)mh + img->init_offsets[i]);
      f(argc, argv, envp, apple, &vars);
    }
    rc = core_main(argc, argv, envp, apple);
    g_exit_how = 3; g_exit_code = rc;
    slog(1, "core main() returned %d", rc);
  }
  if (g_exit_how == 1 || g_exit_how == 3) run_exit_handlers();
  else { slog(2, "core aborted; skipping its %zu exit handlers", g_natexit); g_natexit = 0; }
  clock_gettime(CLOCK_MONOTONIC, &g_last_end);
  g_core_running = 0;
  fflush(stdout); fflush(stderr);
  if (saved_out >= 0) { dup2(saved_out, 1); close(saved_out); }
  if (saved_err >= 0) { dup2(saved_err, 2); close(saved_err); }
  rc = g_exit_code;
  return rc;
}
