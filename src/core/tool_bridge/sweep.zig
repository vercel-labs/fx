//! Removes the socket folders that a killed fx left behind. Each bridge start
//! sweeps once, before it makes its own folder
//! (`tests/tla/tool_bridge/SocketSweep.tla`).
//!
//! A folder is stale only when it is this user's own private `fx-mcp-<hex>`
//! folder, not a link, its socket exists, and the exclusive lock on its live
//! file is free. The socket check is what makes the lock mean something: a
//! start creates its live file, then locks it, then binds its socket, so a
//! live file with a free lock can belong to a start on its way, while a socket
//! with a free lock means its fx is gone (`NoLiveFolderRemoved`, planted bug
//! `no-socket-check`). Holding the lock, the sweep removes the socket, then
//! the live file, then the folder, as a stop does. It opens the live file
//! without following a link and without waiting, and leaves a folder whose
//! live file is not a regular file with one name (`wire.openLiveFile`,
//! `HostileUntouched`, `NeverStuck`).

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const wire = @import("wire.zig");

/// The start of each bridge folder's name; the rest is 16 hex digits.
pub const folder_prefix = "fx-mcp-";
/// The socket's name in its folder.
pub const socket_name = "s";
const hex_len = 16;

/// Sweeps the folders in `base` and returns how many it removed. A folder it
/// leaves is logged with the reason, but a running fx's folder, whose lock is
/// held, is left quietly, since every start would log it; nothing here fails
/// the start.
pub fn sweep(io: std.Io, base: []const u8) usize {
    var base_dir = std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch |err| {
        debug_trace.logf("mcp-call", "socket sweep skipped: base not opened err={s}", .{@errorName(err)});
        return 0;
    };
    defer base_dir.close(io);
    var removed: usize = 0;
    var entries = base_dir.iterate();
    while (true) {
        const entry = (entries.next(io) catch |err| {
            debug_trace.logf("mcp-call", "socket sweep stopped: base not read err={s}", .{@errorName(err)});
            break;
        }) orelse break;
        if (!isFolderName(entry.name)) continue;
        if (!mayBeFolder(entry.kind)) {
            debug_trace.logf("mcp-call", "socket sweep left name={s}: not a folder", .{entry.name});
            continue;
        }
        if (sweepFolder(io, base_dir, entry.name)) removed += 1;
    }
    return removed;
}

/// Whether a listing's entry of this kind can be a folder to look at. A file
/// system that does not record kinds in its listing, such as XFS without
/// `ftype` or some network mounts, says `unknown`; the open in `sweepFolder`
/// then refuses what is not a real folder, and a link too.
fn mayBeFolder(kind: std.Io.File.Kind) bool {
    return kind == .directory or kind == .unknown;
}

