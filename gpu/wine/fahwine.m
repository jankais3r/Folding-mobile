/* The launcher, after Madeira's WineServerBridge.m, WineProcessBridge.m, JITAllocator.c and StikJITHelper.swift
 * (GPL-3.0-or-later), with what a console program needs. */
#import <Foundation/Foundation.h>
#include "apart.h"
#include "fahwine.h"
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/ucontext.h>
#include <unistd.h>

#define EXPORT __attribute__((visibility("default")))

extern void __wine_main(int argc, char *argv[]);
extern int wineserver_main(int argc, char *argv[]);
extern void wineserver_set_nls_dir(const char *path);
extern void wineserver_log_set_file(const char *path);
extern void wineserver_inject_client_fd(int fd);
extern void wine_log_set_file(const char *path);
extern int wineserver_ready;
extern int foreground;
extern int madeira_extract_prefix_tgz(const char *tgz, const char *folder);

/* What Wine's native side expects of the app around it. */
const char wine_build[] = "wine-11.4 (Madeira)";
_Thread_local jmp_buf wine_ios_exit_jmpbuf;
_Thread_local volatile int wine_ios_exit_code;
_Thread_local pthread_t wine_ios_main_thread;
_Thread_local int wine_ios_exit_initialized;
volatile int g_wineserver_should_stop, g_madeira_srv_direct, g_madeira_srv_eco_follow, g_madeira_srv_idle_us;
volatile int g_madeira_srv_log_all, g_madeira_srv_fgetpath;
void winios_phase(const char *name) { (void)name; }

void fatal_error(const char *format, ...) { /* the server's */
  va_list a;
  va_start(a, format);
  dprintf(2, "wineserver: ");
  vdprintf(2, format, a);
  va_end(a);
  pthread_exit(NULL);
}

static int fail(char *error, size_t size, NSString *text) {
  if (error && size) strlcpy(error, text.UTF8String, size);
  return -1;
}

/* --- Executable memory --------------------------------------------------------------- */

EXPORT int fw_debugger_attached(void) {
  int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
  struct kinfo_proc p = {0};
  size_t size = sizeof p;
  return sysctl(mib, 4, &p, &size, NULL, 0) == 0 && (p.kp_proc.p_flag & P_TRACED);
}

/* The debugger's script takes BRK #0xf00d: x16 = 1 asks for x1 bytes of executable memory, 0 lets go. With no
 * debugger there the instruction is skipped and gives 0. */
static void skip_brk(int sig, siginfo_t *info, void *context) {
  ucontext_t *u = context;
  (void)info;
  if (*(const uint32_t *)(uintptr_t)u->uc_mcontext->__ss.__pc != 0xd43e01a0u) {
    signal(sig, SIG_DFL);
    return;
  }
  u->uc_mcontext->__ss.__pc += 4;
  u->uc_mcontext->__ss.__x[0] = 0;
}
__attribute__((noinline, optnone)) static void *ask(size_t command, size_t size) {
  register size_t x0 __asm__("x0") = 0, x1 __asm__("x1") = size, x16 __asm__("x16") = command;
  __asm__ volatile("brk #0xf00d" : "+r"(x0) : "r"(x1), "r"(x16) : "memory");
  return (void *)x0;
}

static bool pool_made;

EXPORT int fw_make_pool(size_t megabytes, char *error, size_t error_size) {
  if (pool_made) return 0;
  if (!fw_debugger_attached()) return fail(error, error_size, @"no debugger is attached");
  struct sigaction trap = {.sa_sigaction = skip_brk, .sa_flags = SA_SIGINFO};
  sigaction(SIGTRAP, &trap, NULL);
  const size_t size = megabytes << 20;
  /* FEX's code only works above this address, and the kernel hands out the lowest: take what is below. */
  const vm_address_t low = 0x119000000, guest = 0x7000000000, guest_end = 0x8000000000, step = 16 << 20;
  for (int i = 0; i < 32; i++) {
    vm_address_t a = 0;
    if (vm_allocate(mach_task_self(), &a, step, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) break;
    if (a >= low) {
      vm_deallocate(mach_task_self(), a, step);
      break;
    }
  }
  vm_address_t rx = 0;
  for (int i = 0; i < 4 && !rx; i++) {
    vm_address_t a = (vm_address_t)ask(1, size);
    if (!a) return fail(error, error_size, @"the debugger gave no executable memory");
    if (a >= low && (a + size <= guest || a >= guest_end)) rx = a;
    /* else it stays taken, and the next one lies elsewhere */
  }
  if (!rx) return fail(error, error_size, @"the executable memory is at an address that doesn't work. Restart the app");
  /* The same memory again, to write to. */
  vm_address_t rw = 0;
  vm_prot_t now = 0, most = 0;
  kern_return_t kr = vm_remap(mach_task_self(), &rw, size, 0, VM_FLAGS_ANYWHERE, mach_task_self(), rx, FALSE, &now, &most, VM_INHERIT_NONE);
  if (kr == KERN_SUCCESS) kr = vm_protect(mach_task_self(), rw, size, FALSE, VM_PROT_READ | VM_PROT_WRITE);
  if (kr != KERN_SUCCESS) return fail(error, error_size, [NSString stringWithFormat:@"executable memory can't be written to (%s)", mach_error_string(kr)]);
  setenv("WINE_IOS_JIT_RX", [NSString stringWithFormat:@"%lx", (long)rx].UTF8String, 1);
  setenv("WINE_IOS_JIT_RW", [NSString stringWithFormat:@"%lx", (long)rw].UTF8String, 1);
  setenv("WINE_IOS_JIT_SIZE", [NSString stringWithFormat:@"%lx", (long)size].UTF8String, 1);
  setenv("MADEIRA_JIT_WRITE_OFFSET", [NSString stringWithFormat:@"0x%llx", (long long)(rw - rx)].UTF8String, 1);
  /* The pool is all that needs the debugger, and with it attached every trap that FEX takes would go there first. */
  ask(0, 0);
  setenv("MADEIRA_DETACHED", "1", 1);
  pool_made = true;
  return 0;
}

EXPORT unsigned fw_address_space(void) {
  task_vm_info_data_t info = {0};
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) ? 0 : (unsigned)(info.max_address >> 30);
}

