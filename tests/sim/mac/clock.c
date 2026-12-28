// The clock of the Mac box, for one unchanged program. dyld loads this library
// before the program (DYLD_INSERT_LIBRARIES), and it stands between the
// program and the five system functions that it uses for time.
//
// SIM_CLOCK names a file that mac/clock.ts shares. Box time is real time plus
// `extra`. Only the box adds to `extra`, and never past the end of a wait in
// `waits`.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/select.h>
#include <time.h>
#include <unistd.h>

extern int __ulock_wait2(uint32_t op, void *addr, uint64_t value, uint64_t timeout_ns, uint64_t value2);

enum { SLOTS = 252 };
typedef struct { _Atomic int64_t extra, moving, held, woke, waits[SLOTS]; } Clock;
static Clock none, *box = &none;

__attribute__((constructor)) static void start(void) {
  const char *path = getenv("SIM_CLOCK");
  int file = path ? open(path, O_RDWR | O_CLOEXEC) : -1;
  if (file < 0) return;
  void *at = mmap(0, sizeof(Clock), PROT_READ | PROT_WRITE, MAP_SHARED, file, 0);
  if (at != MAP_FAILED) box = at;
  close(file);
}

static int64_t now(void) { return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + box->extra; }

// Tells the box when a wait ends, until `leave`. A wait under 5 seconds, such
// as one between two frames, may end 0.4 seconds late.
static int enter(int64_t end) {
  if (end - now() < 5000000000) return -1;
  for (int i = 0; i < SLOTS; i++) {
    int64_t empty = 0;
    if (atomic_compare_exchange_strong(&box->waits[i], &empty, end)) return i;
  }
  return -1;
}
static void leave(int slot) {
  if (slot < 0) return;
  if (box->waits[slot] <= now()) box->woke = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  box->waits[slot] = 0;
}

// How long to wait now, in real time. The box can move the clock during a
// wait, so no wait is long. 0 means that the time is over.
static int64_t slice(int64_t end) {
  int64_t left = end - now(), most = box->moving ? 3000000 : 20000000;
  return left <= 0 ? 0 : left < most ? left : most;
}

static int box_clock_gettime(clockid_t id, struct timespec *out) {
  int r = clock_gettime(id, out);
  if (r || id == CLOCK_PROCESS_CPUTIME_ID || id == CLOCK_THREAD_CPUTIME_ID) return r;
  int64_t ns = out->tv_sec * 1000000000LL + out->tv_nsec + box->extra;
  out->tv_sec = ns / 1000000000;
  out->tv_nsec = ns % 1000000000;
  return 0;
}

static int box_ulock_wait2(uint32_t op, void *addr, uint64_t value, uint64_t timeout_ns, uint64_t value2) {
  if (timeout_ns == 0) return __ulock_wait2(op, addr, value, 0, value2);
  int64_t end = now() + (int64_t)timeout_ns;
  int slot = enter(end);
  for (;;) {
    int64_t wait = slice(end);
    int r = __ulock_wait2(op, addr, value, wait ? wait : 1, value2);
    int over = r == -ETIMEDOUT || (r == -1 && errno == ETIMEDOUT);
    if (over && wait) continue;
    int why = errno;
    leave(slot);
    errno = why;
    return r;
  }
}

static int box_nanosleep(const struct timespec *want, struct timespec *left) {
  int64_t end = now() + want->tv_sec * 1000000000LL + want->tv_nsec, wait;
  int slot = enter(end);
  while ((wait = slice(end))) {
    struct timespec t = {wait / 1000000000, wait % 1000000000};
    if (nanosleep(&t, 0) == 0) continue;
    int64_t rest = end - now();
    if (rest < 0) rest = 0;
    leave(slot);
    if (left) left->tv_sec = rest / 1000000000, left->tv_nsec = rest % 1000000000;
    errno = EINTR;
    return -1;
  }
  leave(slot);
  return 0;
}

static int box_poll(struct pollfd *files, nfds_t n, int ms) {
  if (ms <= 0) return poll(files, n, ms);
  int64_t end = now() + ms * 1000000LL, wait;
  int slot = enter(end), r = 0;
  while (r == 0 && (wait = slice(end))) r = poll(files, n, (int)((wait + 999999) / 1000000));
  int why = errno;
  leave(slot);
  errno = why;
  return r ? r : poll(files, n, 0);
}

static int box_select(int n, fd_set *r, fd_set *w, fd_set *e, struct timeval *want) {
  if (!want || (want->tv_sec == 0 && want->tv_usec == 0)) return select(n, r, w, e, want);
  int64_t end = now() + want->tv_sec * 1000000000LL + want->tv_usec * 1000LL;
  int slot = enter(end);
  fd_set in[3];
  if (r) in[0] = *r;
  if (w) in[1] = *w;
  if (e) in[2] = *e;
  for (;;) {
    int64_t wait = slice(end);
    struct timeval t = {0, (int)(wait / 1000)};
    int got = select(n, r, w, e, &t);
    if (got || wait == 0) {
      int why = errno;
      leave(slot);
      errno = why;
      return got;
    }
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
