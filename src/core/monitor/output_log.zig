//! Everything a monitor prints, kept in a file the agent can read with
//! `read_file`, whatever the events showed. A session's files live in
//! `~/.fx/monitors/<session-id>/`, one `<monitor-id>.log` for each monitor. A
//! file that reaches `max_file_bytes` becomes `<monitor-id>.log.1`, replacing
//! the one before it, so a monitor keeps its newest output in at most twice
//! that size. Each session folder keeps at most `max_session_logs` distinct
//! monitor log sets (pruning the lowest-numbered ones) and is removed when its
//! saved record is cleared with no live monitors running or when the session
//! closes with no active monitors or pending restart note (R3.7).

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");
const saved = @import("saved.zig");

const Allocator = std.mem.Allocator;

const folder_name = "monitors";

/// The size at which a monitor's file rolls over to `.log.1`.
pub const max_file_bytes: u64 = 4 * 1024 * 1024;

/// The most distinct monitor log sets kept in one session folder at once (R3.7).
pub const max_session_logs: usize = 16;

/// Whether `name` is a plain session or monitor id, so it can never name
/// another folder.
fn plainName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

/// A session's folder. Caller owns the result.
fn folderPath(alloc: Allocator, home: []const u8, session_id: []const u8) ![]u8 {
    if (!plainName(session_id)) return error.InvalidName;
    return profile_paths.rootPath(alloc, home, &.{ folder_name, session_id });
}

/// The file a monitor's output goes to. Caller owns the result.
pub fn filePath(alloc: Allocator, home: []const u8, session_id: []const u8, monitor_id: []const u8) ![]u8 {
    if (!plainName(session_id) or !plainName(monitor_id)) return error.InvalidName;
    const name = try fmt_rt.allocPrint(alloc, "{s}.log", .{monitor_id});
    defer alloc.free(name);
    return profile_paths.rootPath(alloc, home, &.{ folder_name, session_id, name });
}

/// Adds `bytes` to the monitor's file, which only its owner can read.
pub fn append(alloc: Allocator, home: []const u8, session_id: []const u8, monitor_id: []const u8, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    const folder = try folderPath(alloc, home, session_id);
    defer alloc.free(folder);
    try io_mod.makeDirRecursive(folder);
    const path = try filePath(alloc, home, session_id, monitor_id);
    defer alloc.free(path);
    const io = io_mod.getIo();
    var opened = try openForAppend(path);
    const created_empty = opened.size == 0;
    if (opened.size >= max_file_bytes) {
        opened.file.close(io);
        const older = try fmt_rt.allocPrint(alloc, "{s}.1", .{path});
        defer alloc.free(older);
        try std.Io.Dir.renameAbsolute(path, older, io);
        opened = try openForAppend(path);
    }
    defer opened.file.close(io);
    try opened.file.writePositionalAll(io, bytes, opened.size);
    if (created_empty) pruneSessionLogs(alloc, folder, monitor_id);
}

/// Bounds a session's log folder to `max_session_logs` distinct monitor log
/// sets by removing the lowest-numbered ones (never `keep_id` itself).
fn pruneSessionLogs(alloc: Allocator, folder: []const u8, keep_id: []const u8) void {
    const io = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch return;
    defer dir.close(io);

    // Keep the prefix with the number: a downgrade can leave both spellings
    // on disk, and a rolled file counts toward the same set as its current log.
    const Log = struct { number: u64, legacy: bool };
    var logs: std.ArrayList(Log) = .empty;
    defer logs.deinit(alloc);
    var limit = max_session_logs;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const id = logMonitorId(entry.name) orelse continue;
        const number = saved.parseMonitorNumber(id) orelse continue;
        if (std.mem.eql(u8, id, keep_id)) {
            limit = max_session_logs - 1;
            continue;
        }
        const legacy = std.mem.startsWith(u8, id, saved.legacy_id_prefix);
        for (logs.items) |log| {
            if (log.number == number and log.legacy == legacy) break;
        } else logs.append(alloc, .{ .number = number, .legacy = legacy }) catch return;
    }

    while (logs.items.len > limit) {
        var oldest: usize = 0;
        for (logs.items, 0..) |log, i| {
            if (log.number < logs.items[oldest].number) oldest = i;
        }
        const log = logs.swapRemove(oldest);
        const prefix = if (log.legacy) saved.legacy_id_prefix else saved.id_prefix;
        var name_buf: [saved.id_prefix.len + 20 + ".log.1".len]u8 = undefined;
        for ([_][]const u8{ ".log", ".log.1" }) |suffix| {
            const name = std.mem.print(&name_buf, "{s}{d}{s}", .{ prefix, log.number, suffix }) catch continue;
            dir.deleteFile(io, name) catch {}; // Already gone or never rolled.
        }
    }
}

