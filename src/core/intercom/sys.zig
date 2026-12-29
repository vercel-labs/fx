//! Low-level POSIX helpers for Intercom discovery and spool files.
//!
//! Uses `std.os.linux` directly on Linux (paired with `std.os.linux.errno`,
//! avoiding `std.posix.system` -> `std.c` divergence when `link_libc = true`)
//! and `std.posix.system` on macOS. Never imports `std.c` directly, so
//! standalone TLA+ lab drivers compile without `-lc` on Linux. On unsupported
//! platforms every operation fails closed at runtime with `error.Unsupported`
//! or `null`.

const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const posix = std.posix;
const system = posix.system;
const linux = std.os.linux;

pub const supported = builtin.target.os.tag == .linux or builtin.target.os.tag == .macos;
pub const max_scope_bytes = 64;
const max_name_bytes = 255;

pub const DirStamp = struct {
    dev: u64,
    ino: u64,
    size: u64,
    mtime_ns: i128,
    ctime_ns: i128,

    pub fn eql(a: DirStamp, b: DirStamp) bool {
        return a.dev == b.dev and a.ino == b.ino and a.size == b.size and a.mtime_ns == b.mtime_ns and a.ctime_ns == b.ctime_ns;
    }
};

/// Returns `(dev, ino, size, mtime_ns, ctime_ns)` for a private directory `dir`
/// without inspecting `nlink`.
pub fn dirStamp(dir: Io.Dir) ?DirStamp {
    const info = statFd(dir.handle) catch return null;
    if (!isDirPrivate(info)) return null;
    return .{
        .dev = info.dev,
        .ino = info.ino,
        .size = info.size,
        .mtime_ns = info.mtime_ns,
        .ctime_ns = info.ctime_ns,
    };
}

/// Whether single-component `name` inside `parent` still refers to the same
/// `(dev, ino)` directory as `dir`.
pub fn dirStillAt(parent: Io.Dir, dir: Io.Dir, name: []const u8) bool {
    if (comptime !supported) return false;
    const held = statFd(dir.handle) catch return false;
    const at_path = statAtNoFollow(parent.handle, name) catch return false;
    return (at_path.mode & posix.S.IFMT) == posix.S.IFDIR and
        held.dev == at_path.dev and held.ino == at_path.ino;
}

pub const FileInfo = struct {
    dev: u64,
    ino: u64,
    mode: u32,
    nlink: u64,
    uid: u32,
    size: u64,
    mtime_ns: i128,
    ctime_ns: i128,
};

const StatError = error{ FileNotFound, AccessDenied, NotDir, NameTooLong, Unsupported, Unexpected };
pub const OpenError = error{
    FileNotFound,
    PathAlreadyExists,
    AccessDenied,
    SymLinkLoop,
    IsDir,
    NotDir,
    NotRegular,
    NameTooLong,
    Unsupported,
    Unexpected,
};
pub const PrivateDirError = error{ NotOwned, InvalidName } || OpenError || StatError;
const LockResult = enum { acquired, busy, unsupported };
pub const LockError = error{ Unsupported, Unexpected };
pub const SyncError = error{ InputOutput, Unsupported, Unexpected };
pub const RenameError = error{ FileNotFound, AccessDenied, IsDir, NotDir, NotSameFileSystem, NameTooLong, Unsupported, Unexpected };

fn effectiveUid() u32 {
    if (comptime builtin.target.os.tag == .linux) return linux.geteuid();
    if (comptime builtin.target.os.tag == .macos) return @intCast(system.geteuid());
    return std.math.maxInt(u32);
}

/// Returns the current process ID as a positive `i32`.
pub fn processId() i32 {
    if (comptime !supported) return 0;
    return @intCast(system.getpid());
}

/// Reads the OS hostname into `buf` without hitting `std.posix.gethostname`'s
/// 64-byte glibc truncation/unreachable trap. Returns `""` on failure or
/// unsupported platforms (callers sanitize via `contact.recordHost`, which
/// copies `"unknown"` into the destination buffer).
pub fn hostName(buf: *[255]u8) []const u8 {
    if (comptime builtin.target.os.tag == .macos) {
        var raw: [256]u8 = undefined;
        var len: usize = raw.len;
        if (posix.errno(system.sysctlbyname("kern.hostname", &raw, &len, null, 0)) != .SUCCESS) {
            return "";
        }
        const slice = std.mem.trimEnd(u8, raw[0..len], "\x00");
        const n = @min(slice.len, buf.len);
        @memcpy(buf[0..n], slice[0..n]);
        return buf[0..n];
    } else if (comptime builtin.target.os.tag == .linux) {
        var uts: linux.utsname = undefined;
        if (linux.errno(linux.uname(&uts)) != .SUCCESS) return "";
        const slice = std.mem.sliceTo(&uts.nodename, 0);
        const n = @min(slice.len, buf.len);
        @memcpy(buf[0..n], slice[0..n]);
        return buf[0..n];
    } else {
        return "";
    }
}

/// Whether `info` describes a regular file owned by the effective UID with a
/// single hard link (rejects FIFOs, devices, sockets, and hard-link aliasing).
pub fn isRegularOwnedSingleLink(info: FileInfo) bool {
    return isRegularOwned(info) and info.nlink == 1;
}

/// Whether `info` describes a regular file owned by the effective UID regardless
/// of hard-link count (used only to reclaim expired inbox-internal `tmp/` twins
/// left behind by a crashed `hardLinkAt` fallback).
pub fn isRegularOwned(info: FileInfo) bool {
    if (comptime !supported) return false;
    return (info.mode & posix.S.IFMT) == posix.S.IFREG and
        info.uid == effectiveUid();
}

/// Whether `info` describes a directory owned by the effective UID.
pub fn isDirOwned(info: FileInfo) bool {
    if (comptime !supported) return false;
    return (info.mode & posix.S.IFMT) == posix.S.IFDIR and info.uid == effectiveUid();
}

/// Whether `info` describes a symlink owned by the effective UID.
pub fn isSymlinkOwned(info: FileInfo) bool {
    if (comptime !supported) return false;
    return (info.mode & posix.S.IFMT) == posix.S.IFLNK and info.uid == effectiveUid();
}

/// Whether `info` describes a Unix socket owned by the effective UID.
pub fn isSocketOwned(info: FileInfo) bool {
    if (comptime !supported) return false;
    return (info.mode & posix.S.IFMT) == posix.S.IFSOCK and info.uid == effectiveUid();
}

