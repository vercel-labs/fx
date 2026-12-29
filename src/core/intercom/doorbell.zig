//! Process-wide unconnected `AF_UNIX` `SOCK_DGRAM` doorbell for Intercom.
//!
//! Each interactive `fx` process with Intercom enabled binds one `0o600`
//! datagram socket lazily after its first frame so senders can wake its event
//! loop without polling `new/` at high frequency:
//!
//! - Primary path: `<scope_path>/d/<rand16hex>` when `<= 103` bytes (inside a
//!   private `0o700` `d/` directory).
//! - Fallback path: `<base>/fx-ic-<rand16hex>/d` when the primary path would
//!   exceed `contact.max_doorbell_bytes` (`103` B), where `<base>` is a
//!   trimmed, absolute, NUL-free `TMPDIR` of at most `78` bytes (excluding `""`
//!   and `"/"`), else `"/tmp"` (`29` B total). The fallback directory holds an
//!   exclusive `O_RDWR` `live` `flock` (`0o600`, `O_NOFOLLOW | O_CLOEXEC`), and
//!   fallback bind runs a bounded sweep of stale unlocked owned `fx-ic-*`
//!   directories in `<base>`.
//!
//! Imports only `std` and sibling intercom modules (uses `std.os.linux` on
//! Linux and `std.posix.system` on macOS, never importing libc directly).
//! On unsupported platforms every operation compiles to a no-op stub returning
//! `error.Unsupported` or `-1`.

const std = @import("std");
const builtin = @import("builtin");
const contact = @import("contact.zig");
const sys = @import("sys.zig");

const Io = std.Io;
const posix = std.posix;
const system = posix.system;
const linux = std.os.linux;

const doorbell_dir_name = "d";
/// Subdirectory under `<scope_dir>` holding primary doorbell sockets.
pub const dir_name = doorbell_dir_name;
const fallback_socket_name = "d";
const fallback_prefix = "fx-ic-";
const live_lock_name = "live";
const live_stage_name = ".live.tmp";
const default_tmp_dir = "/tmp";
const rand_hex_len = 16;
/// Length of `/d/<rand16hex>` appended to a scope path for a primary doorbell.
pub const primary_suffix_len = 1 + doorbell_dir_name.len + 1 + rand_hex_len; // 19
const fallback_dir_name_len = fallback_prefix.len + rand_hex_len; // 22
const fallback_suffix_len = 1 + fallback_dir_name_len + 1 + fallback_socket_name.len; // 25
const max_tmpdir_bytes = contact.max_doorbell_bytes - fallback_suffix_len; // 78
const path_buffer_bytes = contact.max_doorbell_bytes + 1; // 104
const max_bind_attempts = 8;
const max_sweep_entries = 1024;
const max_drain_datagrams = 4096;
const orphan_fallback_ttl_ns: i128 = 60 * std.time.ns_per_s;

comptime {
    std.debug.assert(max_tmpdir_bytes == 78);
    std.debug.assert(default_tmp_dir.len + fallback_suffix_len == 29);
}

const invalid_fd: posix.fd_t = if (@typeInfo(posix.fd_t) == .int) -1 else @ptrFromInt(std.math.maxInt(usize));

const BindError = error{
    Unsupported,
    AddressInUse,
    AccessDenied,
    FileNotFound,
    NameTooLong,
    SystemResources,
    FileLocksUnsupported,
    Busy,
    Unexpected,
} || sys.PrivateDirError || sys.OpenError || sys.LockError || Io.Dir.OpenError;

