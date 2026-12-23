//! Low-level POSIX helpers for Intercom discovery and spool files.
//!
//! Uses only `std` and `std.posix.system` (never `std.c`) so standalone TLA+
//! lab drivers compile without `-lc` on Linux. On unsupported platforms every
//! operation fails closed at runtime with `error.Unsupported` or `null`.

const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const posix = std.posix;
const system = posix.system;

pub const supported = builtin.target.os.tag == .linux or builtin.target.os.tag == .macos;
pub const max_scope_bytes = 64;
const max_name_bytes = 255;

pub const DirStamp = struct {
    ino: u64,
    size: u64,
    mtime_ns: i128,
    ctime_ns: i128,

    pub fn eql(a: DirStamp, b: DirStamp) bool {
        return a.ino == b.ino and a.size == b.size and a.mtime_ns == b.mtime_ns and a.ctime_ns == b.ctime_ns;
    }
};

/// Returns `(ino, size, mtime_ns, ctime_ns)` for `dir` without inspecting `nlink`.
pub fn dirStamp(dir: Io.Dir) ?DirStamp {
    const info = statFd(dir.handle) catch return null;
    if (!isDirOwned(info)) return null;
    return .{
        .ino = info.ino,
        .size = info.size,
        .mtime_ns = info.mtime_ns,
        .ctime_ns = info.ctime_ns,
    };
}

const FileInfo = struct {
    dev: u64,
    ino: u64,
    mode: u32,
    nlink: u64,
    uid: u32,
    size: u64,
    mtime_ns: i128,
    ctime_ns: i128,
};

pub const StatError = error{ FileNotFound, AccessDenied, NotDir, NameTooLong, Unsupported, Unexpected };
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
const LockResult = enum { acquired, busy, unsupported };
pub const LockError = error{ Unsupported, Unexpected };
pub const SyncError = error{ InputOutput, Unsupported, Unexpected };
pub const RenameError = error{ FileNotFound, AccessDenied, IsDir, NotDir, NotSameFileSystem, NameTooLong, Unsupported, Unexpected };

/// Returns the current process ID as a positive `i32`.
pub fn processId() i32 {
    if (comptime !supported) return 0;
    return @intCast(system.getpid());
}

/// Whether `info` describes a regular file owned by the current UID with a
/// single hard link (rejects FIFOs, devices, sockets, and hard-link aliasing).
pub fn isRegularOwnedSingleLink(info: FileInfo) bool {
    if (comptime !supported) return false;
    return (info.mode & posix.S.IFMT) == posix.S.IFREG and
        info.nlink == 1 and
        info.uid == @as(u32, @intCast(system.getuid()));
}

/// Whether `info` describes a directory owned by the current UID.
pub fn isDirOwned(info: FileInfo) bool {
    if (comptime !supported) return false;
    return (info.mode & posix.S.IFMT) == posix.S.IFDIR and
        info.uid == @as(u32, @intCast(system.getuid()));
}