/// Whether `info` describes a Unix socket owned by the effective UID with no
/// group or world permission bits (`mode & 0o077 == 0`).
pub fn isSocketPrivate(info: FileInfo) bool {
    return isSocketOwned(info) and (info.mode & 0o077) == 0;
}

/// Whether `info` describes a directory owned by the effective UID with no
/// group or world permission bits (`mode & 0o077 == 0`).
pub fn isDirPrivate(info: FileInfo) bool {
    return isDirOwned(info) and (info.mode & 0o077) == 0;
}

/// Whether `info` describes a safe fallback temporary base directory: either
/// owned by the effective UID with no group/other write bits (`0o022 == 0`),
/// or sticky (`S_ISVTX`) and owned by root or the effective UID (such as `/tmp`).
pub fn isSafeFallbackBase(info: FileInfo) bool {
    if (comptime !supported) return false;
    if ((info.mode & posix.S.IFMT) != posix.S.IFDIR) return false;
    if (info.uid == effectiveUid() and (info.mode & 0o022) == 0) return true;
    return (info.uid == 0 or info.uid == effectiveUid()) and (info.mode & posix.S.ISVTX) != 0;
}

const OpenedDir = struct {
    dir: Io.Dir,
    private: bool,
};

const InspectedDir = union(enum) {
    dir: OpenedDir,
    missing,
    unsafe,
    other,
};

/// Opens an existing single-component directory inside `parent` read-only
/// without following symlinks, classifying missing entries, symlinks or
/// unowned/non-private unreadable entries (`.unsafe`), and open owned
/// directories with whether no group/other permission bits (`0o077`) are set.
fn inspectDirAt(parent: Io.Dir, name: []const u8) InspectedDir {
    if (comptime !supported) return .other;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return .other;
    const fd = rawOpenAt(parent.handle, z, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        error.SymLinkLoop, error.NotDir, error.AccessDenied => blk: {
            const info = statAtNoFollow(parent.handle, name) catch |stat_err| {
                break :blk if (stat_err == error.FileNotFound) .missing else .other;
            };
            const kind = info.mode & posix.S.IFMT;
            if (kind == posix.S.IFLNK) break :blk .unsafe;
            if (kind == posix.S.IFDIR and !isDirPrivate(info)) break :blk .unsafe;
            break :blk .other;
        },
        else => .other,
    };
    const info = statFd(fd) catch {
        _ = system.close(fd);
        return .other;
    };
    if ((info.mode & posix.S.IFMT) != posix.S.IFDIR) {
        _ = system.close(fd);
        return .other;
    }
    if (info.uid != effectiveUid()) {
        _ = system.close(fd);
        return .unsafe;
    }
    return .{ .dir = .{
        .dir = .{ .handle = fd },
        .private = isDirPrivate(info),
    } };
}

/// Inspects an existing single-component directory inside `parent`, counting
/// `.unsafe`, `.other`, and non-private (`0o077 != 0`) directories in
/// `bad_permissions`. Returns `null` when missing or not safely openable as an
/// owned directory (only `.missing` leaves `bad_permissions` unchanged).
pub fn openInspectedDirAt(parent: Io.Dir, name: []const u8, bad_permissions: *usize) ?OpenedDir {
    return switch (inspectDirAt(parent, name)) {
        .dir => |d| {
            if (!d.private) bad_permissions.* += 1;
            return d;
        },
        .missing => null,
        .unsafe, .other => {
            bad_permissions.* += 1;
            return null;
        },
    };
}

/// Opens an existing directory at `path` (up to 255 bytes) without requiring an
/// `Io` handle, allowing symlinks in ancestor components (such as `/tmp`).
pub fn openExistingDirPath(path: []const u8) OpenError!Io.Dir {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toPosixPath(&z_buf, path) orelse return error.NameTooLong;
    const fd = try rawOpenAt(system.AT.FDCWD, z, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0);
    return .{ .handle = fd };
}

/// On Linux, opens a single-component entry inside `dir_fd` with
/// `O_PATH | O_NOFOLLOW | O_CLOEXEC` so the caller can pin and stat a socket
/// inode before addressing it via `/proc/self/fd/<fd>`.
pub fn openPathNoFollowAt(dir_fd: posix.fd_t, name: []const u8) OpenError!posix.fd_t {
    if (comptime builtin.target.os.tag != .linux) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return error.NameTooLong;
    while (true) {
        const rc = linux.openat(dir_fd, z, .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
        return switch (linux.errno(rc)) {
            .SUCCESS => @intCast(rc),
            .INTR => continue,
            .NOENT => error.FileNotFound,
            .ACCES, .PERM, .ROFS => error.AccessDenied,
            .LOOP => error.SymLinkLoop,
            .NOTDIR => error.NotDir,
            .NAMETOOLONG => error.NameTooLong,
            else => error.Unexpected,
        };
    }
}

/// Closes a raw descriptor without requiring an `Io` handle.
pub fn closeFd(fd: posix.fd_t) void {
    if (comptime builtin.target.os.tag == .linux) {
        _ = linux.close(fd);
    } else if (comptime builtin.target.os.tag == .macos) {
        _ = system.close(fd);
    }
}

/// Opens an existing single-component directory inside `parent` without
/// following symlinks, verifying it is owned by the effective UID and has no
/// group/other permission bits (`0o077 == 0`).
pub fn openPrivateDirAt(parent: Io.Dir, name: []const u8) PrivateDirError!Io.Dir {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return error.InvalidName;
    const fd = try rawOpenAt(parent.handle, z, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0);
    const info = statFd(fd) catch |err| {
        _ = system.close(fd);
        return err;
    };
    if (!isDirPrivate(info)) {
        _ = system.close(fd);
        return error.NotOwned;
    }
    return .{ .handle = fd };
}

/// Opens or creates (`0o700`) a single-component directory inside `parent`
/// without following symlinks, failing closed if it is not owned by the
/// effective UID or has any group/other permission bits set.
pub fn openOrCreatePrivateDirAt(parent: Io.Dir, name: []const u8) PrivateDirError!Io.Dir {
    if (comptime !supported) return error.Unsupported;
    return openPrivateDirAt(parent, name) catch |err| switch (err) {
        error.FileNotFound => {
            var z_buf: [max_name_bytes + 1]u8 = undefined;
            const z = toSingleComponentName(&z_buf, name) orelse return error.InvalidName;
            try rawMkdirAt(parent.handle, z, 0o700);
            return openPrivateDirAt(parent, name);
        },
        else => return err,
    };
}

/// Stats an open file descriptor without referencing its path.
pub fn statFd(fd: posix.fd_t) StatError!FileInfo {
    if (comptime builtin.target.os.tag == .linux) {
        var stx: linux.Statx = std.mem.zeroes(linux.Statx);
        const mask = requiredLinuxStatxMask();
        while (true) {
            const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &stx);
            switch (linux.errno(rc)) {
                .SUCCESS => return fromLinuxStatx(stx),
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                .NOTDIR => return error.NotDir,
                else => return error.Unexpected,
            }
        }
    } else if (comptime builtin.target.os.tag == .macos) {
        var st: system.Stat = undefined;
        while (true) {
            const rc = system.fstat(fd, &st);
            switch (posix.errno(rc)) {
                .SUCCESS => return fromDarwinStat(st),
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                .NOTDIR => return error.NotDir,
                else => return error.Unexpected,
            }
        }
    } else return error.Unsupported;
}