/// One bound Unix datagram doorbell socket owned by the runtime. Call `close`
/// to release its descriptor, unlink the socket, and remove any fallback dir.
pub const Doorbell = struct {
    sock_fd: posix.fd_t = invalid_fd,
    path_buf: [path_buffer_bytes]u8 = @splat(0),
    path_len: u8 = 0,
    fallback_lock: ?Io.File = null,
    fallback_base_len: u8 = 0,
    sock_dev: u64 = 0,
    sock_ino: u64 = 0,

    /// Binds a new unconnected `AF_UNIX` `SOCK_DGRAM` socket under
    /// `<scope_path>/d/<rand16hex>` when it fits in `contact.max_doorbell_bytes`,
    /// otherwise under `<base>/fx-ic-<rand16hex>/d` with an exclusive `live` lock.
    pub fn bind(io: Io, scope_dir: Io.Dir, scope_path: []const u8, tmpdir: ?[]const u8) BindError!Doorbell {
        if (comptime !sys.supported) return error.Unsupported;
        if (primaryScopePath(scope_path)) |base| {
            return bindPrimary(io, scope_dir, base);
        }
        return bindFallback(io, tmpdir);
    }

    /// Returns the socket descriptor for polling, or `-1` when closed/unsupported.
    pub fn fd(self: *const Doorbell) posix.fd_t {
        if (comptime !sys.supported) return invalid_fd;
        return self.sock_fd;
    }

    /// Returns the bound filesystem path to publish in `Contact.doorbell`.
    pub fn path(self: *const Doorbell) []const u8 {
        if (comptime !sys.supported) return "";
        return self.path_buf[0..self.path_len];
    }

    /// Drains queued datagrams with `MSG_DONTWAIT` until `EAGAIN`/`EWOULDBLOCK`
    /// (bounded per call). Returns `true` if at least one byte was received.
    pub fn drain(self: *const Doorbell) bool {
        if (comptime !sys.supported) return false;
        if (self.sock_fd < 0) return false;
        var buf: [64]u8 = undefined;
        var received = false;
        for (0..max_drain_datagrams) |_| {
            if (comptime builtin.target.os.tag == .linux) {
                const rc = linux.recvfrom(self.sock_fd, &buf, buf.len, linux.MSG.DONTWAIT, null, null);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        if (rc > 0) received = true;
                    },
                    .INTR => continue,
                    .AGAIN => break,
                    else => break,
                }
            } else if (comptime builtin.target.os.tag == .macos) {
                const rc = system.recvfrom(self.sock_fd, @ptrCast(&buf), buf.len, posix.MSG.DONTWAIT, null, null);
                switch (posix.errno(rc)) {
                    .SUCCESS => {
                        if (rc > 0) received = true;
                    },
                    .INTR => continue,
                    .AGAIN => break,
                    else => break,
                }
            }
        }
        return received;
    }

    /// Closes the socket descriptor while leaving any fallback directory and
    /// `live` lock intact so another local user cannot reclaim the fallback
    /// directory name while contact offers still advertise it. Call `close`
    /// after all offers are withdrawn.
    fn closeSocket(self: *Doorbell) void {
        if (comptime !sys.supported) return;
        if (self.sock_fd >= 0) {
            sys.closeFd(self.sock_fd);
            self.sock_fd = invalid_fd;
        }
    }

    fn matchesSocketInode(self: *const Doorbell, info: sys.FileInfo) bool {
        return self.sock_ino == 0 or (info.dev == self.sock_dev and info.ino == self.sock_ino);
    }

    /// Closes the socket descriptor, unlinks the socket path, and (for fallback
    /// doorbells) unlinks and closes the `live` lock and removes the fallback dir.
    pub fn close(self: *Doorbell, io: Io) void {
        if (comptime !sys.supported) {
            self.* = .{};
            return;
        }
        self.closeSocket();
        const bound_path = self.path_buf[0..self.path_len];
        if (self.fallback_lock) |lock| {
            defer lock.close(io);
            const base_len: usize = self.fallback_base_len;
            if (bound_path.len >= base_len + 1 + fallback_dir_name_len) {
                const base = bound_path[0..base_len];
                const fb_name = bound_path[base_len + 1 ..][0..fallback_dir_name_len];
                if (Io.Dir.openDirAbsolute(io, base, .{ .iterate = true })) |base_dir| {
                    defer base_dir.close(io);
                    if (sys.openPrivateDirAt(base_dir, fb_name)) |fb_dir| {
                        // Verify lock ownership before unlinking `d`, `live`, or the directory.
                        const owns = sys.stillAt(fb_dir, lock, live_lock_name);
                        if (owns) {
                            if (sys.statAtNoFollow(fb_dir.handle, fallback_socket_name)) |sock_info| {
                                if (sys.isSocketOwned(sock_info) and self.matchesSocketInode(sock_info)) {
                                    sys.unlinkAt(fb_dir, fallback_socket_name);
                                }
                            } else |_| {
                                // Best-effort cleanup: socket may already be gone.
                            }
                            sys.unlinkAt(fb_dir, live_lock_name);
                        }
                        const same = owns and sys.dirStillAt(base_dir, fb_dir, fb_name);
                        fb_dir.close(io);
                        if (same) _ = sys.removeDirAt(base_dir, fb_name);
                    } else |_| {
                        // Best-effort cleanup: directory may already be gone or replaced.
                    }
                } else |_| {
                    // Best-effort cleanup: base directory may already be unavailable.
                }
            }
            self.fallback_lock = null;
            self.fallback_base_len = 0;
        } else if (bound_path.len > 0) {
            if (std.mem.findScalarLast(u8, bound_path, '/')) |slash| {
                const parent_path = bound_path[0..slash];
                const name = bound_path[slash + 1 ..];
                if (std.mem.findScalarLast(u8, parent_path, '/')) |gp_slash| {
                    const gp_path = if (gp_slash == 0) "/" else parent_path[0..gp_slash];
                    const parent_name = parent_path[gp_slash + 1 ..];
                    if (sys.openExistingDirPath(gp_path)) |gp_dir| {
                        defer sys.closeFd(gp_dir.handle);
                        if (sys.openPrivateDirAt(gp_dir, parent_name)) |parent_dir| {
                            defer sys.closeFd(parent_dir.handle);
                            if (sys.statAtNoFollow(parent_dir.handle, name)) |sock_info| {
                                if (sys.isSocketOwned(sock_info) and self.matchesSocketInode(sock_info)) {
                                    sys.unlinkAt(parent_dir, name);
                                }
                            } else |_| {
                                // Best-effort cleanup: socket may already be gone.
                            }
                        } else |_| {
                            // Best-effort cleanup: `d/` may already be gone or replaced.
                        }
                    } else |_| {
                        // Best-effort cleanup: scope directory may already be gone.
                    }
                }
            }
        }
        self.sock_dev = 0;
        self.sock_ino = 0;
        self.path_len = 0;
    }
};

/// Sends a wake byte to `target_path` only when it sits inside `scope_path/d/`
/// or the validated `tmpdir`/`/tmp` fallback base in addition to `ring`'s
/// ownership, `O_NOFOLLOW`, and socket checks.
pub fn ringInScope(scope_path: []const u8, tmpdir: ?[]const u8, target_path: []const u8) void {
    if (comptime !sys.supported) return;
    if (!contact.validDoorbellPath(target_path)) return;
    if (!pathWithinAllowedBases(scope_path, tmpdir, target_path)) return;
    ring(target_path);
}

