// The clock of the Mac box, for one unchanged program. dyld loads this library
// before the program (DYLD_INSERT_LIBRARIES), and it stands between the
// program and the five system functions that it uses for time.
//
// SIM_CLOCK names a file of four numbers that mac/clock.ts writes. Box time is
// real time plus `extra`, and `extra` grows while `speed` is above 1.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/select.h>
#include <time.h>
#include <unistd.h>

extern int __ulock_wait2(uint32_t op, void *addr, uint64_t value, uint64_t timeout_ns, uint64_t value2);

typedef struct { _Atomic int64_t turn, since, extra, speed; } Clock;
static Clock real = {0, 0, 0, 1}, *box = &real;

__attribute__((constructor)) static void start(void) {
  const char *path = getenv("SIM_CLOCK");
  int file = path ? open(path, O_RDONLY | O_CLOEXEC) : -1;
  if (file < 0) return;
  void *at = mmap(0, sizeof(Clock), PROT_READ, MAP_SHARED, file, 0);
  if (at != MAP_FAILED) box = at;
  close(file);
}

// Nanoseconds of box time that are not real time, and the speed now.
static int64_t extra(int64_t *speed) {
  for (;;) {
    int64_t turn = box->turn, since = box->since, before = box->extra, fast = box->speed;
    if (turn % 2 == 0 && turn == box->turn) {
      if (speed) *speed = fast;
      return before + ((int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - since) * (fast - 1);
    }
  }
}

static int64_t now(int64_t *speed) { return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + extra(speed); }

// How long to wait now, in real time. The speed can change during a wait, so
// no wait is longer than 20 ms. 0 means that the time is over.
static int64_t slice(int64_t end) {
  int64_t speed, left = end - now(&speed);
  if (left <= 0) return 0;
  left = left / speed + 1;
  return left < 20000000 ? left : 20000000;
}

static int box_clock_gettime(clockid_t id, struct timespec *out) {
  int r = clock_gettime(id, out);
  if (r || id == CLOCK_PROCESS_CPUTIME_ID || id == CLOCK_THREAD_CPUTIME_ID) return r;
  int64_t ns = out->tv_sec * 1000000000LL + out->tv_nsec + extra(0);
  out->tv_sec = ns / 1000000000;
  out->tv_nsec = ns % 1000000000;
  return 0;
}

static int box_ulock_wait2(uint32_t op, void *addr, uint64_t value, uint64_t timeout_ns, uint64_t value2) {
  if (timeout_ns == 0) return __ulock_wait2(op, addr, value, 0, value2);
  int64_t end = now(0) + (int64_t)timeout_ns;
  for (;;) {
    int64_t wait = slice(end);
    int r = __ulock_wait2(op, addr, value, wait ? wait : 1, value2);
    int over = r == -ETIMEDOUT || (r == -1 && errno == ETIMEDOUT);
    if (!over || wait == 0) return r;
  }
}

static int box_nanosleep(const struct timespec *want, struct timespec *left) {
  int64_t end = now(0) + want->tv_sec * 1000000000LL + want->tv_nsec, wait;
  while ((wait = slice(end))) {
    struct timespec t = {wait / 1000000000, wait % 1000000000};
    if (nanosleep(&t, 0) == 0) continue;
    int64_t rest = end - now(0);
    if (rest < 0) rest = 0;
    if (left) left->tv_sec = rest / 1000000000, left->tv_nsec = rest % 1000000000;
    errno = EINTR;
    return -1;
  }
  return 0;
}

static int box_poll(struct pollfd *files, nfds_t n, int ms) {
  if (ms <= 0) return poll(files, n, ms);
  int64_t end = now(0) + ms * 1000000LL, wait;
  while ((wait = slice(end))) {
    int r = poll(files, n, (int)((wait + 999999) / 1000000));
    if (r) return r;
  }
  return poll(files, n, 0);
}

static int box_select(int n, fd_set *r, fd_set *w, fd_set *e, struct timeval *want) {
  if (!want || (want->tv_sec == 0 && want->tv_usec == 0)) return select(n, r, w, e, want);
  int64_t end = now(0) + want->tv_sec * 1000000000LL + want->tv_usec * 1000LL;
  fd_set in[3];
  if (r) in[0] = *r;
  if (w) in[1] = *w;
  if (e) in[2] = *e;
  for (;;) {
    int64_t wait = slice(end);
    struct timeval t = {0, (int)(wait / 1000)};
    int got = select(n, r, w, e, &t);
    if (got || wait == 0) return got;
    if (r) *r = in[0];
    if (w) *w = in[1];
    if (e) *e = in[2];
  }
}

#define SWAP(ours, theirs) \
  __attribute__((used, section("__DATA,__interpose"))) static struct { const void *a, *b; } swap_##theirs = {(const void *)ours, (const void *)theirs}
SWAP(box_clock_gettime, clock_gettime);
SWAP(box_ulock_wait2, __ulock_wait2);
SWAP(box_nanosleep, nanosleep);
SWAP(box_poll, poll);
SWAP(box_select, select);