/// Stats `name` inside `dir_fd` without following a trailing symlink.
pub fn statAtNoFollow(dir_fd: posix.fd_t, name: []const u8) StatError!FileInfo {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return error.NameTooLong;
    if (comptime builtin.target.os.tag == .linux) {
        var stx: linux.Statx = std.mem.zeroes(linux.Statx);
        const mask = requiredLinuxStatxMask();
        while (true) {
            const rc = linux.statx(dir_fd, z, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT, mask, &stx);
            switch (linux.errno(rc)) {
                .SUCCESS => return fromLinuxStatx(stx),
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                .NOTDIR => return error.NotDir,
                .NAMETOOLONG => return error.NameTooLong,
                else => return error.Unexpected,
            }
        }
    } else if (comptime builtin.target.os.tag == .macos) {
        var st: system.Stat = undefined;
        while (true) {
            const rc = system.fstatat(dir_fd, z, &st, posix.AT.SYMLINK_NOFOLLOW);
            switch (posix.errno(rc)) {
                .SUCCESS => return fromDarwinStat(st),
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                .NOTDIR => return error.NotDir,
                .NAMETOOLONG => return error.NameTooLong,
                else => return error.Unexpected,
            }
        }
    } else unreachable;
}

/// Whether `name` in `dir` still refers to the same `(dev, ino)` as `file`.
pub fn stillAt(dir: Io.Dir, file: Io.File, name: []const u8) bool {
    if (comptime !supported) return false;
    const held = statFd(file.handle) catch return false;
    const at_path = statAtNoFollow(dir.handle, name) catch return false;
    return held.dev == at_path.dev and held.ino == at_path.ino;
}

/// Opens an existing file at `name` in `dir` with `O_NOFOLLOW | O_NONBLOCK |
/// O_CLOEXEC` and verifies it is a regular, UID-owned, single-link file.
pub fn openRegularAt(dir: Io.Dir, name: []const u8, read_write: bool) OpenError!Io.File {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return error.NameTooLong;
    const flags: posix.O = .{
        .ACCMODE = if (read_write) .RDWR else .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    };
    const fd = try rawOpenAt(dir.handle, z, flags, 0);
    const info = statFd(fd) catch {
        _ = system.close(fd);
        return error.NotRegular;
    };
    if (!isRegularOwnedSingleLink(info)) {
        _ = system.close(fd);
        return error.NotRegular;
    }
    return .{ .handle = fd, .flags = .{ .nonblocking = true } };
}

/// Opens or creates a regular read-write file at `name` in `dir` (for
/// non-unlinked coordination locks such as `.take.lock` and `drain.lock`),
/// verifying it is regular, owned by the effective UID, single-linked, and
/// has no group or world permission bits (`0o077 == 0`).
pub fn openOrCreateRegularAt(dir: Io.Dir, name: []const u8, mode: u32) OpenError!Io.File {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return error.NameTooLong;
    // Create with O_CREAT | O_EXCL first and fall back to opening without O_CREAT
    // on EEXIST, retrying ENOENT on a concurrent unlink. On Darwin 27.3.0,
    // concurrent `openat(..., O_CREAT)` without `O_EXCL` can fail with ENOENT.
    const create_flags: posix.O = .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    };
    const open_flags: posix.O = .{
        .ACCMODE = .RDWR,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    };
    const max_attempts = 16;
    const fd = blk: {
        for (0..max_attempts) |_| {
            if (rawOpenAt(dir.handle, z, create_flags, mode)) |created_fd| {
                break :blk created_fd;
            } else |err| switch (err) {
                error.PathAlreadyExists => {
                    break :blk rawOpenAt(dir.handle, z, open_flags, 0) catch |open_err| switch (open_err) {
                        error.FileNotFound => continue,
                        else => return open_err,
                    };
                },
                else => return err,
            }
        }
        return error.FileNotFound;
    };
    const info = statFd(fd) catch {
        _ = system.close(fd);
        return error.NotRegular;
    };
    if (!isRegularOwnedSingleLink(info) or (info.mode & 0o077) != 0) {
        _ = system.close(fd);
        return error.NotRegular;
    }
    return .{ .handle = fd, .flags = .{ .nonblocking = true } };
}