fn pathWithinAllowedBases(scope_path: []const u8, tmpdir: ?[]const u8, target_path: []const u8) bool {
    const last_slash = std.mem.findScalarLast(u8, target_path, '/') orelse return false;
    const parent_path = target_path[0..last_slash];
    const gp_slash = std.mem.findScalarLast(u8, parent_path, '/') orelse return false;
    const gp_path = parent_path[0..gp_slash];
    const parent_name = parent_path[gp_slash + 1 ..];
    if (isFallbackDirName(parent_name)) {
        const preferred = selectFallbackBase(tmpdir);
        return std.mem.eql(u8, gp_path, preferred) or std.mem.eql(u8, gp_path, default_tmp_dir);
    }
    if (std.mem.eql(u8, parent_name, doorbell_dir_name)) {
        const scope_base = primaryScopePath(scope_path) orelse return false;
        return std.mem.eql(u8, gp_path, scope_base);
    }
    return false;
}

/// Sends a single non-blocking wake byte to `target_path`, verifying that it
/// matches one of the two Intercom doorbell layouts, that its parent directory
/// is private (`O_NOFOLLOW`, owned by `euid`, `0o077 == 0`), that its base is
/// private (or a sticky root/self-owned fallback base with a private `live`
/// lock), and that the leaf is a private `S_IFSOCK` owned by `euid` (pinned via
/// `O_PATH` + `/proc/self/fd/<fd>` on Linux). Ignores transient or peer errors
/// and never sends `SIGPIPE`.
pub fn ring(target_path: []const u8) void {
    if (comptime !sys.supported) return;
    if (!contact.validDoorbellPath(target_path)) return;
    const last_slash = std.mem.findScalarLast(u8, target_path, '/') orelse return;
    const parent_path = target_path[0..last_slash];
    const leaf_name = target_path[last_slash + 1 ..];
    const gp_slash = std.mem.findScalarLast(u8, parent_path, '/') orelse return;
    const gp_path = parent_path[0..gp_slash];
    const parent_name = parent_path[gp_slash + 1 ..];
    const is_fallback = isFallbackDirName(parent_name);

    const gp_dir = sys.openExistingDirPath(gp_path) catch return;
    defer sys.closeFd(gp_dir.handle);
    const gp_info = sys.statFd(gp_dir.handle) catch return;
    if (is_fallback) {
        if (!sys.isSafeFallbackBase(gp_info)) return;
    } else {
        if (!sys.isDirPrivate(gp_info)) return;
    }

    const parent_dir = sys.openPrivateDirAt(gp_dir, parent_name) catch return;
    defer sys.closeFd(parent_dir.handle);
    if (is_fallback) {
        const live_info = sys.statAtNoFollow(parent_dir.handle, live_lock_name) catch return;
        if (!sys.isRegularOwnedSingleLink(live_info) or (live_info.mode & 0o077) != 0) return;
    }

    const payload = [_]u8{1};
    if (comptime builtin.target.os.tag == .linux) {
        const path_fd = sys.openPathNoFollowAt(parent_dir.handle, leaf_name) catch return;
        defer sys.closeFd(path_fd);
        const leaf_info = sys.statFd(path_fd) catch return;
        if (!sys.isSocketPrivate(leaf_info)) return;
        var fd_path_buf: [64]u8 = @splat(0);
        var w: Io.Writer = .fixed(&fd_path_buf);
        w.writeAll("/proc/self/fd/") catch return;
        w.printInt(path_fd, 10, .lower, .{}) catch return;
        const fd_path = w.buffered();
        const sock_fd = openDgramSocket() catch return;
        defer sys.closeFd(sock_fd);
        var addr: linux.sockaddr.un = std.mem.zeroes(linux.sockaddr.un);
        addr.family = linux.AF.UNIX;
        @memcpy(addr.path[0..fd_path.len], fd_path);
        const addr_len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + fd_path.len + 1);
        const flags: u32 = linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT;
        while (true) {
            const rc = linux.sendto(sock_fd, &payload, payload.len, flags, @ptrCast(&addr), addr_len);
            if (linux.errno(rc) != .INTR) return;
        }
    } else if (comptime builtin.target.os.tag == .macos) {
        const leaf_info = sys.statAtNoFollow(parent_dir.handle, leaf_name) catch return;
        if (!sys.isSocketPrivate(leaf_info)) return;
        const sock_fd = openDgramSocket() catch return;
        defer sys.closeFd(sock_fd);
        var addr: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
        addr.family = posix.AF.UNIX;
        const addr_len: posix.socklen_t = @intCast(@offsetOf(posix.sockaddr.un, "path") + target_path.len + 1);
        if (@hasField(posix.sockaddr.un, "len")) addr.len = @intCast(addr_len);
        @memcpy(addr.path[0..target_path.len], target_path);
        // `SO.NOSIGPIPE` is set on `sock_fd`; omit `MSG.NOSIGNAL` on Darwin.
        while (true) {
            const rc = system.sendto(sock_fd, @ptrCast(&payload), payload.len, posix.MSG.DONTWAIT, @ptrCast(&addr), addr_len);
            if (posix.errno(rc) != .INTR) return;
        }
    }
}

fn primaryScopePath(scope_path: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, scope_path, 0) != null) return null;
    const trimmed = std.mem.trimEnd(u8, scope_path, "/");
    if (trimmed.len == 0 or trimmed.len + primary_suffix_len > contact.max_doorbell_bytes) return null;
    if (!contact.validAbsDirPrefix(trimmed)) return null;
    return trimmed;
}