const Opened = struct { file: std.Io.File, size: u64 };

/// The file at `path`, created if missing, and its size. On an error the
/// file is closed, so no failure leaves it open.
fn openForAppend(path: []const u8) !Opened {
    const io = io_mod.getIo();
    const file = try createForAppend(path);
    errdefer file.close(io);
    return .{ .file = file, .size = (try file.stat(io)).size };
}

/// A FIFO or another non-regular file fails with `error.DurablePathUnsafe` at once; the open never waits on it.
fn createForAppend(path: []const u8) !std.Io.File {
    return io_mod.openRegularFileForAppendAbsolute(path, .follow);
}

/// Highest number from current or legacy monitor logs, including rolled files.
/// Returns 0 when the folder holds none. Older `shell-N.log` files are ignored.
pub fn maxMonitorNumber(alloc: Allocator, home: []const u8, session_id: []const u8) u64 {
    const folder = folderPath(alloc, home, session_id) catch return 0;
    defer alloc.free(folder);
    const io = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var max_num: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const id = logMonitorId(entry.name) orelse continue;
        max_num = @max(max_num, saved.parseMonitorNumber(id) orelse continue);
    }
    return max_num;
}

fn logMonitorId(file_name: []const u8) ?[]const u8 {
    return if (std.mem.endsWith(u8, file_name, ".log.1"))
        file_name[0 .. file_name.len - ".log.1".len]
    else if (std.mem.endsWith(u8, file_name, ".log"))
        file_name[0 .. file_name.len - ".log".len]
    else
        return null;
}

/// Removes a session's folder and every file in it. Nothing to remove is fine.
pub fn removeSession(alloc: Allocator, home: []const u8, session_id: []const u8) void {
    const folder = folderPath(alloc, home, session_id) catch return;
    defer alloc.free(folder);
    // A folder that is gone, or that cannot be removed, leaves only output
    // the next normal quit of that session removes again.
    std.Io.Dir.cwd().deleteTree(io_mod.getIo(), folder) catch return;
}

fn readAll(alloc: Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    return switch (io_mod.readRegularFile(alloc, path, max_bytes)) {
        // The reader allocated the bytes in `alloc`, so the caller owns them.
        .bytes => |bytes| @constCast(bytes),
        .missing => error.FileNotFound,
        .unreadable, .too_large => error.Unreadable,
    };
}

test "output is appended to the monitor's own file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try append(alloc, home, "sess1", "shell-1", "one\n");
    try append(alloc, home, "sess1", "shell-1", "two\n");
    try append(alloc, home, "sess1", "shell-2", "other\n");
    const path = try filePath(alloc, home, "sess1", "shell-1");
    defer alloc.free(path);
    const bytes = try readAll(alloc, path, 1024);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("one\ntwo\n", bytes);
}

test "a full file rolls over to .log.1 and a new file starts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const chunk = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(chunk);
    @memset(chunk, 'a');
    for (0..4) |_| try append(alloc, home, "sess1", "shell-1", chunk);
    try append(alloc, home, "sess1", "shell-1", "fresh\n");
    const path = try filePath(alloc, home, "sess1", "shell-1");
    defer alloc.free(path);
    const current = try readAll(alloc, path, 1024);
    defer alloc.free(current);
    try std.testing.expectEqualStrings("fresh\n", current);
    const older_path = try alloc.print("{s}.1", .{path});
    defer alloc.free(older_path);
    const older = try readAll(alloc, older_path, 5 * 1024 * 1024);
    defer alloc.free(older);
    try std.testing.expectEqual(@as(usize, max_file_bytes), older.len);
}

