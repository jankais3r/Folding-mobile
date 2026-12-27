/* Keeps Wine apart from the other program in this process: a CPU core, which takes the process's folder, and its
 * standard output for a log that it hands in with its results. Wine and its server change to other folders and write
 * hundreds of messages to standard error. Linked into their library, these stand in for the system's functions there
 * and nowhere else: folders become the calling thread's own, and messages go to our log. */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/param.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <unistd.h>
#include "apart.h"

ssize_t system_write(int fd, const void *data, size_t size) __asm("_write$NOCANCEL");
ssize_t system_writev(int fd, const struct iovec *parts, int count) __asm("_writev$NOCANCEL");

static int log_fd = -1;
FILE *__stderrp, *__stdoutp; /* what stderr and stdout are */

int fw_output(int fd) { return (fd == 1 || fd == 2) && log_fd >= 0 ? log_fd : fd; }

int fw_open_log(const char *path) {
  int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
  if (fd < 0) return -1;
  log_fd = fd;
  FILE *f = fdopen(dup(fd), "a");
  if (f) setvbuf(f, NULL, _IOLBF, 0), __stderrp = __stdoutp = f;
  return 0;
}
__attribute__((constructor)) static void before_the_log(void) { __stderrp = __stdoutp = fopen("/dev/null", "a"); }

/* Madeira's frequent debugging messages, about 10 MB an hour, which are left out of the log */
static int chatter(const char *s) {
  static const char *const tags[] = {"[waiters]", "[valloc]", "[vfree]", "[phys-map]", "[window]", "[slot#", "[holes", "[va-", "[create-stk]", "[file-fail]"};
  if (*s != '[') return 0;
  for (size_t i = 0; i < sizeof tags / sizeof *tags; i++)
    if (!strncmp(s, tags[i], strlen(tags[i]))) return 1;
  return 0;
}

ssize_t write(int fd, const void *data, size_t size) { return system_write(fw_output(fd), data, size); }
ssize_t writev(int fd, const struct iovec *parts, int count) { return system_writev(fw_output(fd), parts, count); }

int vdprintf(int fd, const char *restrict format, va_list a) {
  char buffer[2048], *text = buffer;
  if (fd == 2 && chatter(format)) return 0;
  va_list again;
  va_copy(again, a);
  int n = vsnprintf(buffer, sizeof buffer, format, a);
  if (n >= (int)sizeof buffer && (text = malloc(n + 1))) vsnprintf(text, n + 1, format, again);
  va_end(again);
  if (n > 0 && text) n = (int)write(fd, text, n);
  if (text != buffer) free(text);
  return n;
}
int dprintf(int fd, const char *restrict format, ...) {
  va_list a;
  va_start(a, format);
  int n = vdprintf(fd, format, a);
  va_end(a);
  return n;
}
void perror(const char *what) { dprintf(2, "%s: %s\n", what, strerror(errno)); }

/* A thread's folder: iOS has no documented call that gives it one. So this keeps a descriptor of it, and the functions
 * that take a name look it up from there. These are all that Wine calls with one that isn't a whole path. */
static pthread_key_t folder;   /* the descriptor + 1, or 0 for the process's folder */
static void leave(void *f) { close((int)(intptr_t)f - 1); }
__attribute__((constructor)) static void before_the_folders(void) { pthread_key_create(&folder, leave); }

static int here(void) {
  intptr_t f = folder ? (intptr_t)pthread_getspecific(folder) : 0;
  return f ? (int)f - 1 : AT_FDCWD;
}
static int enter(int fd) {
  if (fd < 0) return -1;
  int old = here();
  pthread_setspecific(folder, (void *)(intptr_t)(fd + 1));
  if (old != AT_FDCWD) close(old);
  return 0;
}
int chdir(const char *path) { return enter(openat(here(), path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)); }
int fchdir(int fd) {
  struct stat s;
  if (fstat(fd, &s)) return -1;
  if (!S_ISDIR(s.st_mode)) return errno = ENOTDIR, -1;
  return enter(fcntl(fd, F_DUPFD_CLOEXEC, 3));
}
char *getcwd(char *path, size_t size) {
  char full[MAXPATHLEN] = "/";   /* where iOS starts an app, which may not open it */
  int fd = openat(here(), ".", O_RDONLY | O_CLOEXEC);
  if (fd >= 0) fcntl(fd, F_GETPATH, full), close(fd);
  if (!path) return strdup(full);
  if (strlen(full) >= size) return errno = ERANGE, NULL;
  return strcpy(path, full);
}