fn selectFallbackBase(tmpdir: ?[]const u8) []const u8 {
    const raw = tmpdir orelse return default_tmp_dir;
    if (std.mem.findScalar(u8, raw, 0) != null) return default_tmp_dir;
    const trimmed = std.mem.trimEnd(u8, raw, "/");
    if (trimmed.len == 0 or trimmed.len > max_tmpdir_bytes) return default_tmp_dir;
    if (!contact.validAbsDirPrefix(trimmed)) return default_tmp_dir;
    return trimmed;
}

fn openVerifiedFallbackBase(io: Io, base: []const u8) BindError!Io.Dir {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{ .iterate = true });
    errdefer dir.close(io);
    const info = try sys.statFd(dir.handle);
    if (!sys.isSafeFallbackBase(info)) return error.AccessDenied;
    return dir;
}

fn openSafeFallbackBase(io: Io, tmpdir: ?[]const u8) BindError!struct { base: []const u8, dir: Io.Dir } {
    const preferred = selectFallbackBase(tmpdir);
    if (openVerifiedFallbackBase(io, preferred)) |dir| {
        return .{ .base = preferred, .dir = dir };
    } else |err| {
        if (std.mem.eql(u8, preferred, default_tmp_dir)) return err;
    }
    return .{ .base = default_tmp_dir, .dir = try openVerifiedFallbackBase(io, default_tmp_dir) };
}

fn bindPrimary(io: Io, scope_dir: Io.Dir, base: []const u8) BindError!Doorbell {
    var d_dir = try sys.openOrCreatePrivateDirAt(scope_dir, doorbell_dir_name);
    defer d_dir.close(io);
    for (0..max_bind_attempts) |_| {
        var rand16: [rand_hex_len]u8 = undefined;
        sys.randomHex16(io, &rand16);
        var path_buf: [path_buffer_bytes]u8 = @splat(0);
        const sock_path = sys.concatBuf(&path_buf, &.{ base, "/", doorbell_dir_name, "/", &rand16 }) catch return error.NameTooLong;
        const sock_fd = openAndBindDgram(sock_path) catch |err| {
            if (err == error.AddressInUse) continue;
            return err;
        };
        errdefer {
            sys.closeFd(sock_fd);
            sys.unlinkAt(d_dir, &rand16);
        }
        try sys.chmodAt(d_dir, &rand16, 0o600);
        const sock_info = try sys.statAtNoFollow(d_dir.handle, &rand16);
        return .{
            .sock_fd = sock_fd,
            .path_buf = path_buf,
            .path_len = @intCast(sock_path.len),
            .sock_dev = sock_info.dev,
            .sock_ino = sock_info.ino,
        };
    }
    return error.AddressInUse;
}

fn bindFallback(io: Io, tmpdir: ?[]const u8) BindError!Doorbell {
    const selected = try openSafeFallbackBase(io, tmpdir);
    const base = selected.base;
    const base_dir = selected.dir;
    defer base_dir.close(io);
    sweepStaleFallbackDirs(io, base_dir);
    for (0..max_bind_attempts) |_| {
        var rand16: [rand_hex_len]u8 = undefined;
        sys.randomHex16(io, &rand16);
        var dir_buf: [fallback_dir_name_len]u8 = undefined;
        @memcpy(dir_buf[0..fallback_prefix.len], fallback_prefix);
        @memcpy(dir_buf[fallback_prefix.len..], &rand16);
        const fb_name: []const u8 = &dir_buf;

        const fb_dir = sys.createExclusivePrivateDirAt(base_dir, fb_name) catch |err| {
            if (err == error.PathAlreadyExists) continue;
            return err;
        };
        var keep_dir = false;
        defer {
            const remove_dir = !keep_dir and sys.dirStillAt(base_dir, fb_dir, fb_name);
            fb_dir.close(io);
            if (remove_dir) _ = sys.removeDirAt(base_dir, fb_name);
        }

        // Stage and lock `.live.tmp` before publishing `live` so a concurrent
        // sweeper never observes an unlocked `live` file.
        const live = sys.createExclusiveAt(fb_dir, live_stage_name, true, 0o600) catch |err| {
            if (err == error.PathAlreadyExists) continue;
            return err;
        };
        var live_name: []const u8 = live_stage_name;
        var keep_live = false;
        defer if (!keep_live) {
            if (sys.stillAt(fb_dir, live, live_name)) sys.unlinkAt(fb_dir, live_name);
            live.close(io);
        };
        switch (try sys.tryLock(live, true)) {
            .acquired => {},
            .busy => continue,
            .unsupported => return error.FileLocksUnsupported,
        }
        sys.renameNoReplaceAt(fb_dir, live_stage_name, fb_dir, live_lock_name) catch |err| switch (err) {
            error.PathAlreadyExists, error.FileNotFound => continue,
            else => return error.Unexpected,
        };
        live_name = live_lock_name;
        if (!sys.stillAt(fb_dir, live, live_lock_name) or !sys.dirStillAt(base_dir, fb_dir, fb_name)) continue;

        var path_buf: [path_buffer_bytes]u8 = @splat(0);
        const sock_path = sys.concatBuf(&path_buf, &.{ base, "/", fb_name, "/", fallback_socket_name }) catch return error.NameTooLong;
        const sock_fd = openAndBindDgram(sock_path) catch |err| {
            if (err == error.AddressInUse or err == error.FileNotFound) continue;
            return err;
        };
        errdefer {
            sys.closeFd(sock_fd);
            sys.unlinkAt(fb_dir, fallback_socket_name);
        }
        try sys.chmodAt(fb_dir, fallback_socket_name, 0o600);
        const sock_info = try sys.statAtNoFollow(fb_dir.handle, fallback_socket_name);

        keep_live = true;
        keep_dir = true;
        return .{
            .sock_fd = sock_fd,
            .path_buf = path_buf,
            .path_len = @intCast(sock_path.len),
            .fallback_lock = live,
            .fallback_base_len = @intCast(base.len),
            .sock_dev = sock_info.dev,
            .sock_ino = sock_info.ino,
        };
    }
    return error.AddressInUse;
}

