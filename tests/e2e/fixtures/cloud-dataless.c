// macOS dylib for cloud-files.test.ts: gates FX_CLOUD_DIR/FILE by thread policy.
#define _DARWIN_C_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>
#define EDEADLK_CODE 11
#define DATALESS 0x40000000
extern int getiopolicy_np(int, int);
extern int closeNOCANCEL_sym(int) __asm("_close$NOCANCEL");
extern ssize_t __getdirentries64(int, void*, size_t, off_t*);
static char dir[PATH_MAX], file[PATH_MAX], logp[PATH_MAX], host[64], cwd[PATH_MAX];
static char* fdp[4096];
static int ready;
static int allow_default;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static int (*const o_open)(const char*, int, ...) = open;
static int (*const o_openat)(int, const char*, int, ...) = openat;
static int (*const o_close)(int) = close;
static int (*const o_close_nc)(int) = closeNOCANCEL_sym;
static int (*const o_fstatat)(int, const char*, struct stat*, int) = fstatat;
static int (*const o_stat)(const char*, struct stat*) = stat;
static int (*const o_lstat)(const char*, struct stat*) = lstat;
static int (*const o_fstat)(int, struct stat*) = fstat;
static ssize_t (*const o_read)(int, void*, size_t) = read;
static ssize_t (*const o_pread)(int, void*, size_t, off_t) = pread;
static ssize_t (*const o_readv)(int, const struct iovec*, int) = readv;
static ssize_t (*const o_preadv)(int, const struct iovec*, int, off_t) = preadv;
static ssize_t (*const o_gde)(int, void*, size_t, off_t*) = __getdirentries64;
static char* (*const o_realpath)(const char*, char*) = realpath;
static void cp(char* d, size_t n, const char* s) {
  size_t i = 0;
  for (; s[i] && i + 1 < n; i++) d[i] = s[i];
  if (n) d[i] = 0;
}
static void ap(char* d, size_t n, const char* s) {
  size_t i = 0;
  while (d[i] && i + 1 < n) i++;
  for (size_t j = 0; s[j] && i + 1 < n; j++) d[i++] = s[j];
  d[i] = 0;
}
static void logm(const char* tag, const char* call, const char* p) {
  int fd = o_open(logp, O_WRONLY | O_CREAT | O_APPEND, 0644);
  if (fd < 0) return;
  dprintf(fd, "%s call=%s host=%s pol=%d path=%s\n", tag, call, host, getiopolicy_np(3, 1), p);
  o_close(fd);
}
static int under(const char* p) {
  size_t n = strlen(dir);
  return dir[0] && strncmp(p, dir, n) == 0 && p[n] == '/';
}
static int edir(const char* p) { return dir[0] && strcmp(p, dir) == 0; }
static int efile(const char* p) { return file[0] && strcmp(p, file) == 0; }
static void abs_path(int dfd, const char* p, char* out, size_t n) {
  if (!p) {
    out[0] = 0;
    return;
  }
  if (p[0] == '/') {
    cp(out, n, p);
    return;
  }
  char base[PATH_MAX];
  base[0] = 0;
  if (dfd == AT_FDCWD)
    cp(base, sizeof base, cwd);
  else if (dfd >= 0 && dfd < 4096) {
    pthread_mutex_lock(&mu);
    if (fdp[dfd]) cp(base, sizeof base, fdp[dfd]);
    pthread_mutex_unlock(&mu);
  }
  if (!base[0]) {
    cp(out, n, p);
    return;
  }
  if (strcmp(p, ".") == 0) {
    cp(out, n, base);
    return;
  }
  cp(out, n, base);
  ap(out, n, "/");
  ap(out, n, p);
}
static void track(int fd, const char* a) {
  if (fd < 0 || fd >= 4096) return;
  pthread_mutex_lock(&mu);
  free(fdp[fd]);
  fdp[fd] = strdup(a);
  pthread_mutex_unlock(&mu);
}
static void untrack(int fd) {
  if (fd < 0 || fd >= 4096) return;
  pthread_mutex_lock(&mu);
  free(fdp[fd]);
  fdp[fd] = NULL;
  pthread_mutex_unlock(&mu);
}
static int fd_is(int fd, int kind) {
  if (fd < 0 || fd >= 4096) return 0;
  int hit = 0;
  pthread_mutex_lock(&mu);
  if (fdp[fd]) hit = kind == 1 ? efile(fdp[fd]) : (edir(fdp[fd]) || under(fdp[fd]));
  pthread_mutex_unlock(&mu);
  return hit;
}
static int gate(const char* call, const char* p) {
  if (getiopolicy_np(3, 1) == 1) {
    logm("OFF", call, p);
    return 0;
  }
  if (allow_default) {
    logm("READ", call, p);
    return 1;
  }
  logm("BLOCKED", call, p);
  for (;;) sleep(1);
}
static int fail_under(const char* call, const char* p) {
  if (!under(p)) return 0;
  if (gate(call, p)) return 0;
  errno = EDEADLK_CODE;
  return 1;
}
static void mark(struct stat* st) {
  if (st) st->st_flags |= DATALESS;
}
__attribute__((constructor)) static void init(void) {
  const char *d = getenv("FX_CLOUD_DIR"), *f = getenv("FX_CLOUD_FILE"), *l = getenv("FX_CLOUD_LOG"),
             *h = getenv("FX_CLOUD_HOST"), *w = getenv("FX_CLOUD_CWD");
  if (d) cp(dir, sizeof dir, d);
  if (f) cp(file, sizeof file, f);
  if (l) cp(logp, sizeof logp, l);
  cp(host, sizeof host, h ? h : "fx");
  if (w) cp(cwd, sizeof cwd, w);
  if (getenv("FX_CLOUD_OK")) allow_default = 1;
  ready = 1;
}
int my_open(const char* p, int fl, ...) {
  mode_t m = 0;
  if (fl & O_CREAT) {
    va_list ap;
    va_start(ap, fl);
    m = (mode_t)va_arg(ap, int);
    va_end(ap);
  }
  if (!ready) return o_open(p, fl, m);
  char a[PATH_MAX];
  abs_path(AT_FDCWD, p, a, sizeof a);
  if (fail_under("open", a)) return -1;
  int fd = o_open(p, fl, m);
  if (fd >= 0) track(fd, a);
  return fd;
}
int my_openat(int d, const char* p, int fl, ...) {
  mode_t m = 0;
  if (fl & O_CREAT) {
    va_list ap;
    va_start(ap, fl);
    m = (mode_t)va_arg(ap, int);
    va_end(ap);
  }
  if (!ready) return o_openat(d, p, fl, m);
  char a[PATH_MAX];
  abs_path(d, p, a, sizeof a);
  if (fail_under("openat", a)) return -1;
  int fd = o_openat(d, p, fl, m);
  if (fd >= 0) track(fd, a);
  return fd;
}
int my_close(int fd) {
  if (!ready) return o_close(fd);
  untrack(fd);
  return o_close(fd);
}
int my_close_nc(int fd) {
  if (!ready) return o_close_nc(fd);
  untrack(fd);
  return o_close_nc(fd);
}
int my_fstatat(int d, const char* p, struct stat* b, int f) {
  if (!ready) return o_fstatat(d, p, b, f);
  char a[PATH_MAX];
  abs_path(d, p, a, sizeof a);
  if (fail_under("fstatat", a)) return -1;
  int r = o_fstatat(d, p, b, f);
  if (r == 0 && (efile(a) || edir(a))) mark(b);
  return r;
}
int my_stat(const char* p, struct stat* b) {
  if (!ready) return o_stat(p, b);
  char a[PATH_MAX];
  abs_path(AT_FDCWD, p, a, sizeof a);
  if (fail_under("stat", a)) return -1;
  int r = o_stat(p, b);
  if (r == 0 && (efile(a) || edir(a))) mark(b);
  return r;
}
int my_lstat(const char* p, struct stat* b) {
  if (!ready) return o_lstat(p, b);
  char a[PATH_MAX];
  abs_path(AT_FDCWD, p, a, sizeof a);
  if (fail_under("lstat", a)) return -1;
  int r = o_lstat(p, b);
  if (r == 0 && (efile(a) || edir(a))) mark(b);
  return r;
}
int my_fstat(int fd, struct stat* b) {
  if (!ready) return o_fstat(fd, b);
  int r = o_fstat(fd, b);
  if (r == 0 && (fd_is(fd, 1) || fd_is(fd, 2))) mark(b);
  return r;
}
static int fb(const char* w, int fd) {
  if (!fd_is(fd, 1)) return 0;
  if (gate(w, file)) return 0;
  errno = EDEADLK_CODE;
  return 1;
}
ssize_t my_read(int fd, void* b, size_t n) {
  if (!ready) return o_read(fd, b, n);
  return fb("read", fd) ? -1 : o_read(fd, b, n);
}
ssize_t my_pread(int fd, void* b, size_t n, off_t o) {
  if (!ready) return o_pread(fd, b, n, o);
  return fb("pread", fd) ? -1 : o_pread(fd, b, n, o);
}
ssize_t my_readv(int fd, const struct iovec* i, int c) {
  if (!ready) return o_readv(fd, i, c);
  return fb("readv", fd) ? -1 : o_readv(fd, i, c);
}
ssize_t my_preadv(int fd, const struct iovec* i, int c, off_t o) {
  if (!ready) return o_preadv(fd, i, c, o);
  return fb("preadv", fd) ? -1 : o_preadv(fd, i, c, o);
}
ssize_t my_gde(int fd, void* b, size_t n, off_t* o) {
  if (!ready) return o_gde(fd, b, n, o);
  if (!fd_is(fd, 2)) return o_gde(fd, b, n, o);
  if (gate("getdirentries64", dir)) return o_gde(fd, b, n, o);
  errno = EDEADLK_CODE;
  return -1;
}
char* my_realpath(const char* p, char* res) {
  if (!ready) return o_realpath(p, res);
  char a[PATH_MAX];
  abs_path(AT_FDCWD, p, a, sizeof a);
  if (fail_under("realpath", a)) return NULL;
  return o_realpath(p, res);
}
#define I(r, o)   \
  static struct { \
    void* a;      \
    void* b;      \
  } _i_##r __attribute__((used, section("__DATA,__interpose"))) = {(void*)&r, (void*)&o};
I(my_open, open)
I(my_openat, openat)
I(my_close, close) I(my_close_nc, closeNOCANCEL_sym) I(my_fstatat, fstatat) I(my_stat, stat)
    I(my_lstat, lstat) I(my_fstat, fstat) I(my_read, read) I(my_pread, pread) I(my_readv, readv)
        I(my_preadv, preadv) I(my_gde, __getdirentries64) I(my_realpath, realpath)