/* --- Wine's folder ------------------------------------------------------------------- */

static NSString *make_prefix(NSString *prefix, NSString *runtime) {
  NSFileManager *fm = NSFileManager.defaultManager;
  [fm createDirectoryAtPath:prefix withIntermediateDirectories:YES attributes:nil error:nil];
  if (![fm fileExistsAtPath:[prefix stringByAppendingPathComponent:@"system.reg"]]) {
    NSString *tgz = [runtime stringByAppendingPathComponent:@"prefix-template.tar.gz"];
    if (madeira_extract_prefix_tgz(tgz.UTF8String, prefix.UTF8String)) return @"the Windows folder can't be unpacked";
  }
  NSString *devices = [prefix stringByAppendingPathComponent:@"dosdevices"], *c = [devices stringByAppendingPathComponent:@"c:"];
  [fm createDirectoryAtPath:devices withIntermediateDirectories:YES attributes:nil error:nil];
  [fm removeItemAtPath:c error:nil];
  if (![fm createSymbolicLinkAtPath:c withDestinationPath:@"../drive_c" error:nil]) return @"drive C: can't be made";
  /* Wine's libraries stay in the app, whose folder has another name after each update. */
  NSString *farm = [runtime stringByAppendingPathComponent:@"arm64ec-windows"];
  NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:farm error:nil];
  if (!files.count) return @"the app has no Windows libraries";
  for (NSString *folder in @[@"drive_c/windows/system32", @"drive_c/windows/sysx64"]) {
    NSString *to = [prefix stringByAppendingPathComponent:folder];
    [fm createDirectoryAtPath:to withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSString *f in files) {
      NSString *link = [to stringByAppendingPathComponent:f];
      [fm removeItemAtPath:link error:nil];
      [fm createSymbolicLinkAtPath:link withDestinationPath:[farm stringByAppendingPathComponent:f] error:nil];
    }
  }
  return nil;
}

/* FEX can't ask this CPU what it can do, and assumes that it is a new one. Wrong guesses give wrong numbers, not
 * crashes: SSE arithmetic on a CPU without FEAT_AFP. The keys are those of FEX's CPUFeatures.cpp in Madeira. */
static void describe_cpu(void) {
  static const char *const features[][2] = {
      {"AFP", "arm.FEAT_AFP"}, {"FLAGM", "arm.FEAT_FlagM"}, {"FLAGM2", "arm.FEAT_FlagM2"}, {"FCMA", "arm.FEAT_FCMA"},
      {"RCPC", "arm.FEAT_LRCPC"}, {"LRCPC2", "arm.FEAT_LRCPC2"}, {"AES", "arm.FEAT_AES"}, {"PMULL", "arm.FEAT_PMULL"},
      {"SHA", "arm.FEAT_SHA256"}, {"CRC", "armv8_crc32"}, {"ATOMICS", "arm.FEAT_LSE"}, {"LSE2", "arm.FEAT_LSE2"},
      {"LRCPC3", "arm.FEAT_LRCPC3"}, {"FRINTTS", "arm.FEAT_FRINTTS"}, {"RPRES", "arm.FEAT_RPRES"}, {"CSSC", "arm.FEAT_CSSC"},
      {"MOPS", "arm.FEAT_MOPS"}, {"ECV", "arm.FEAT_ECV"}, {"WFXT", "arm.FEAT_WFxT"}};
  NSMutableArray *all = [NSMutableArray array];
  for (size_t i = 0; i < sizeof features / sizeof *features; i++) {
    int32_t v = 0;
    size_t size = sizeof v;
    int rc = sysctlbyname([@"hw.optional." stringByAppendingString:@(features[i][1])].UTF8String, &v, &size, NULL, 0);
    [all addObject:[NSString stringWithFormat:@"%s=%s", features[i][0], rc ? "?" : v ? "1" : "0"]];
  }
  setenv("FEX_MADEIRA_HOSTPROBE", [all componentsJoinedByString:@","].UTF8String, 1);
}