fn isFallbackDirName(name: []const u8) bool {
    return name.len == fallback_dir_name_len and
        std.mem.startsWith(u8, name, fallback_prefix) and
        sys.validHexLower(name[fallback_prefix.len..]);
}

fn sweepStaleFallbackDirs(io: Io, base_dir: Io.Dir) void {
    const now_ns: i128 = Io.Clock.real.now(io).toNanoseconds();
    var it = base_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_sweep_entries) break;
        scanned += 1;
        if (!isFallbackDirName(entry.name)) continue;
        const info = sys.statAtNoFollow(base_dir.handle, entry.name) catch continue;
        if (!sys.isDirPrivate(info)) continue;
        const sub = sys.openPrivateDirAt(base_dir, entry.name) catch continue;
        var has_socket = false;
        if (sys.statAtNoFollow(sub.handle, fallback_socket_name)) |sock_info| {
            if (!sys.isSocketOwned(sock_info)) {
                sub.close(io);
                continue;
            }
            has_socket = true;
        } else |err| {
            if (err != error.FileNotFound) {
                sub.close(io);
                continue;
            }
        }
        const live = sys.openRegularAt(sub, live_lock_name, true) catch {
            sub.close(io);
            continue;
        };
        if (!has_socket) {
            const live_info = sys.statFd(live.handle) catch {
                live.close(io);
                sub.close(io);
                continue;
            };
            if (now_ns -| @max(live_info.mtime_ns, live_info.ctime_ns) < orphan_fallback_ttl_ns) {
                live.close(io);
                sub.close(io);
                continue;
            }
        }
        const acquired = (sys.tryLock(live, true) catch .busy) == .acquired;
        if (acquired) {
            const owns = sys.stillAt(sub, live, live_lock_name);
            if (owns) {
                if (has_socket) {
                    if (sys.statAtNoFollow(sub.handle, fallback_socket_name)) |sock_info| {
                        if (sys.isSocketOwned(sock_info)) sys.unlinkAt(sub, fallback_socket_name);
                    } else |_| {
                        // Best-effort cleanup: socket may already be gone.
                    }
                }
                sys.unlinkAt(sub, live_lock_name);
            }
            const same = owns and sys.dirStillAt(base_dir, sub, entry.name);
            sub.close(io);
            if (same) _ = sys.removeDirAt(base_dir, entry.name);
            live.close(io);
        } else {
            live.close(io);
            sub.close(io);
        }
    }
}

fn openAndBindDgram(sock_path: []const u8) BindError!posix.fd_t {
    if (sock_path.len == 0 or sock_path.len > contact.max_doorbell_bytes) return error.NameTooLong;
    const sock_fd = try openDgramSocket();
    errdefer sys.closeFd(sock_fd);
    if (comptime builtin.target.os.tag == .linux) {
        var addr: linux.sockaddr.un = std.mem.zeroes(linux.sockaddr.un);
        addr.family = linux.AF.UNIX;
        @memcpy(addr.path[0..sock_path.len], sock_path);
        const addr_len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + sock_path.len + 1);
        while (true) {
            switch (linux.errno(linux.bind(sock_fd, @ptrCast(&addr), addr_len))) {
                .SUCCESS => return sock_fd,
                .INTR => continue,
                .ADDRINUSE => return error.AddressInUse,
                .ACCES, .PERM, .ROFS => return error.AccessDenied,
                .NOENT => return error.FileNotFound,
                .NAMETOOLONG => return error.NameTooLong,
                .NOMEM, .NOBUFS => return error.SystemResources,
                else => return error.Unexpected,
            }
        }
    } else if (comptime builtin.target.os.tag == .macos) {
        var addr: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
        addr.family = posix.AF.UNIX;
        const addr_len: posix.socklen_t = @intCast(@offsetOf(posix.sockaddr.un, "path") + sock_path.len + 1);
        if (@hasField(posix.sockaddr.un, "len")) addr.len = @intCast(addr_len);
        @memcpy(addr.path[0..sock_path.len], sock_path);
        while (true) {
            switch (posix.errno(system.bind(sock_fd, @ptrCast(&addr), addr_len))) {
                .SUCCESS => return sock_fd,
                .INTR => continue,
                .ADDRINUSE => return error.AddressInUse,
                .ACCES, .PERM, .ROFS => return error.AccessDenied,
                .NOENT => return error.FileNotFound,
                .NAMETOOLONG => return error.NameTooLong,
                .NOMEM, .NOBUFS => return error.SystemResources,
                else => return error.Unexpected,
            }
        }
    } else return error.Unsupported;
}

