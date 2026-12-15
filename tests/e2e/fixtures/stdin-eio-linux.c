// Answers stdin the way a revoked terminal does on macOS 15, so a Linux run can
// reach the same failed read. Loaded with LD_PRELOAD on Linux.
//
// While the file named by FX_STDIN_EIO_ARM exists:
//   poll on stdin   reports POLLIN only, never POLLHUP or POLLNVAL
//   read on stdin   fails with EIO
//   isatty on stdin answers 0, unless FX_STDIN_KEEP_ISATTY is set, so a test
//   can pass a terminal check that runs before the revoke
// With FX_STDIN_HANGUP_EOF also set, read on stdin ends the input (0 bytes)
// instead, and poll reports POLLHUP, as a hung-up terminal does.
// Each rewritten answer appends a line to FX_STDIN_EIO_RECORD. Before the file
// exists, and for every other descriptor, each call passes through to libc.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/uio.h>
#include <unistd.h>

static int armed(void) {
    const char *arm = getenv("FX_STDIN_EIO_ARM");
    return arm != NULL && access(arm, F_OK) == 0;
}

static int hangs_up_at_eof(void) {
    return getenv("FX_STDIN_HANGUP_EOF") != NULL;
}

static int revoked_read = 0;

static int keeps_isatty(void) {
    return getenv("FX_STDIN_KEEP_ISATTY") != NULL && !revoked_read;
}

static void record(const char *what) {
    const char *file = getenv("FX_STDIN_EIO_RECORD");
    if (file == NULL) return;
    int fd = open(file, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return;
    dprintf(fd, "%s\n", what);
    close(fd);
}

ssize_t read(int fd, void *buf, size_t count) {
    static ssize_t (*real_read)(int, void *, size_t);
    if (real_read == NULL) real_read = (ssize_t (*)(int, void *, size_t))dlsym(RTLD_NEXT, "read");
    if (fd == STDIN_FILENO && armed()) {
        if (hangs_up_at_eof()) {
            record("read-eof");
            return 0;
        }
        record("read-eio");
        revoked_read = 1;
        errno = EIO;
        return -1;
    }
    return real_read(fd, buf, count);
}

// Zig's file reader asks for a positional read first; a terminal refuses it
// with ESPIPE, and the reader then reads with readv.
ssize_t preadv64(int fd, const struct iovec *iov, int count, off64_t offset) {
    static ssize_t (*real_preadv64)(int, const struct iovec *, int, off64_t);
    if (real_preadv64 == NULL) real_preadv64 = (ssize_t (*)(int, const struct iovec *, int, off64_t))dlsym(RTLD_NEXT, "preadv64");
    if (fd == STDIN_FILENO && armed()) {
        record("preadv64-espipe");
        errno = ESPIPE;
        return -1;
    }
    return real_preadv64(fd, iov, count, offset);
}

ssize_t readv(int fd, const struct iovec *iov, int count) {
    static ssize_t (*real_readv)(int, const struct iovec *, int);
    if (real_readv == NULL) real_readv = (ssize_t (*)(int, const struct iovec *, int))dlsym(RTLD_NEXT, "readv");
    if (fd == STDIN_FILENO && armed()) {
        if (hangs_up_at_eof()) {
            record("readv-eof");
            return 0;
        }
        record("readv-eio");
        revoked_read = 1;
        errno = EIO;
        return -1;
    }
    return real_readv(fd, iov, count);
}

int isatty(int fd) {
    static int (*real_isatty)(int);
    if (real_isatty == NULL) real_isatty = (int (*)(int))dlsym(RTLD_NEXT, "isatty");
    if (fd == STDIN_FILENO && armed() && !keeps_isatty()) {
        record("isatty-0");
        errno = ENOTTY;
        return 0;
    }
    return real_isatty(fd);
}

int poll(struct pollfd *fds, nfds_t count, int timeout) {
    static int (*real_poll)(struct pollfd *, nfds_t, int);
    if (real_poll == NULL) real_poll = (int (*)(struct pollfd *, nfds_t, int))dlsym(RTLD_NEXT, "poll");
    int has_stdin = 0;
    for (nfds_t i = 0; i < count; i++) {
        if (fds[i].fd == STDIN_FILENO) has_stdin = 1;
    }
    if (!has_stdin || !armed()) return real_poll(fds, count, timeout);
    int ready = 0;
    for (nfds_t i = 0; i < count; i++) {
        if (fds[i].fd != STDIN_FILENO) {
            fds[i].revents = 0;
        } else {
            fds[i].revents = hangs_up_at_eof() ? POLLHUP : (fds[i].events & POLLIN);
        }
        if (fds[i].revents != 0) ready++;
    }
    return ready;
}