/// Creates a brand-new regular file at `name` in `dir` with `O_CREAT | O_EXCL |
/// O_NOFOLLOW | O_CLOEXEC`.
pub fn createExclusiveAt(dir: Io.Dir, name: []const u8, read_write: bool, mode: u32) OpenError!Io.File {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return error.NameTooLong;
    const flags: posix.O = .{
        .ACCMODE = if (read_write) .RDWR else .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    };
    const fd = try rawOpenAt(dir.handle, z, flags, mode);
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

/// Attempts a non-blocking `flock` on `file`. Filesystems without `flock`
/// support return `.unsupported` so callers treat the record as unreadable
/// rather than stale.
pub fn tryLock(file: Io.File, exclusive: bool) LockError!LockResult {
    if (comptime !supported) return error.Unsupported;
    const op: i32 = if (exclusive) (posix.LOCK.EX | posix.LOCK.NB) else (posix.LOCK.SH | posix.LOCK.NB);
    while (true) {
        const rc = system.flock(file.handle, op);
        const err = posix.errno(rc);
        if (err == .SUCCESS) return .acquired;
        if (err == .INTR) continue;
        if (err == .AGAIN) return .busy;
        if (err == .OPNOTSUPP or err == .NOLCK or err == .NOSYS) return .unsupported;
        // On Darwin, raw EOPNOTSUPP (102) differs from ENOTSUP (45) on some mounts.
        if (comptime builtin.target.os.tag == .macos) {
            if (@backingInt(err) == 102) return .unsupported;
        }
        return error.Unexpected;
    }
}

/// Reads `file` up to `@min(buf.len, max_bytes)` bytes, returning
/// `error.StreamTooLong` if at least one more byte remains in `file`.
pub fn readFileLimited(file: Io.File, buf: []u8, max_bytes: usize) error{ StreamTooLong, ReadFailed }![]u8 {
    if (comptime !supported) return error.ReadFailed;
    const cap = @min(buf.len, max_bytes +| 1);
    var total: usize = 0;
    while (total < cap) {
        const rc = system.read(file.handle, buf[total..].ptr, cap - total);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) break;
                total += n;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
    if (total > max_bytes) return error.StreamTooLong;
    if (total == buf.len) {
        var extra: [1]u8 = undefined;
        while (true) {
            const rc = system.read(file.handle, &extra, 1);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if (@as(usize, @intCast(rc)) > 0) return error.StreamTooLong;
                    break;
                },
                .INTR => continue,
                else => return error.ReadFailed,
            }
        }
    }
    return buf[0..total];
}

/// Writes every byte of `data` to `file`.
pub fn writeAll(file: Io.File, data: []const u8) error{WriteFailed}!void {
    if (comptime !supported) return error.WriteFailed;
    var off: usize = 0;
    while (off < data.len) {
        const rc = system.write(file.handle, data[off..].ptr, data.len - off);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) return error.WriteFailed;
                off += n;
            },
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

/// Flushes `file` data and metadata to storage (matches repository RULES D1 `fsync`
/// durability contract; does not issue macOS `F_FULLFSYNC`).
pub fn syncFile(file: Io.File) SyncError!void {
    if (comptime !supported) return error.Unsupported;
    while (true) {
        switch (posix.errno(system.fsync(file.handle))) {
            .SUCCESS => return,
            .INTR => continue,
            .IO, .NOSPC, .DQUOT => return error.InputOutput,
            else => return error.Unexpected,
        }
    }
}

/// Flushes directory metadata, propagating durability failures (`EIO`, `ENOSPC`,
/// `EDQUOT`) while ignoring `EINVAL`, `EROFS`, and `EOPNOTSUPP` (plus Darwin
/// raw errno `102`) returned by virtual filesystems. Callers must open `dir`
/// with `.iterate = true`.
pub fn trySyncDir(dir: Io.Dir) SyncError!void {
    if (comptime !supported) return error.Unsupported;
    while (true) {
        const err = posix.errno(system.fsync(dir.handle));
        if (err == .SUCCESS or err == .INVAL or err == .ROFS or err == .OPNOTSUPP) return;
        if (err == .INTR) continue;
        if (comptime builtin.target.os.tag == .macos) {
            // On Darwin, `.OPNOTSUPP` is `ENOTSUP` (45); raw `EOPNOTSUPP` is 102.
            if (@backingInt(err) == 102) return;
        }
        return switch (err) {
            .IO, .NOSPC, .DQUOT => error.InputOutput,
            else => error.Unexpected,
        };
    }
}

/// Best-effort directory `fsync` kept for callers in `contacts.zig` that do not
/// yet propagate `SyncError`. Durable spool mutations call `trySyncDir`.
pub fn syncDir(dir: Io.Dir) void {
    trySyncDir(dir) catch {
        // Callers in `contacts.zig` remain best-effort.
    };
}

/// Atomically renames `old_name` in `old_dir` to `new_name` in `new_dir`.
pub fn renameAt(old_dir: Io.Dir, old_name: []const u8, new_dir: Io.Dir, new_name: []const u8) RenameError!void {
    if (comptime !supported) return error.Unsupported;
    var old_buf: [max_name_bytes + 1]u8 = undefined;
    var new_buf: [max_name_bytes + 1]u8 = undefined;
    const old_z = toSingleComponentName(&old_buf, old_name) orelse return error.NameTooLong;
    const new_z = toSingleComponentName(&new_buf, new_name) orelse return error.NameTooLong;
    while (true) {
        switch (posix.errno(system.renameat(old_dir.handle, old_z, new_dir.handle, new_z))) {
            .SUCCESS => return,
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .ACCES, .PERM, .ROFS => return error.AccessDenied,
            .ISDIR => return error.IsDir,
            .NOTDIR => return error.NotDir,
            .XDEV => return error.NotSameFileSystem,
            .NAMETOOLONG => return error.NameTooLong,
            else => return error.Unexpected,
        }
    }
}

const UnlinkResult = enum { removed, missing, failed };

/// Unlinks `name` inside `dir`, distinguishing removal, absence, and failure.
pub fn unlinkAtStatus(dir: Io.Dir, name: []const u8) UnlinkResult {
    if (comptime !supported) return .failed;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return .failed;
    while (true) {
        switch (posix.errno(system.unlinkat(dir.handle, z, 0))) {
            .SUCCESS => return .removed,
            .NOENT => return .missing,
            .INTR => continue,
            else => return .failed,
        }
    }
}

/// Unlinks `name` inside `dir`, returning `true` when the entry was removed.
pub fn tryUnlinkAt(dir: Io.Dir, name: []const u8) bool {
    return unlinkAtStatus(dir, name) == .removed;
}

/// Best-effort unlink of `name` inside `dir`.
pub fn unlinkAt(dir: Io.Dir, name: []const u8) void {
    _ = tryUnlinkAt(dir, name);
}

/// Removes an empty single-component directory `name` inside `parent`.
pub fn removeDirAt(parent: Io.Dir, name: []const u8) bool {
    if (comptime !supported) return false;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return false;
    while (true) {
        const err = if (comptime builtin.target.os.tag == .linux)
            linux.errno(linux.unlinkat(parent.handle, z, linux.AT.REMOVEDIR))
        else
            posix.errno(system.unlinkat(parent.handle, z, posix.AT.REMOVEDIR));
        switch (err) {
            .SUCCESS => return true,
            .INTR => continue,
            // Best-effort cleanup: concurrent removal, non-empty dir, or permission error returns false.
            else => return false,
        }
    }
}