fn openDgramSocket() error{ AccessDenied, SystemResources, Unsupported, Unexpected }!posix.fd_t {
    if (comptime builtin.target.os.tag == .linux) {
        const sock_type: u32 = linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK;
        while (true) {
            const rc = linux.socket(linux.AF.UNIX, sock_type, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                .ACCES, .PERM => return error.AccessDenied,
                .MFILE, .NFILE, .NOBUFS, .NOMEM => return error.SystemResources,
                else => return error.Unexpected,
            }
        }
    } else if (comptime builtin.target.os.tag == .macos) {
        // Darwin does not accept SOCK_CLOEXEC/SOCK_NONBLOCK in socket(2); set them via fcntl.
        const sock_fd: posix.fd_t = while (true) {
            const rc = system.socket(posix.AF.UNIX, posix.SOCK.DGRAM, 0);
            switch (posix.errno(rc)) {
                .SUCCESS => break @intCast(rc),
                .INTR => continue,
                .ACCES, .PERM => return error.AccessDenied,
                .MFILE, .NFILE, .NOBUFS, .NOMEM => return error.SystemResources,
                else => return error.Unexpected,
            }
        };
        errdefer sys.closeFd(sock_fd);
        _ = try darwinFcntl(sock_fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
        const flags = try darwinFcntl(sock_fd, posix.F.GETFL, 0);
        const nonblock_bit: usize = @as(usize, 1) << @bitOffsetOf(posix.O, "NONBLOCK");
        _ = try darwinFcntl(sock_fd, posix.F.SETFL, flags | nonblock_bit);
        // Keep SIGPIPE at SIG_DFL and suppress it per-socket via raw setsockopt.
        const one: c_int = 1;
        while (true) {
            const rc = system.setsockopt(sock_fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, @ptrCast(&one), @sizeOf(c_int));
            switch (posix.errno(rc)) {
                .SUCCESS => return sock_fd,
                .INTR => continue,
                .NOMEM, .NOBUFS => return error.SystemResources,
                else => return error.Unexpected,
            }
        }
    } else return error.Unsupported;
}

fn darwinFcntl(sock_fd: posix.fd_t, cmd: c_int, arg: usize) error{Unexpected}!usize {
    while (true) {
        const rc = system.fcntl(sock_fd, cmd, arg);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return error.Unexpected,
        }
    }
}

fn makeShortTempDir(io: Io, prefix: []const u8, path_buf: *[64]u8) !struct { dir: Io.Dir, path: []const u8, name: [24]u8, name_len: usize } {
    var tmp_root = try Io.Dir.openDirAbsolute(io, default_tmp_dir, .{ .iterate = true });
    defer tmp_root.close(io);
    var rand16: [16]u8 = undefined;
    sys.randomHex16(io, &rand16);
    var name_buf: [24]u8 = @splat(0);
    const name = std.mem.print(&name_buf, "{s}-{s}", .{ prefix, rand16[0..8] }) catch unreachable;
    const dir = try sys.createExclusivePrivateDirAt(tmp_root, name);
    errdefer {
        dir.close(io);
        _ = sys.removeDirAt(tmp_root, name);
    }
    const full = std.mem.print(path_buf, "{s}/{s}", .{ default_tmp_dir, name }) catch unreachable;
    return .{ .dir = dir, .path = full, .name = name_buf, .name_len = name.len };
}

fn removeShortTempDir(io: Io, name: []const u8) void {
    var tmp_root = Io.Dir.openDirAbsolute(io, default_tmp_dir, .{ .iterate = true }) catch return;
    defer tmp_root.close(io);
    tmp_root.deleteTree(io, name) catch {
        // Best-effort test cleanup of a uniquely named directory under /tmp.
    };
}

fn getFdFlags(sock_fd: posix.fd_t) !struct { cloexec: bool, nonblock: bool } {
    if (comptime builtin.target.os.tag == .linux) {
        const fd_rc = linux.fcntl(sock_fd, linux.F.GETFD, 0);
        if (linux.errno(fd_rc) != .SUCCESS) return error.Unexpected;
        const fl_rc = linux.fcntl(sock_fd, linux.F.GETFL, 0);
        if (linux.errno(fl_rc) != .SUCCESS) return error.Unexpected;
        const nb: usize = @as(usize, 1) << @bitOffsetOf(linux.O, "NONBLOCK");
        return .{ .cloexec = (fd_rc & linux.FD_CLOEXEC) != 0, .nonblock = (fl_rc & nb) != 0 };
    } else if (comptime builtin.target.os.tag == .macos) {
        const fd_rc = try darwinFcntl(sock_fd, posix.F.GETFD, 0);
        const fl_rc = try darwinFcntl(sock_fd, posix.F.GETFL, 0);
        const nb: usize = @as(usize, 1) << @bitOffsetOf(posix.O, "NONBLOCK");
        return .{ .cloexec = (fd_rc & posix.FD_CLOEXEC) != 0, .nonblock = (fl_rc & nb) != 0 };
    } else return error.Unsupported;
}

