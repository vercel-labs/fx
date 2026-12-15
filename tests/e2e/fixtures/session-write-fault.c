// Cuts one write to a session log short, as a file-size limit or a full disk
// does: the first positional write to FX_TEST_WRITE_TARGET, or to any file
// whose path ends with FX_TEST_WRITE_SUFFIX when no target is set, whose bytes
// hold FX_TEST_WRITE_MATCH keeps the line that holds it and
// FX_TEST_WRITE_KEEP_AFTER bytes of the next line, and the rest of that write
// fails with EFBIG. A write that ends with that line passes. Each cut is noted
// in FX_TEST_WRITE_RECORD.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <unistd.h>
#ifndef __APPLE__
#include <dlfcn.h>
#endif

static _Atomic int fired;
static _Atomic int failing_fd = -1;

typedef ssize_t (*pwritev_fn)(int, const struct iovec *, int, off_t);

static ssize_t real_pwritev(int fd, const struct iovec *iov, int count, off_t offset) {
#ifdef __APPLE__
    return pwritev(fd, iov, count, offset);
#else
    static pwritev_fn next;
    if (!next) next = (pwritev_fn)dlsym(RTLD_NEXT, "pwritev64");
    if (!next) next = (pwritev_fn)dlsym(RTLD_NEXT, "pwritev");
    if (!next) {
        errno = EIO;
        return -1;
    }
    return next(fd, iov, count, offset);
#endif
}

static int names_target(int fd) {
    const char *target = getenv("FX_TEST_WRITE_TARGET");
    const char *suffix = getenv("FX_TEST_WRITE_SUFFIX");
    char actual[PATH_MAX], expected[PATH_MAX];
    if (target ? !realpath(target, expected) : !suffix) return 0;
#ifdef __APPLE__
    if (fcntl(fd, F_GETPATH, actual)) return 0;
#else
    char link[64];
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    ssize_t path_bytes = readlink(link, actual, sizeof(actual) - 1);
    if (path_bytes < 0 || (size_t)path_bytes >= sizeof(actual) - 1) return 0;
    actual[path_bytes] = 0;
#endif
    size_t actual_len = strlen(actual), suffix_len = suffix ? strlen(suffix) : 0;
    int named = target ? !strcmp(actual, expected)
                       : actual_len >= suffix_len && !strcmp(actual + actual_len - suffix_len, suffix);
    struct stat state;
    return named && !fstat(fd, &state) && S_ISREG(state.st_mode);
}

static void note(const char *what, size_t kept, size_t total) {
    const char *record = getenv("FX_TEST_WRITE_RECORD");
    if (!record) return;
    int log = open(record, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (log < 0) return;
    dprintf(log, "%s kept=%zu of=%zu\n", what, kept, total);
    close(log);
}

static ssize_t injected_pwritev(int fd, const struct iovec *iov, int count, off_t offset) {
    if (atomic_load(&failing_fd) == fd) {
        atomic_store(&failing_fd, -1);
        note("refused", 0, 0);
        errno = EFBIG;
        return -1;
    }
    const char *match = getenv("FX_TEST_WRITE_MATCH");
    const char *keep_after = getenv("FX_TEST_WRITE_KEEP_AFTER");
    if (!match || !keep_after || atomic_load(&fired) || !names_target(fd)) return real_pwritev(fd, iov, count, offset);
    size_t total = 0;
    for (int i = 0; i < count; i++) total += iov[i].iov_len;
    char *bytes = malloc(total + 1);
    if (!bytes) return real_pwritev(fd, iov, count, offset);
    size_t at = 0;
    for (int i = 0; i < count; i++) {
        memcpy(bytes + at, iov[i].iov_base, iov[i].iov_len);
        at += iov[i].iov_len;
    }
    bytes[total] = 0;
    const char *found = strstr(bytes, match);
    const char *line_end = found ? strchr(found, '\n') : NULL;
    if (!line_end) {
        free(bytes);
        return real_pwritev(fd, iov, count, offset);
    }
    size_t keep = (size_t)(line_end - bytes) + 1 + (size_t)strtoul(keep_after, NULL, 10);
    if (keep >= total) {
        free(bytes);
        return real_pwritev(fd, iov, count, offset);
    }
    atomic_store(&fired, 1);
    struct iovec prefix = { .iov_base = bytes, .iov_len = keep };
    ssize_t wrote = real_pwritev(fd, &prefix, 1, offset);
    free(bytes);
    if (wrote < 0) return wrote;
    atomic_store(&failing_fd, fd);
    note("cut", (size_t)wrote, total);
    return wrote;
}

#ifdef __APPLE__
__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; }
binding = { (const void *)injected_pwritev, (const void *)pwritev };
#else
ssize_t pwritev64(int fd, const struct iovec *iov, int count, off_t offset) {
    return injected_pwritev(fd, iov, count, offset);
}
ssize_t pwritev(int fd, const struct iovec *iov, int count, off_t offset) {
    return injected_pwritev(fd, iov, count, offset);
}
#endif