/// Creates a brand-new `0o700` single-component directory inside `parent`
/// (failing with `error.PathAlreadyExists` if it already exists) and opens it
/// with `openPrivateDirAt`.
pub fn createExclusivePrivateDirAt(parent: Io.Dir, name: []const u8) PrivateDirError!Io.Dir {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return error.InvalidName;
    while (true) {
        const err = if (comptime builtin.target.os.tag == .linux)
            linux.errno(linux.mkdirat(parent.handle, z, 0o700))
        else
            posix.errno(system.mkdirat(parent.handle, z, 0o700));
        switch (err) {
            .SUCCESS => break,
            .INTR => continue,
            .EXIST => return error.PathAlreadyExists,
            .NOENT => return error.FileNotFound,
            .ACCES, .PERM, .ROFS => return error.AccessDenied,
            .LOOP => return error.SymLinkLoop,
            .NOTDIR => return error.NotDir,
            .NAMETOOLONG => return error.NameTooLong,
            else => return error.Unexpected,
        }
    }
    errdefer _ = removeDirAt(parent, name);
    return openPrivateDirAt(parent, name);
}

/// Sets the mode bits of a single-component entry `name` inside `dir` without
/// following a trailing symlink (uses `fchmodat2` with `AT_SYMLINK_NOFOLLOW` on
/// Linux, verifying `!IFLNK` before `fchmodat` only on `ENOSYS`).
pub fn chmodAt(dir: Io.Dir, name: []const u8, mode: u32) OpenError!void {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toSingleComponentName(&z_buf, name) orelse return error.NameTooLong;
    if (comptime builtin.target.os.tag == .linux) {
        var use_fallback = false;
        while (true) {
            const err = if (!use_fallback)
                linux.errno(linux.fchmodat2(dir.handle, z, mode, linux.AT.SYMLINK_NOFOLLOW))
            else
                linux.errno(linux.fchmodat(dir.handle, z, mode));
            switch (err) {
                .SUCCESS => return,
                .INTR => continue,
                .NOSYS => if (!use_fallback) {
                    const info = statAtNoFollow(dir.handle, name) catch |stat_err| return switch (stat_err) {
                        error.FileNotFound => error.FileNotFound,
                        error.AccessDenied => error.AccessDenied,
                        error.NotDir => error.NotDir,
                        error.NameTooLong => error.NameTooLong,
                        error.Unsupported => error.Unsupported,
                        error.Unexpected => error.Unexpected,
                    };
                    if ((info.mode & posix.S.IFMT) == posix.S.IFLNK) return error.SymLinkLoop;
                    use_fallback = true;
                    continue;
                } else return error.Unsupported,
                .OPNOTSUPP => {
                    if (statAtNoFollow(dir.handle, name)) |info| {
                        if ((info.mode & posix.S.IFMT) == posix.S.IFLNK) return error.SymLinkLoop;
                    } else |_| {}
                    return error.Unsupported;
                },
                .NOENT => return error.FileNotFound,
                .ACCES, .PERM, .ROFS => return error.AccessDenied,
                .LOOP => return error.SymLinkLoop,
                .NOTDIR => return error.NotDir,
                .NAMETOOLONG => return error.NameTooLong,
                else => return error.Unexpected,
            }
        }
    } else {
        while (true) {
            switch (posix.errno(system.fchmodat(dir.handle, z, @intCast(mode), posix.AT.SYMLINK_NOFOLLOW))) {
                .SUCCESS => return,
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES, .PERM, .ROFS => return error.AccessDenied,
                .LOOP => return error.SymLinkLoop,
                .NOTDIR => return error.NotDir,
                .NAMETOOLONG => return error.NameTooLong,
                else => return error.Unexpected,
            }
        }
    }
}