test "selectFallbackBase and primaryScopePath enforce length and path validation" {
    const testing = std.testing;
    var scope_84: [84]u8 = @splat('a');
    scope_84[0] = '/';
    try testing.expectEqualStrings(&scope_84, primaryScopePath(&scope_84).?);

    var scope_85: [85]u8 = @splat('a');
    scope_85[0] = '/';
    try testing.expect(primaryScopePath(&scope_85) == null);
    try testing.expect(primaryScopePath("/") == null);
    try testing.expect(primaryScopePath("") == null);
    try testing.expect(primaryScopePath("relative/scope") == null);
    try testing.expect(primaryScopePath("/tmp/bad\x00scope") == null);

    var tmp_78: [78]u8 = @splat('t');
    tmp_78[0] = '/';
    try testing.expectEqualStrings(&tmp_78, selectFallbackBase(&tmp_78));

    var tmp_78_slash: [79]u8 = @splat('t');
    tmp_78_slash[0] = '/';
    tmp_78_slash[78] = '/';
    try testing.expectEqualStrings(&tmp_78, selectFallbackBase(&tmp_78_slash));

    var tmp_79: [79]u8 = @splat('t');
    tmp_79[0] = '/';
    try testing.expectEqualStrings("/tmp", selectFallbackBase(&tmp_79));
    try testing.expectEqualStrings("/tmp", selectFallbackBase(null));
    try testing.expectEqualStrings("/tmp", selectFallbackBase(""));
    try testing.expectEqualStrings("/tmp", selectFallbackBase("/"));
    try testing.expectEqualStrings("/tmp", selectFallbackBase("///"));
    try testing.expectEqualStrings("/tmp", selectFallbackBase("relative/tmp"));
    try testing.expectEqualStrings("/tmp", selectFallbackBase("/tmp/a\x00b"));
    try testing.expectEqualStrings("/tmp", selectFallbackBase("/tmp/a//b"));
    try testing.expectEqualStrings("/tmp", selectFallbackBase("/tmp/../etc"));
}

test "Doorbell primary bind sets cloexec, nonblock, 0o600, rings, drains, and unlinks" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var path_buf: [64]u8 = undefined;
    var short = try makeShortTempDir(io, "fxdbp", &path_buf);
    defer removeShortTempDir(io, short.name[0..short.name_len]);
    defer short.dir.close(io);

    var db = try Doorbell.bind(io, short.dir, short.path, null);
    var closed = false;
    defer if (!closed) db.close(io);

    try testing.expect(db.fd() >= 0);
    try testing.expect(std.mem.startsWith(u8, db.path(), short.path));
    try testing.expect(db.path().len == short.path.len + primary_suffix_len);
    try testing.expect(db.path().len <= contact.max_doorbell_bytes);
    try testing.expect(contact.validDoorbellPath(db.path()));

    const flags = try getFdFlags(db.fd());
    try testing.expect(flags.cloexec);
    try testing.expect(flags.nonblock);

    var d_dir = try sys.openPrivateDirAt(short.dir, doorbell_dir_name);
    defer d_dir.close(io);
    const sock_name = db.path()[short.path.len + 3 ..];
    const info = try sys.statAtNoFollow(d_dir.handle, sock_name);
    try testing.expectEqual(@as(u32, 0o600), info.mode & 0o777);

    // Empty drain returns false; ring wakes once and subsequent drain hits EAGAIN.
    try testing.expect(!db.drain());
    ring(db.path());
    ring(db.path());
    try testing.expect(db.drain());
    try testing.expect(!db.drain());

    // Invalid and missing targets are silently ignored.
    ring("");
    ring("relative/sock");
    ring("/tmp/fx-no-such-doorbell-0123456789abcdef");
    ring("/tmp/bad\x00sock");
    var too_long: [contact.max_doorbell_bytes + 1]u8 = @splat('x');
    too_long[0] = '/';
    ring(&too_long);

    var saved_name: [rand_hex_len]u8 = undefined;
    @memcpy(&saved_name, sock_name);
    var saved_path_buf: [path_buffer_bytes]u8 = undefined;
    const saved_path_len = db.path().len;
    @memcpy(saved_path_buf[0..saved_path_len], db.path());
    db.close(io);
    closed = true;
    try testing.expectEqual(invalid_fd, db.fd());
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(d_dir.handle, &saved_name));
    // Ringing after close (ENOENT) and ringing a directory (non-socket) are ignored.
    ring(saved_path_buf[0..saved_path_len]);
    ring(short.path);
}