int open(const char *path, int flags, ...) {
  va_list a;
  va_start(a, flags);
  int mode = flags & O_CREAT ? va_arg(a, int) : 0;
  va_end(a);
  return openat(here(), path, flags, mode);
}
FILE *fopen(const char *restrict path, const char *restrict mode) {
  int both = strchr(mode, '+') != NULL, flags = both ? O_RDWR : *mode == 'r' ? O_RDONLY : O_WRONLY;
  if (*mode != 'r') flags |= O_CREAT | (*mode == 'w' ? O_TRUNC : O_APPEND);
  if (strchr(mode, 'x')) flags |= O_EXCL;
  if (strchr(mode, 'e')) flags |= O_CLOEXEC;
  int fd = open(path, flags, 0666);
  FILE *f = fd < 0 ? NULL : fdopen(fd, mode);
  if (!f && fd >= 0) close(fd);
  return f;
}
DIR *opendir(const char *path) {
  int fd = openat(here(), path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  DIR *d = fd < 0 ? NULL : fdopendir(fd);
  if (!d && fd >= 0) close(fd);
  return d;
}
int stat(const char *restrict path, struct stat *restrict s) { return fstatat(here(), path, s, 0); }
int lstat(const char *restrict path, struct stat *restrict s) { return fstatat(here(), path, s, AT_SYMLINK_NOFOLLOW); }
int access(const char *path, int mode) { return faccessat(here(), path, mode, 0); }
int chmod(const char *path, mode_t mode) { return fchmodat(here(), path, mode, 0); }
int mkdir(const char *path, mode_t mode) { return mkdirat(here(), path, mode); }
int rmdir(const char *path) { return unlinkat(here(), path, AT_REMOVEDIR); }
int unlink(const char *path) { return unlinkat(here(), path, 0); }
int rename(const char *from, const char *to) { return renameat(here(), from, here(), to); }
int link(const char *file, const char *path) { return linkat(here(), file, here(), path, AT_SYMLINK_FOLLOW); }
int symlink(const char *to, const char *path) { return symlinkat(to, here(), path); }
int getattrlist(const char *path, void *list, void *buffer, size_t size, unsigned options) {
  return getattrlistat(here(), path, list, buffer, size, options);
}

/* The name of Wine's socket: the system looks it up from the process's folder, and leaves no room for a whole path.
 * So a link in the app's temporary folder leads to the thread's folder. */
static int with_socket(int (*call)(int, const struct sockaddr *, socklen_t), int fd, const struct sockaddr *a, socklen_t size) {
  const char *name = ((const struct sockaddr_un *)a)->sun_path, *temporary = getenv("TMPDIR");
  if (*name == '/' || here() == AT_FDCWD || !temporary) return call(fd, a, size);
  char to[MAXPATHLEN], way[MAXPATHLEN];
  struct sockaddr_un u = {.sun_family = AF_UNIX, .sun_len = sizeof u};
  snprintf(way, sizeof way, "%s/w", temporary);
  if (snprintf(u.sun_path, sizeof u.sun_path, "%s/%s", way, name) >= (int)sizeof u.sun_path) return errno = ENAMETOOLONG, -1;
  static pthread_mutex_t one = PTHREAD_MUTEX_INITIALIZER;
  pthread_mutex_lock(&one);
  unlink(way);
  int rc = fcntl(here(), F_GETPATH, to) < 0 || symlink(to, way) ? -1 : call(fd, (struct sockaddr *)&u, sizeof u), e = errno;
  unlink(way);
  pthread_mutex_unlock(&one);
  return errno = e, rc;
}
int fw_bind(int fd, const struct sockaddr *a, socklen_t size) { return with_socket(bind, fd, a, size); }
int fw_connect(int fd, const struct sockaddr *a, socklen_t size) { return with_socket(connect, fd, a, size); }