/* --- The server and the program -------------------------------------------------------- */

static void *server(void *arg) {
  (void)arg;
  foreground = 1;
  char *argv[] = {"wineserver", "--foreground", NULL};
  wineserver_main(2, argv);
  return NULL;
}

struct launch { int argc; char **argv; const char *folder; int code; };

static void *program(void *arg) {
  struct launch *l = arg;
  chdir(l->folder);
  wine_ios_main_thread = pthread_self();
  wine_ios_exit_initialized = 1;
  if (setjmp(wine_ios_exit_jmpbuf) == 0) __wine_main(l->argc, l->argv);
  l->code = wine_ios_exit_code;
  return NULL;
}

static int thread(pthread_t *t, void *(*run)(void *), void *arg, size_t stack) {
  pthread_attr_t a;
  pthread_attr_init(&a);
  pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INITIATED, 0);
  if (stack) pthread_attr_setstacksize(&a, stack);
  int rc = pthread_create(t, &a, run, arg);
  pthread_attr_destroy(&a);
  return rc;
}

EXPORT int fw_run(const fw_program *p, char *error, size_t error_size) {
  @autoreleasepool {
    static bool used;
    if (used) return fail(error, error_size, @"Windows ran already. Restart the app to run it again");
    if (!pool_made) return fail(error, error_size, @"no executable memory");
    NSString *prefix = @(p->prefix), *runtime = @(p->runtime), *exe = @(p->exe);
    NSString *problem = make_prefix(prefix, runtime);
    if (problem) return fail(error, error_size, problem);
    used = true;

    fw_open_log(p->log);
    wineserver_log_set_file(p->log);
    wine_log_set_file(p->log);

    NSRange slash = [exe rangeOfString:@"\\" options:NSBackwardsSearch];
    NSString *folder = slash.location == NSNotFound ? @"C:\\" : [exe substringToIndex:slash.location + 1];
    NSString *unix_folder = [[prefix stringByAppendingPathComponent:@"drive_c"]
        stringByAppendingPathComponent:[[folder substringFromIndex:3] stringByReplacingOccurrencesOfString:@"\\" withString:@"/"]];
    if (access(unix_folder.UTF8String, X_OK)) return fail(error, error_size, [NSString stringWithFormat:@"no folder %@", folder]);
    setenv("PWD", unix_folder.UTF8String, 1);
    setenv("MADEIRA_INITIAL_CWD", folder.UTF8String, 1);
    setenv("WINEPREFIX", p->prefix, 1);
    setenv("HOME", p->prefix, 1);
    setenv("WINELOADERNOEXEC", "1", 1);
    setenv("WINEDLLPATH", p->runtime, 1);
    setenv("WINEDEBUG", "err+all,err-virtual", 0);
    setenv("MADEIRA_WIN32U", "1", 1);
    setenv("MADEIRA_QUIET", "1", 1);
    setenv("MADEIRA_DOCS_DIR", [@(p->log) stringByDeletingLastPathComponent].UTF8String, 1);

    describe_cpu();

    wineserver_set_nls_dir(p->nls);
    pthread_t s, t;
    if (thread(&s, server, NULL, 0)) return fail(error, error_size, @"no thread for Wine's server");
    for (int i = 0; i < 1000 && !__atomic_load_n(&wineserver_ready, __ATOMIC_ACQUIRE); i++) usleep(10000);
    if (!__atomic_load_n(&wineserver_ready, __ATOMIC_ACQUIRE)) return fail(error, error_size, @"Wine's server didn't start");
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return fail(error, error_size, @"no socket to Wine's server");
    setenv("WINESERVERSOCKET", [NSString stringWithFormat:@"%d", pair[1]].UTF8String, 1);
    wineserver_inject_client_fd(pair[0]);

    int n = 0;
    while (p->arguments && p->arguments[n]) n++;
    struct launch l = {.argc = n + 2, .argv = calloc(n + 3, sizeof(char *)), .folder = unix_folder.UTF8String, .code = -1};
    l.argv[0] = "wine";
    l.argv[1] = strdup(p->exe);
    for (int i = 0; i < n; i++) l.argv[i + 2] = strdup(p->arguments[i]);
    if (thread(&t, program, &l, 8 << 20)) return fail(error, error_size, @"no thread for the program");
    pthread_join(t, NULL);
    g_wineserver_should_stop = 1;
    return l.code;
  }
}