/// Computes the boot-and-namespace-scoped discovery directory name into `buf`.
/// Fails closed (returns `null`) if the OS identifier cannot be read.
/// - macOS: 32 lowercase hex chars from `kern.bootsessionuuid` (dashes stripped).
/// - Linux: `<boot_id32>-<pid_ns_ino>`.
pub fn scopeId(buf: *[max_scope_bytes]u8) ?[]const u8 {
    if (comptime builtin.target.os.tag == .macos) {
        var raw: [64]u8 = undefined;
        var len: usize = raw.len;
        if (posix.errno(system.sysctlbyname("kern.bootsessionuuid", &raw, &len, null, 0)) != .SUCCESS) {
            return null;
        }
        return normalizeUuid32(raw[0..len], buf);
    } else if (comptime builtin.target.os.tag == .linux) {
        var boot_raw: [64]u8 = undefined;
        const boot_slice = readProcSmall("/proc/sys/kernel/random/boot_id", &boot_raw) orelse return null;
        var boot_hex: [32]u8 = undefined;
        const boot32 = normalizeUuid32(boot_slice, &boot_hex) orelse return null;
        const ns_fd = rawOpenAt(system.AT.FDCWD, "/proc/self/ns/pid", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
        defer _ = system.close(ns_fd);
        const ns_info = statFd(ns_fd) catch return null;
        var w: Io.Writer = .fixed(buf);
        w.writeAll(boot32) catch return null;
        w.writeByte('-') catch return null;
        w.printInt(ns_info.ino, 10, .lower, .{}) catch return null;
        return w.buffered();
    } else {
        return null;
    }
}

const HardLinkError = error{ PathAlreadyExists, FileNotFound, NotSameFileSystem, NameTooLong, Unsupported, Unexpected };

/// Creates a hard link `new_name` in `new_dir` pointing to `old_name` in
/// `old_dir` without following symlinks (`flags = 0`). Uses raw syscalls so
/// `EPERM`, `EOPNOTSUPP`, `ENOSYS`, `EINVAL`, and Darwin raw errno `102` map
/// cleanly to `error.Unsupported` instead of `Io.Dir.hardLink`'s `Unexpected`.
fn hardLinkAt(old_dir: Io.Dir, old_name: []const u8, new_dir: Io.Dir, new_name: []const u8) HardLinkError!void {
    if (comptime !supported) return error.Unsupported;
    var old_buf: [max_name_bytes + 1]u8 = undefined;
    var new_buf: [max_name_bytes + 1]u8 = undefined;
    const old_z = toSingleComponentName(&old_buf, old_name) orelse return error.NameTooLong;
    const new_z = toSingleComponentName(&new_buf, new_name) orelse return error.NameTooLong;
    while (true) {
        const err = if (comptime builtin.target.os.tag == .linux)
            linux.errno(linux.linkat(old_dir.handle, old_z, new_dir.handle, new_z, 0))
        else
            posix.errno(system.linkat(old_dir.handle, old_z, new_dir.handle, new_z, 0));
        if (err == .SUCCESS) return;
        if (err == .INTR) continue;
        if (comptime builtin.target.os.tag == .macos) {
            if (@backingInt(err) == 102) return error.Unsupported;
        }
        return switch (err) {
            .EXIST => error.PathAlreadyExists,
            .NOENT => error.FileNotFound,
            .XDEV => error.NotSameFileSystem,
            .NAMETOOLONG => error.NameTooLong,
            .ACCES, .PERM, .ROFS, .OPNOTSUPP, .NOSYS, .INVAL => error.Unsupported,
            else => error.Unexpected,
        };
    }
}

/// Atomically renames `old_name` to `new_name` only if `new_name` does not
/// already exist (`renameat2` with `RENAME_NOREPLACE` on Linux, `renameatx_np`
/// with `RENAME_EXCL` on macOS, falling back to `hardLinkAt` + `unlinkAt` only
/// on `ENOSYS`, `EINVAL`, `EOPNOTSUPP`/`ENOTSUP`, or Darwin raw errno `102`).
/// Never calls `Io.Dir.renamePreserve`.
pub fn renameNoReplaceAt(old_dir: Io.Dir, old_name: []const u8, new_dir: Io.Dir, new_name: []const u8) HardLinkError!void {
    if (comptime !supported) return error.Unsupported;
    if (comptime builtin.target.os.tag == .linux or builtin.target.os.tag == .macos) {
        var old_buf: [max_name_bytes + 1]u8 = undefined;
        var new_buf: [max_name_bytes + 1]u8 = undefined;
        const old_z = toSingleComponentName(&old_buf, old_name) orelse return error.NameTooLong;
        const new_z = toSingleComponentName(&new_buf, new_name) orelse return error.NameTooLong;
        while (true) {
            const err = if (comptime builtin.target.os.tag == .linux) blk: {
                const noreplace: linux.RENAME = .{ .NOREPLACE = true };
                break :blk linux.errno(linux.renameat2(old_dir.handle, old_z, new_dir.handle, new_z, noreplace));
            } else posix.errno(system.renameatx_np(old_dir.handle, old_z, new_dir.handle, new_z, .{ .EXCL = true }));
            if (err == .SUCCESS) return;
            if (err == .INTR) continue;
            if (err == .NOSYS or err == .INVAL or err == .OPNOTSUPP) break;
            if (comptime builtin.target.os.tag == .macos) {
                // On Darwin, `.OPNOTSUPP` is `ENOTSUP` (45); raw `EOPNOTSUPP` is 102.
                if (@backingInt(err) == 102) break;
            }
            return switch (err) {
                .EXIST, .NOTEMPTY => error.PathAlreadyExists,
                .NOENT => error.FileNotFound,
                .XDEV => error.NotSameFileSystem,
                .NAMETOOLONG => error.NameTooLong,
                .ACCES, .PERM, .ROFS => error.Unsupported,
                else => error.Unexpected,
            };
        }
    }
    try hardLinkAt(old_dir, old_name, new_dir, new_name);
    // Unlink the staging name immediately so no nlink == 2 orphan survives syncDir.
    unlinkAt(old_dir, old_name);
}

/// Writes 32 lowercase hexadecimal random characters into `out`.
pub fn randomHex32(io: Io, out: *[32]u8) void {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    out.* = std.fmt.bytesToHex(bytes, .lower);
}

/// Writes 16 lowercase hexadecimal random characters into `out`.
pub fn randomHex16(io: Io, out: *[16]u8) void {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    out.* = std.fmt.bytesToHex(bytes, .lower);
}

/// Writes `parts` sequentially into `buf`, returning the written slice or
/// `error.NoSpaceLeft` if the total length exceeds `buf.len`.
pub fn concatBuf(buf: []u8, parts: []const []const u8) error{NoSpaceLeft}![]u8 {
    var w: Io.Writer = .fixed(buf);
    for (parts) |part| {
        w.writeAll(part) catch return error.NoSpaceLeft;
    }
    return w.buffered();
}

/// Whether every byte in `slice` is lowercase hexadecimal (`0-9`, `a-f`).
pub fn validHexLower(slice: []const u8) bool {
    if (slice.len == 0) return false;
    for (slice) |c| {
        const ok = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
        if (!ok) return false;
    }
    return true;
}

/// Whether `scope` is a valid discovery scope segment (`1..=64` bytes of
/// lowercase ASCII alphanumerics and `-`).
pub fn validScope(scope: []const u8) bool {
    if (scope.len == 0 or scope.len > max_scope_bytes) return false;
    for (scope) |c| {
        const ok = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'z') or c == '-';
        if (!ok) return false;
    }
    return true;
}