/// Stats an open file descriptor without referencing its path.
pub fn statFd(fd: posix.fd_t) StatError!FileInfo {
    if (comptime builtin.target.os.tag == .linux) {
        var stx: system.Statx = undefined;
        const mask: system.STATX = .{
            .TYPE = true,
            .MODE = true,
            .NLINK = true,
            .UID = true,
            .MTIME = true,
            .CTIME = true,
            .INO = true,
            .SIZE = true,
        };
        while (true) {
            const rc = system.statx(fd, "", system.AT.EMPTY_PATH, mask, &stx);
            switch (posix.errno(rc)) {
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
    const z = toPosixName(&z_buf, name) orelse return error.NameTooLong;
    if (comptime builtin.target.os.tag == .linux) {
        var stx: system.Statx = undefined;
        const mask: system.STATX = .{
            .TYPE = true,
            .MODE = true,
            .NLINK = true,
            .UID = true,
            .MTIME = true,
            .CTIME = true,
            .INO = true,
            .SIZE = true,
        };
        while (true) {
            const rc = system.statx(dir_fd, z, system.AT.SYMLINK_NOFOLLOW, mask, &stx);
            switch (posix.errno(rc)) {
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
    const held = statFd(file.handle) catch return false;
    const at_path = statAtNoFollow(dir.handle, name) catch return false;
    return held.dev == at_path.dev and held.ino == at_path.ino;
}

/// Opens an existing file at `name` in `dir` with `O_NOFOLLOW | O_NONBLOCK |
/// O_CLOEXEC` and verifies it is a regular, UID-owned, single-link file.
pub fn openRegularAt(dir: Io.Dir, name: []const u8, read_write: bool) OpenError!Io.File {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toPosixName(&z_buf, name) orelse return error.NameTooLong;
    const flags: posix.O = .{
        .ACCMODE = if (read_write) .RDWR else .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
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

/// Creates a brand-new regular file at `name` in `dir` with `O_CREAT | O_EXCL |
/// O_NOFOLLOW | O_CLOEXEC`.
pub fn createExclusiveAt(dir: Io.Dir, name: []const u8, read_write: bool, mode: posix.mode_t) OpenError!Io.File {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toPosixName(&z_buf, name) orelse return error.NameTooLong;
    const flags: posix.O = .{
        .ACCMODE = if (read_write) .RDWR else .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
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

/// Reads `file` up to `buf.len` bytes, returning `error.StreamTooLong` if a
/// byte past `buf.len` exists or `max_bytes` is exceeded.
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

/// Flushes `file` data and metadata to storage.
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

/// Best-effort directory `fsync`. Callers must open `dir` with `.iterate = true`.
pub fn syncDir(dir: Io.Dir) void {
    if (comptime !supported) return;
    while (true) {
        switch (posix.errno(system.fsync(dir.handle))) {
            .INTR => continue,
            else => return,
        }
    }
}

/// Atomically renames `old_name` in `old_dir` to `new_name` in `new_dir`.
pub fn renameAt(old_dir: Io.Dir, old_name: []const u8, new_dir: Io.Dir, new_name: []const u8) RenameError!void {
    if (comptime !supported) return error.Unsupported;
    var old_buf: [max_name_bytes + 1]u8 = undefined;
    var new_buf: [max_name_bytes + 1]u8 = undefined;
    const old_z = toPosixName(&old_buf, old_name) orelse return error.NameTooLong;
    const new_z = toPosixName(&new_buf, new_name) orelse return error.NameTooLong;
    while (true) {
        switch (posix.errno(system.renameat(old_dir.handle, old_z, new_dir.handle, new_z))) {
            .SUCCESS => return,
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .ACCES, .PERM => return error.AccessDenied,
            .ISDIR => return error.IsDir,
            .NOTDIR => return error.NotDir,
            .XDEV => return error.NotSameFileSystem,
            .NAMETOOLONG => return error.NameTooLong,
            else => return error.Unexpected,
        }
    }
}

/// Best-effort unlink of `name` inside `dir`.
pub fn unlinkAt(dir: Io.Dir, name: []const u8) void {
    if (comptime !supported) return;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toPosixName(&z_buf, name) orelse return;
    _ = system.unlinkat(dir.handle, z, 0);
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
        return std.mem.print(buf, "{s}-{d}", .{ boot32, ns_info.ino }) catch null;
    } else {
        return null;
    }
}

/// Opens or creates a regular read-write file at `name` in `dir` with
/// `O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, verifying it is a
/// regular, UID-owned, single-link file.
pub fn openOrCreateRegularAt(dir: Io.Dir, name: []const u8, mode: posix.mode_t) OpenError!Io.File {
    if (comptime !supported) return error.Unsupported;
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toPosixName(&z_buf, name) orelse return error.NameTooLong;
    const flags: posix.O = .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    };
    const fd = try rawOpenAt(dir.handle, z, flags, mode);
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

fn normalizeUuid32(raw: []const u8, out: []u8) ?[]const u8 {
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
    var z_buf: [max_name_bytes + 1]u8 = undefined;
    const z = toPosixName(&z_buf, path) orelse return null;
    const fd = rawOpenAt(system.AT.FDCWD, z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer _ = system.close(fd);
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    return readFileLimited(file, buf, buf.len - 1) catch null;
}

fn toPosixName(buf: *[max_name_bytes + 1]u8, name: []const u8) ?[*:0]const u8 {
    if (name.len == 0 or name.len > max_name_bytes) return null;
    if (std.mem.findScalar(u8, name, 0) != null) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return buf[0..name.len :0];
}

fn rawOpenAt(dir_fd: posix.fd_t, z: [*:0]const u8, flags: posix.O, mode: posix.mode_t) OpenError!posix.fd_t {
    while (true) {
        const rc = system.openat(dir_fd, z, flags, mode);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .EXIST => return error.PathAlreadyExists,
            .ACCES, .PERM => return error.AccessDenied,
            .LOOP => return error.SymLinkLoop,
            .ISDIR => return error.IsDir,
            .NOTDIR => return error.NotDir,
            .NAMETOOLONG => return error.NameTooLong,
            else => return error.Unexpected,
        }
    }
}

fn fromLinuxStatx(stx: anytype) FileInfo {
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
        .dev = @as(u64, @bitCast(@as(i64, st.dev))),
        .ino = st.ino,
        .mode = st.mode,
        .nlink = st.nlink,
        .uid = st.uid,
        .size = @intCast(st.size),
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

test "openRegularAt rejects symlinks and hard-linked files" {
    if (comptime !supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const f = try createExclusiveAt(tmp.dir, "real.txt", true, 0o600);
    try writeAll(f, "ok");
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
}

test "scopeId returns a valid non-empty scope on supported platforms" {
    if (comptime !supported) return error.SkipZigTest;
    var buf: [max_scope_bytes]u8 = undefined;
    const scope = scopeId(&buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(validScope(scope));
}