test "Doorbell fallback holds live lock, sweeps stale unlocked dirs, keeps live dirs, and cleans up" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp_path_buf: [64]u8 = undefined;
    var custom_tmp = try makeShortTempDir(io, "fxdbt", &tmp_path_buf);
    defer removeShortTempDir(io, custom_tmp.name[0..custom_tmp.name_len]);
    defer custom_tmp.dir.close(io);

    // Seed a stale unlocked fx-ic-* dir with a real socket, a non-socket fx-ic-* dir, and a live locked dir.
    const stale_name = "fx-ic-0000000000000001";
    {
        const stale_dir = try sys.createExclusivePrivateDirAt(custom_tmp.dir, stale_name);
        defer stale_dir.close(io);
        const stale_live = try sys.createExclusiveAt(stale_dir, live_lock_name, true, 0o600);
        stale_live.close(io);
        var stale_sock_buf: [path_buffer_bytes]u8 = @splat(0);
        const stale_sock_path = try std.mem.print(&stale_sock_buf, "{s}/{s}/{s}", .{ custom_tmp.path, stale_name, fallback_socket_name });
        const stale_fd = try openAndBindDgram(stale_sock_path);
        sys.closeFd(stale_fd);
    }
    const nonsock_name = "fx-ic-0000000000000003";
    {
        const nonsock_dir = try sys.createExclusivePrivateDirAt(custom_tmp.dir, nonsock_name);
        defer nonsock_dir.close(io);
        const nonsock_live = try sys.createExclusiveAt(nonsock_dir, live_lock_name, true, 0o600);
        nonsock_live.close(io);
        const nonsock_file = try sys.createExclusiveAt(nonsock_dir, fallback_socket_name, true, 0o600);
        nonsock_file.close(io);
    }
    const live_name = "fx-ic-0000000000000002";
    var live_dir = try sys.createExclusivePrivateDirAt(custom_tmp.dir, live_name);
    defer live_dir.close(io);
    const held_live = try sys.createExclusiveAt(live_dir, live_lock_name, true, 0o600);
    defer held_live.close(io);
    try testing.expectEqual(.acquired, try sys.tryLock(held_live, true));

    // Also seed an unrelated directory that must not be touched.
    var other_dir = try sys.createExclusivePrivateDirAt(custom_tmp.dir, "unrelated-dir");
    other_dir.close(io);

    var long_scope: [90]u8 = @splat('s');
    long_scope[0] = '/';
    var db = try Doorbell.bind(io, custom_tmp.dir, &long_scope, custom_tmp.path);
    var closed = false;
    defer if (!closed) db.close(io);

    try testing.expect(std.mem.startsWith(u8, db.path(), custom_tmp.path));
    try testing.expect(std.mem.endsWith(u8, db.path(), "/d"));
    try testing.expect(db.path().len == custom_tmp.path.len + fallback_suffix_len);

    // Stale dir with socket was swept; non-socket, live, and unrelated dirs remain.
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(custom_tmp.dir.handle, stale_name));
    _ = try sys.statAtNoFollow(custom_tmp.dir.handle, nonsock_name);
    _ = try sys.statAtNoFollow(custom_tmp.dir.handle, live_name);
    _ = try sys.statAtNoFollow(custom_tmp.dir.handle, "unrelated-dir");

    // Own `live` lock is held exclusively (O_RDWR, non-blocking flock returns busy).
    var own_dir_name: [fallback_dir_name_len]u8 = undefined;
    @memcpy(&own_dir_name, db.path()[custom_tmp.path.len + 1 ..][0..fallback_dir_name_len]);
    var own_dir = try sys.openPrivateDirAt(custom_tmp.dir, &own_dir_name);
    defer own_dir.close(io);
    const probe_live = try sys.openRegularAt(own_dir, live_lock_name, true);
    defer probe_live.close(io);
    try testing.expectEqual(.busy, try sys.tryLock(probe_live, true));

    ring(db.path());
    try testing.expect(db.drain());
    ringInScope(&long_scope, custom_tmp.path, db.path());
    try testing.expect(db.drain());
    // Out-of-scope tmpdir is refused by ringInScope.
    ringInScope(&long_scope, "/tmp/other-base", db.path());
    try testing.expect(!db.drain());

    // detach closes only the socket fd while keeping the fallback dir intact until close.
    db.closeSocket();
    try testing.expectEqual(invalid_fd, db.fd());
    _ = try sys.statAtNoFollow(custom_tmp.dir.handle, &own_dir_name);

    db.close(io);
    closed = true;
    try testing.expectError(error.FileNotFound, sys.statAtNoFollow(custom_tmp.dir.handle, &own_dir_name));

    // Invalid or non-sticky world-writable TMPDIR falls back to `/tmp` (29 bytes total).
    try custom_tmp.dir.createDir(io, "wide", .fromMode(0o700));
    const wide_dir = try custom_tmp.dir.openDir(io, "wide", .{ .iterate = true });
    try wide_dir.setPermissions(io, .fromMode(0o777));
    wide_dir.close(io);
    var wide_path_buf: [80]u8 = @splat(0);
    const wide_path = try std.mem.print(&wide_path_buf, "{s}/wide", .{custom_tmp.path});
    var wide_db = try Doorbell.bind(io, custom_tmp.dir, &long_scope, wide_path);
    defer wide_db.close(io);
    try testing.expect(std.mem.startsWith(u8, wide_db.path(), "/tmp/fx-ic-"));

    var default_db = try Doorbell.bind(io, custom_tmp.dir, &long_scope, "/");
    defer default_db.close(io);
    try testing.expect(std.mem.startsWith(u8, default_db.path(), "/tmp/fx-ic-"));
    try testing.expectEqual(@as(usize, 29), default_db.path().len);
}

test "ring ignores symlinked sockets and non-private doorbell directories" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var path_buf: [64]u8 = undefined;
    var short = try makeShortTempDir(io, "fxdbs", &path_buf);
    defer removeShortTempDir(io, short.name[0..short.name_len]);
    defer short.dir.close(io);

    var db = try Doorbell.bind(io, short.dir, short.path, null);
    defer db.close(io);

    // Symlink in `d/` pointing at a live socket must not receive a datagram.
    const d_dir = try sys.openPrivateDirAt(short.dir, doorbell_dir_name);
    defer d_dir.close(io);
    const sym_leaf = "fedcba9876543210";
    try d_dir.symLink(io, db.path(), sym_leaf, .{});
    var sym_buf: [path_buffer_bytes]u8 = @splat(0);
    const sym_path = try std.mem.print(&sym_buf, "{s}/d/{s}", .{ short.path, sym_leaf });
    ring(sym_path);
    try testing.expect(!db.drain());

    // Non-private `d/` (0o755) must not receive a datagram.
    try d_dir.setPermissions(io, .fromMode(0o755));
    defer d_dir.setPermissions(io, .fromMode(0o700)) catch {
        // Restore permissions so close and cleanup succeed.
    };
    ring(db.path());
    try testing.expect(!db.drain());
}