pub fn normalizeUuid32(raw: []const u8, out: []u8) ?[]const u8 {
    if (out.len < 32) return null;
    const trimmed = std.mem.trim(u8, raw, "\x00 \t\r\n");
    var n: usize = 0;
    for (trimmed) |c| {
        if (c == '-') continue;
        if (n == 32) return null;
        if ((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f')) {
            out[n] = c;
        } else if (c >= 'A' and c <= 'F') {
            out[n] = c - 'A' + 'a';
        } else return null;
        n += 1;
    }
    return if (n == 32) out[0..32] else null;
}

fn readProcSmall(path: []const u8, buf: []u8) ?[]const u8 {
    if (buf.len == 0) return null;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toPosixPath(&z_buf, path) orelse return null;
    const fd = rawOpenAt(system.AT.FDCWD, z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer _ = system.close(fd);
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    return readFileLimited(file, buf, buf.len) catch null;
}

fn toPosixPath(buf: *[max_name_bytes + 1]u8, name: []const u8) ?[*:0]const u8 {
    if (name.len == 0 or name.len > max_name_bytes) return null;
    if (std.mem.findScalar(u8, name, 0) != null) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return buf[0..name.len :0];
}

fn toSingleComponentName(buf: *[max_name_bytes + 1]u8, name: []const u8) ?[*:0]const u8 {
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
    if (std.mem.findScalar(u8, name, '/') != null) return null;
    return toPosixPath(buf, name);
}

fn rawMkdirAt(dir_fd: posix.fd_t, z: [*:0]const u8, mode: u32) OpenError!void {
    while (true) {
        const err = if (comptime builtin.target.os.tag == .linux)
            linux.errno(linux.mkdirat(dir_fd, z, mode))
        else
            posix.errno(system.mkdirat(dir_fd, z, @intCast(mode)));
        switch (err) {
            .SUCCESS, .EXIST => return,
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .ACCES, .PERM, .ROFS => return error.AccessDenied,
            .LOOP => return error.SymLinkLoop,
            .NOTDIR => return error.NotDir,
            .NAMETOOLONG => return error.NameTooLong,
            else => return error.Unexpected,
        }
    }
}

fn rawOpenAt(dir_fd: posix.fd_t, z: [*:0]const u8, flags: posix.O, mode: u32) OpenError!posix.fd_t {
    while (true) {
        const rc = if (comptime builtin.target.os.tag == .macos)
            system.openat(dir_fd, z, flags, @as(c_uint, mode))
        else
            system.openat(dir_fd, z, flags, @as(posix.mode_t, @intCast(mode)));
        const err = posix.errno(rc);
        if (err == .SUCCESS) return @intCast(rc);
        if (err == .INTR) continue;
        if (comptime builtin.target.os.tag == .macos) {
            // Darwin returns raw EOPNOTSUPP (102) when opening a Unix socket.
            if (@backingInt(err) == 102) return error.NotRegular;
        }
        return switch (err) {
            .NOENT => error.FileNotFound,
            .EXIST => error.PathAlreadyExists,
            .ACCES, .PERM, .ROFS => error.AccessDenied,
            .LOOP => error.SymLinkLoop,
            .ISDIR => error.IsDir,
            .NOTDIR => error.NotDir,
            .NAMETOOLONG => error.NameTooLong,
            .OPNOTSUPP, .NXIO => error.NotRegular,
            else => error.Unexpected,
        };
    }
}

fn requiredLinuxStatxMask() linux.STATX {
    return .{
        .TYPE = true,
        .MODE = true,
        .NLINK = true,
        .UID = true,
        .MTIME = true,
        .CTIME = true,
        .INO = true,
        .SIZE = true,
    };
}

fn fromLinuxStatx(stx: linux.Statx) StatError!FileInfo {
    const m = stx.mask;
    if (!m.TYPE or !m.MODE or !m.NLINK or !m.UID or !m.MTIME or !m.CTIME or !m.INO or !m.SIZE) {
        return error.Unsupported;
    }
    const dev: u64 = (@as(u64, stx.dev_major) << 32) | @as(u64, stx.dev_minor);
    return .{
        .dev = dev,
        .ino = stx.ino,
        .mode = stx.mode,
        .nlink = stx.nlink,
        .uid = stx.uid,
        .size = stx.size,
        .mtime_ns = @as(i128, stx.mtime.sec) * std.time.ns_per_s + stx.mtime.nsec,
        .ctime_ns = @as(i128, stx.ctime.sec) * std.time.ns_per_s + stx.ctime.nsec,
    };
}

fn fromDarwinStat(st: anytype) FileInfo {
    return .{
        .dev = @as(u64, @intCast(@as(u32, @bitCast(st.dev)))),
        .ino = st.ino,
        .mode = st.mode,
        .nlink = st.nlink,
        .uid = st.uid,
        .size = @as(u64, @intCast(@max(st.size, 0))),
        .mtime_ns = @as(i128, st.mtimespec.sec) * std.time.ns_per_s + st.mtimespec.nsec,
        .ctime_ns = @as(i128, st.ctimespec.sec) * std.time.ns_per_s + st.ctimespec.nsec,
    };
}

test "normalizeUuid32 strips dashes, NULs, and lowercases" {
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "0123456789abcdef0123456789abcdef",
        normalizeUuid32("01234567-89AB-CDEF-0123-456789ABCDEF\x00\n", &out).?,
    );
    try std.testing.expect(normalizeUuid32("short", &out) == null);
    try std.testing.expect(normalizeUuid32("01234567-89AB-CDEF-0123-456789ABCDEG", &out) == null);
}

test "openRegularAt rejects symlinks, hard links, and readFileLimited catches overflow at buf.len" {
    if (comptime !supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const f = try createExclusiveAt(tmp.dir, "real.txt", true, 0o600);
    try writeAll(f, "abcd");
    f.close(std.testing.io);
    try std.testing.expectError(error.PathAlreadyExists, createExclusiveAt(tmp.dir, "real.txt", true, 0o600));
    try tmp.dir.symLink(std.testing.io, "real.txt", "link.txt", .{});
    try std.testing.expectError(error.SymLinkLoop, openRegularAt(tmp.dir, "link.txt", false));
    try tmp.dir.hardLink("real.txt", tmp.dir, "hard.txt", std.testing.io, .{ .follow_symlinks = false });
    try std.testing.expectError(error.NotRegular, openRegularAt(tmp.dir, "real.txt", false));
    unlinkAt(tmp.dir, "hard.txt");
    const ok = try openRegularAt(tmp.dir, "real.txt", false);
    defer ok.close(std.testing.io);
    try std.testing.expect(stillAt(tmp.dir, ok, "real.txt"));
    var small: [3]u8 = undefined;
    try std.testing.expectError(error.StreamTooLong, readFileLimited(ok, &small, 10));
}

test "openOrCreatePrivateDirAt rejects symlinks and bad components" {
    if (comptime !supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "target", .fromMode(0o700));
    try tmp.dir.symLink(std.testing.io, "target", "sym", .{});
    const sym_res = openPrivateDirAt(tmp.dir, "sym");
    // Linux returns ELOOP (SymLinkLoop); macOS returns ENOTDIR (NotDir) for O_DIRECTORY|O_NOFOLLOW.
    try std.testing.expect(sym_res == error.SymLinkLoop or sym_res == error.NotDir);
    try std.testing.expectError(error.InvalidName, openPrivateDirAt(tmp.dir, ".."));
    try std.testing.expectError(error.InvalidName, openPrivateDirAt(tmp.dir, "a/b"));
    const d = try openOrCreatePrivateDirAt(tmp.dir, "priv");
    defer d.close(std.testing.io);
    try std.testing.expect(isDirPrivate(try statFd(d.handle)));
}

test "openOrCreateRegularAt creates, reopens, and rejects symlinks, hard links, and group/world modes" {
    if (comptime !supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const first = try openOrCreateRegularAt(tmp.dir, "coord.lock", 0o600);
    const first_info = try statFd(first.handle);
    first.close(std.testing.io);
    const second = try openOrCreateRegularAt(tmp.dir, "coord.lock", 0o600);
    const second_info = try statFd(second.handle);
    second.close(std.testing.io);
    try std.testing.expectEqual(first_info.ino, second_info.ino);

    try tmp.dir.symLink(std.testing.io, "coord.lock", "sym.lock", .{});
    try std.testing.expectError(error.SymLinkLoop, openOrCreateRegularAt(tmp.dir, "sym.lock", 0o600));
    try tmp.dir.symLink(std.testing.io, "missing.lock", "dangling.lock", .{});
    try std.testing.expectError(error.SymLinkLoop, openOrCreateRegularAt(tmp.dir, "dangling.lock", 0o600));

    try tmp.dir.hardLink("coord.lock", tmp.dir, "hard.lock", std.testing.io, .{ .follow_symlinks = false });
    try std.testing.expectError(error.NotRegular, openOrCreateRegularAt(tmp.dir, "coord.lock", 0o600));
    unlinkAt(tmp.dir, "hard.lock");

    const wide = try openOrCreateRegularAt(tmp.dir, "wide.lock", 0o600);
    try wide.setPermissions(std.testing.io, .fromMode(0o644));
    wide.close(std.testing.io);
    try std.testing.expectError(error.NotRegular, openOrCreateRegularAt(tmp.dir, "wide.lock", 0o600));
}

test "scopeId returns a valid non-empty scope on supported platforms" {
    if (comptime !supported) return error.SkipZigTest;
    var buf: [max_scope_bytes]u8 = undefined;
    const scope = scopeId(&buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(validScope(scope));
}

test "renameNoReplaceAt, dirStillAt, and trySyncDir work atomically without overwriting" {
    if (comptime !supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const sub = try openOrCreatePrivateDirAt(tmp.dir, "sub");
    defer sub.close(io);
    try std.testing.expect(dirStillAt(tmp.dir, sub, "sub"));
    try std.testing.expect(!dirStillAt(tmp.dir, sub, "missing"));

    const src = try createExclusiveAt(sub, "a.tmp", false, 0o600);
    try writeAll(src, "one");
    try syncFile(src);
    src.close(io);
    try renameNoReplaceAt(sub, "a.tmp", sub, "a.txt");
    try trySyncDir(sub);
    try std.testing.expectError(error.FileNotFound, statAtNoFollow(sub.handle, "a.tmp"));
    const info = try statAtNoFollow(sub.handle, "a.txt");
    try std.testing.expectEqual(@as(u64, 1), info.nlink);

    const dup = try createExclusiveAt(sub, "b.tmp", false, 0o600);
    try writeAll(dup, "two");
    dup.close(io);
    try std.testing.expectError(error.PathAlreadyExists, renameNoReplaceAt(sub, "b.tmp", sub, "a.txt"));
    unlinkAt(sub, "b.tmp");

    try renameAt(tmp.dir, "sub", tmp.dir, "sub2");
    try std.testing.expect(!dirStillAt(tmp.dir, sub, "sub"));
    try std.testing.expect(dirStillAt(tmp.dir, sub, "sub2"));
}

test "openInspectedDirAt enforces 0o077 and flags symlinks and non-directories, and unlinkAtStatus classifies outcomes" {
    if (comptime !supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var bad: usize = 0;
    try std.testing.expect(openInspectedDirAt(tmp.dir, "absent", &bad) == null);
    try std.testing.expectEqual(@as(usize, 0), bad);

    try tmp.dir.createDir(io, "priv", .fromMode(0o700));
    const priv = openInspectedDirAt(tmp.dir, "priv", &bad) orelse return error.TestUnexpectedResult;
    defer priv.dir.close(io);
    try std.testing.expect(priv.private);
    try std.testing.expectEqual(@as(usize, 0), bad);

    try tmp.dir.createDir(io, "ro", .fromMode(0o700));
    const ro_setup = try tmp.dir.openDir(io, "ro", .{ .iterate = true });
    defer {
        ro_setup.setPermissions(io, .fromMode(0o700)) catch {};
        ro_setup.close(io);
    }
    try ro_setup.setPermissions(io, .fromMode(0o500));
    const ro = openInspectedDirAt(tmp.dir, "ro", &bad) orelse return error.TestUnexpectedResult;
    defer ro.dir.close(io);
    try std.testing.expect(ro.private);
    try std.testing.expectEqual(@as(usize, 0), bad);

    try tmp.dir.createDir(io, "rx", .fromMode(0o755));
    const rx_setup = try tmp.dir.openDir(io, "rx", .{ .iterate = true });
    try rx_setup.setPermissions(io, .fromMode(0o755));
    rx_setup.close(io);
    const rx = openInspectedDirAt(tmp.dir, "rx", &bad) orelse return error.TestUnexpectedResult;
    defer rx.dir.close(io);
    try std.testing.expect(!rx.private);
    try std.testing.expectEqual(@as(usize, 1), bad);

    try tmp.dir.symLink(io, "priv", "sym", .{});
    try std.testing.expect(openInspectedDirAt(tmp.dir, "sym", &bad) == null);
    try std.testing.expectEqual(@as(usize, 2), bad);

    const f = try createExclusiveAt(tmp.dir, "file", false, 0o600);
    f.close(io);
    try std.testing.expect(openInspectedDirAt(tmp.dir, "file", &bad) == null);
    try std.testing.expectEqual(@as(usize, 3), bad);

    try std.testing.expectEqual(UnlinkResult.removed, unlinkAtStatus(tmp.dir, "file"));
    try std.testing.expectEqual(UnlinkResult.missing, unlinkAtStatus(tmp.dir, "file"));
    try std.testing.expectEqual(UnlinkResult.failed, unlinkAtStatus(tmp.dir, "a/b"));

    const priv_info = try statFd(priv.dir.handle);
    try std.testing.expect(isSafeFallbackBase(priv_info));
    var wide_info = priv_info;
    wide_info.mode = (wide_info.mode & ~@as(u32, 0o7777)) | 0o777;
    try std.testing.expect(!isSafeFallbackBase(wide_info));
    wide_info.mode = (wide_info.mode & ~@as(u32, 0o7777)) | posix.S.ISVTX | 0o777;
    wide_info.uid = 0;
    try std.testing.expect(isSafeFallbackBase(wide_info));
}