test "a name that is not plain names no file, and a folder goes with its session" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidName, filePath(alloc, "/Users/example", "../x", "shell-1"));
    try std.testing.expectError(error.InvalidName, filePath(alloc, "/Users/example", "s", "a/b"));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try append(alloc, home, "sess1", "shell-1", "x");
    removeSession(alloc, home, "sess1");
    const path = try filePath(alloc, home, "sess1", "shell-1");
    defer alloc.free(path);
    try std.testing.expectError(error.FileNotFound, readAll(alloc, path, 16));
}

test "FXC-2664: a regular monitor log is created with mode 0600 and appended to" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try append(alloc, home, "sess1", "shell-1", "one\n");
    try append(alloc, home, "sess1", "shell-1", "two\n");
    const path = try filePath(alloc, home, "sess1", "shell-1");
    defer alloc.free(path);
    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    const bytes = try readAll(alloc, path, 1024);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("one\ntwo\n", bytes);
}

test "FXC-2664: a FIFO monitor log fails the append at once and the open never waits for a reader" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const folder = try folderPath(alloc, home, "sess1");
    defer alloc.free(folder);
    try io_mod.makeDirRecursive(folder);
    const path = try filePath(alloc, home, "sess1", "shell-1");
    defer alloc.free(path);
    const path_z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(path_z);
    try testing_fifo.makeFifo(path_z.ptr);

    var guard: testing_fifo.ReaderGuard = .{};
    try guard.start(path_z.ptr);
    defer guard.finish();

    const appended = append(alloc, home, "sess1", "shell-1", "one\n");
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.DurablePathUnsafe, appended);
}

test "maxMonitorNumber reads current and legacy monitor logs and rolled files and ignores shell-N logs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try std.testing.expectEqual(@as(u64, 0), maxMonitorNumber(alloc, home, "sess1"));
    try append(alloc, home, "sess1", "shell-99", "old\n");
    try std.testing.expectEqual(@as(u64, 0), maxMonitorNumber(alloc, home, "sess1"));
    try append(alloc, home, "sess1", "mon-2", "a\n");
    try std.testing.expectEqual(@as(u64, 2), maxMonitorNumber(alloc, home, "sess1"));
    try append(alloc, home, "sess1", "monitor-5", "b\n");
    const path = try filePath(alloc, home, "sess1", "monitor-5");
    defer alloc.free(path);
    const rolled = try std.mem.concat(alloc, u8, &.{ path, ".1" });
    defer alloc.free(rolled);
    try std.Io.Dir.renameAbsolute(path, rolled, io_mod.getIo());
    try std.testing.expectEqual(@as(u64, 5), maxMonitorNumber(alloc, home, "sess1"));
}

test "session log folder bounds distinct monitor logs to max_session_logs by pruning lowest-numbered logs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var buf: [16]u8 = undefined;
    for (1..(max_session_logs + 4)) |n| {
        const mon_id = try std.mem.print(&buf, "{s}{d}", .{ if (n == 1) "mon-" else "monitor-", n });
        try append(alloc, home, "sess1", mon_id, "line\n");
    }
    const oldest = try filePath(alloc, home, "sess1", "mon-1");
    defer alloc.free(oldest);
    const second = try filePath(alloc, home, "sess1", "monitor-2");
    defer alloc.free(second);
    const newest = try filePath(alloc, home, "sess1", "monitor-19");
    defer alloc.free(newest);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), oldest, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), second, .{}));
    _ = try std.Io.Dir.cwd().statFile(io_mod.getIo(), newest, .{});
    try std.testing.expectEqual(@as(u64, max_session_logs + 3), maxMonitorNumber(alloc, home, "sess1"));
}