/// Whether `name` is `fx-mcp-` and 16 lowercase hex digits, as a start names its folder.
fn isFolderName(name: []const u8) bool {
    if (name.len != folder_prefix.len + hex_len or !std.mem.startsWith(u8, name, folder_prefix)) return false;
    for (name[folder_prefix.len..]) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// Removes the folder `name` in `base_dir` when it is stale, and says whether it did.
fn sweepFolder(io: std.Io, base_dir: std.Io.Dir, name: []const u8) bool {
    var folder = base_dir.openDir(io, name, .{ .follow_symlinks = false }) catch |err| {
        debug_trace.logf("mcp-call", "socket sweep left name={s}: not opened err={s}", .{ name, @errorName(err) });
        return false;
    };
    defer folder.close(io);
    if (!ownPrivateFolder(folder)) {
        debug_trace.logf("mcp-call", "socket sweep left name={s}: not this user's private folder", .{name});
        return false;
    }
    const socket = folder.statFile(io, socket_name, .{ .follow_symlinks = false }) catch {
        debug_trace.logf("mcp-call", "socket sweep left name={s}: no socket", .{name});
        return false;
    };
    if (socket.kind != .unix_domain_socket) {
        debug_trace.logf("mcp-call", "socket sweep left name={s}: its socket is not one", .{name});
        return false;
    }
    const live = wire.openLiveFile(io, folder, wire.live_file) catch |err| {
        debug_trace.logf("mcp-call", "socket sweep left name={s}: live file not opened err={s}", .{ name, @errorName(err) });
        return false;
    };
    defer live.close(io);
    const free = live.tryLock(io, .exclusive) catch |err| {
        debug_trace.logf("mcp-call", "socket sweep left name={s}: lock not tried err={s}", .{ name, @errorName(err) });
        return false;
    };
    if (!free) return false;
    // Holding the lock, in a stop's order: the socket, the live file, the folder.
    folder.deleteFile(io, socket_name) catch |err| return leftAfter(name, "socket", err);
    folder.deleteFile(io, wire.live_file) catch |err| return leftAfter(name, "live file", err);
    base_dir.deleteDir(io, name) catch |err| return leftAfter(name, "folder", err);
    debug_trace.logf("mcp-call", "socket sweep removed a killed fx's folder name={s}", .{name});
    return true;
}

fn leftAfter(name: []const u8, what: []const u8, err: anyerror) bool {
    debug_trace.logf("mcp-call", "socket sweep left name={s}: {s} not removed err={s}", .{ name, what, @errorName(err) });
    return false;
}

/// Whether the open folder belongs to this user and only this user can use it.
fn ownPrivateFolder(folder: std.Io.Dir) bool {
    if (comptime builtin.target.os.tag == .linux) {
        const linux = std.os.linux;
        var buf = std.mem.zeroes(linux.Statx);
        if (linux.errno(linux.statx(folder.handle, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &buf)) != .SUCCESS) return false;
        return buf.uid == linux.geteuid() and buf.mode & 0o077 == 0;
    } else {
        var buf = std.mem.zeroes(std.c.Stat);
        if (std.c.fstat(folder.handle, &buf) != 0) return false;
        return buf.uid == std.c.geteuid() and buf.mode & 0o077 == 0;
    }
}

const testing = std.testing;

/// A folder of the test's own under /tmp, short enough that a socket path in
/// it fits the system's limit, which a `.zig-cache` folder can pass.
const Base = struct {
    path_buffer: [32]u8 = undefined,
    path: []const u8 = "",
    dir: std.Io.Dir = undefined,

    fn make(self: *Base, io: std.Io) !void {
        var suffix: [4]u8 = undefined;
        io.random(&suffix);
        self.path = try fmt_rt.bufPrint(&self.path_buffer, "/tmp/fxsw-{x}", .{suffix});
        try std.Io.Dir.cwd().createDir(io, self.path, .fromMode(0o700));
        self.dir = try std.Io.Dir.cwd().openDir(io, self.path, .{ .iterate = true });
    }

    fn cleanup(self: *Base, io: std.Io) void {
        self.dir.close(io);
        std.Io.Dir.cwd().deleteTree(io, self.path) catch |err| debug_trace.logf("mcp-call", "socket sweep test folder not removed err={s}", .{@errorName(err)});
    }
};

/// Makes a bridge folder `name` in `base` as a start does: 0700 and a live
/// file, then a bound socket unless `with_socket` is false. Returns the
/// listener, which the caller deinits; the socket file stays.
fn makeFolder(io: std.Io, base: *const Base, name: []const u8, with_socket: bool) !?std.Io.net.Server {
    try base.dir.createDir(io, name, .fromMode(0o700));
    var folder = try base.dir.openDir(io, name, .{});
    defer folder.close(io);
    const live = try folder.createFile(io, wire.live_file, .{ .permissions = .fromMode(0o600) });
    live.close(io);
    if (!with_socket) return null;
    var socket_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const socket_path = try fmt_rt.bufPrint(&socket_buffer, "{s}/{s}/{s}", .{ base.path, name, socket_name });
    const address = try std.Io.net.UnixAddress.init(socket_path);
    return try address.listen(io, .{});
}

fn exists(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return true;
}

test "a killed fx's socket folder is swept, and a running fx's and a starting fx's are not" {
    if (comptime !(builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin())) return error.SkipZigTest;
    const io = testing.io;
    var base: Base = .{};
    try base.make(io);
    defer base.cleanup(io);

    // Killed: a socket and a live file with a free lock.
    const killed = "fx-mcp-00000000000000aa";
    var killed_listener = (try makeFolder(io, &base, killed, true)).?;
    killed_listener.deinit(io);
    // Running: the same, with the live file's lock held.
    const running = "fx-mcp-00000000000000bb";
    var running_listener = (try makeFolder(io, &base, running, true)).?;
    defer running_listener.deinit(io);
    var running_dir = try base.dir.openDir(io, running, .{});
    defer running_dir.close(io);
    const held = try running_dir.openFile(io, wire.live_file, .{});
    defer held.close(io);
    try testing.expect(try held.tryLock(io, .exclusive));
    // Starting: a live file, not locked yet, and no socket.
    const starting = "fx-mcp-00000000000000cc";
    _ = try makeFolder(io, &base, starting, false);

    try testing.expectEqual(@as(usize, 1), sweep(io, base.path));
    try testing.expect(!exists(io, base.dir, killed));
    try testing.expect(exists(io, base.dir, running));
    try testing.expect(exists(io, running_dir, socket_name));
    try testing.expect(exists(io, base.dir, starting));
}

test "the socket sweep leaves a link, a shared folder, a file, and other names alone" {
    if (comptime !(builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin())) return error.SkipZigTest;
    const io = testing.io;
    var base: Base = .{};
    try base.make(io);
    defer base.cleanup(io);

    // A stale folder under another name, and a link to it named as a bridge folder.
    const target = "elsewhere";
    var target_listener = (try makeFolder(io, &base, target, true)).?;
    target_listener.deinit(io);
    try base.dir.symLink(io, target, "fx-mcp-00000000000000dd", .{ .is_directory = true });
    // A stale folder that others can read.
    const shared = "fx-mcp-00000000000000ee";
    var shared_listener = (try makeFolder(io, &base, shared, true)).?;
    shared_listener.deinit(io);
    try base.dir.setFilePermissions(io, shared, .fromMode(0o755), .{});
    // A file with a bridge folder's name, and a stale folder with a wrong name.
    const file = try base.dir.createFile(io, "fx-mcp-00000000000000ff", .{});
    file.close(io);
    const wrong = "fx-mcp-NOTHEX0000000000";
    var wrong_listener = (try makeFolder(io, &base, wrong, true)).?;
    wrong_listener.deinit(io);

    try testing.expectEqual(@as(usize, 0), sweep(io, base.path));
    try testing.expect(exists(io, base.dir, "fx-mcp-00000000000000dd"));
    var target_dir = try base.dir.openDir(io, target, .{});
    defer target_dir.close(io);
    try testing.expect(exists(io, target_dir, socket_name));
    try testing.expect(exists(io, base.dir, shared));
    try testing.expect(exists(io, base.dir, "fx-mcp-00000000000000ff"));
    try testing.expect(exists(io, base.dir, wrong));
}

/// Puts a FIFO, which no process writes, in place of `name`'s live file.
fn liveFileToFifo(io: std.Io, base: *const Base, name: []const u8) !void {
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var folder = try base.dir.openDir(io, name, .{});
    defer folder.close(io);
    try folder.deleteFile(io, wire.live_file);
    var buffer: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path = try fmt_rt.bufPrint(buffer[0..std.Io.Dir.max_path_bytes], "{s}/{s}/{s}", .{ base.path, name, wire.live_file });
    buffer[path.len] = 0;
    if (fifo_c.mkfifo(buffer[0..path.len :0], 0o600) != 0) return error.MkfifoFailed;
}

// An open of a FIFO that no process writes waits forever, and the sweep runs
// under the bridge's lock, so one such folder would stop every later bridge
// start (`tests/tla/tool_bridge/SocketSweep.tla` NeverStuck).
test "the socket sweep leaves a folder whose live file is a FIFO, and does not wait on it" {
    if (comptime !(builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin())) return error.SkipZigTest;
    const io = testing.io;
    var base: Base = .{};
    try base.make(io);
    defer base.cleanup(io);

    const name = "fx-mcp-0000000000000a01";
    var listener = (try makeFolder(io, &base, name, true)).?;
    listener.deinit(io);
    try liveFileToFifo(io, &base, name);

    try testing.expectEqual(@as(usize, 0), sweep(io, base.path));
    var folder = try base.dir.openDir(io, name, .{});
    defer folder.close(io);
    try testing.expect(exists(io, folder, socket_name));
    try testing.expect(exists(io, folder, wire.live_file));
}

// A live file that is a link would lead the sweep to lock the file it names
// and then remove the folder (`tests/tla/tool_bridge/SocketSweep.tla`
// HostileUntouched).
test "the socket sweep leaves a folder whose live file is a link" {
    if (comptime !(builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin())) return error.SkipZigTest;
    const io = testing.io;
    var base: Base = .{};
    try base.make(io);
    defer base.cleanup(io);

    const outside = try base.dir.createFile(io, "outside", .{});
    outside.close(io);
    const name = "fx-mcp-0000000000000a02";
    var listener = (try makeFolder(io, &base, name, true)).?;
    listener.deinit(io);
    var folder = try base.dir.openDir(io, name, .{});
    defer folder.close(io);
    try folder.deleteFile(io, wire.live_file);
    try folder.symLink(io, "../outside", wire.live_file, .{});

    try testing.expectEqual(@as(usize, 0), sweep(io, base.path));
    try testing.expect(exists(io, base.dir, name));
    try testing.expect(exists(io, folder, socket_name));
    try testing.expect(exists(io, folder, wire.live_file));
    try testing.expect(exists(io, base.dir, "outside"));
}

// A live file that is a second name of a file outside would lead the sweep to
// lock that file and then remove the folder (`HostileUntouched`).
test "the socket sweep leaves a folder whose live file has another name" {
    if (comptime !(builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin())) return error.SkipZigTest;
    const io = testing.io;
    var base: Base = .{};
    try base.make(io);
    defer base.cleanup(io);

    const outside = try base.dir.createFile(io, "outside", .{});
    outside.close(io);
    const name = "fx-mcp-0000000000000a03";
    var listener = (try makeFolder(io, &base, name, true)).?;
    listener.deinit(io);
    var folder = try base.dir.openDir(io, name, .{});
    defer folder.close(io);
    try folder.deleteFile(io, wire.live_file);
    try base.dir.hardLink("outside", folder, wire.live_file, io, .{});

    try testing.expectEqual(@as(usize, 0), sweep(io, base.path));
    try testing.expect(exists(io, folder, socket_name));
    try testing.expect(exists(io, folder, wire.live_file));
}

test "a listing's entry may be a folder when it is one or its kind is not recorded" {
    try testing.expect(mayBeFolder(.directory));
    try testing.expect(mayBeFolder(.unknown));
    try testing.expect(!mayBeFolder(.file));
    try testing.expect(!mayBeFolder(.sym_link));
}

test "a bridge folder's name is the prefix and 16 lowercase hex digits" {
    try testing.expect(isFolderName("fx-mcp-0123456789abcdef"));
    try testing.expect(!isFolderName("fx-mcp-0123456789ABCDEF"));
    try testing.expect(!isFolderName("fx-mcp-0123456789abcde"));
    try testing.expect(!isFolderName("fx-mcp-0123456789abcdef0"));
    try testing.expect(!isFolderName("fx-mcq-0123456789abcdef"));
}
