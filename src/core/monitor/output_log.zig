//! Everything a monitor prints, kept in a file the agent can read with
//! `read_file`, whatever the events showed. A session's files live in
//! `~/.fx/monitors/<session-id>/`, one `<monitor-id>.log` for each monitor. A
//! file that reaches `max_file_bytes` becomes `<monitor-id>.log.1`, replacing
//! the one before it, so a monitor keeps its newest output in at most twice
//! that size. Each session folder keeps at most `max_session_logs` distinct
//! monitor log sets (pruning the oldest ones first) and is removed when its
//! saved record is cleared with no live monitors running or when the session
//! closes with no active monitors or pending restart note (R3.7).

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");

const Allocator = std.mem.Allocator;

const folder_name = "monitors";

/// The size at which a monitor's file rolls over to `.log.1`.
pub const max_file_bytes: u64 = 4 * 1024 * 1024;

/// The most distinct `mon-N` log sets kept in one session folder at once (R3.7).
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
/// sets by removing the oldest ones first (by file mtime, breaking ties
/// lexicographically, never evicting `keep_id` itself).
fn pruneSessionLogs(alloc: Allocator, folder: []const u8, keep_id: []const u8) void {
    const io = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch return;
    defer dir.close(io);

    const LogStem = struct {
        id: []u8,
        mtime_ns: i96,
        evicted: bool = false,
    };

    var stems: std.ArrayList(LogStem) = .empty;
    defer {
        for (stems.items) |stem| alloc.free(stem.id);
        stems.deinit(alloc);
    }

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const stem = logStem(entry.name) orelse continue;
        const mtime_ns: i96 = if (dir.statFile(io, entry.name, .{})) |st| st.mtime.nanoseconds else |_| 0;
        var found = false;
        for (stems.items) |*existing| {
            if (std.mem.eql(u8, existing.id, stem)) {
                if (mtime_ns > existing.mtime_ns) existing.mtime_ns = mtime_ns;
                found = true;
                break;
            }
        }
        if (!found) {
            const copy = alloc.dupe(u8, stem) catch return;
            stems.append(alloc, .{ .id = copy, .mtime_ns = mtime_ns }) catch {
                alloc.free(copy);
                return;
            };
        }
    }

    var remaining = stems.items.len;
    while (remaining > max_session_logs) : (remaining -= 1) {
        var oldest_index: ?usize = null;
        for (stems.items, 0..) |stem, idx| {
            if (stem.evicted) continue;
            if (std.mem.eql(u8, stem.id, keep_id)) continue;
            if (oldest_index == null) {
                oldest_index = idx;
                continue;
            }
            const cur = stems.items[oldest_index.?];
            if (stem.mtime_ns < cur.mtime_ns or
                (stem.mtime_ns == cur.mtime_ns and std.mem.order(u8, stem.id, cur.id) == .lt))
            {
                oldest_index = idx;
            }
        }
        const evict_idx = oldest_index orelse break;
        stems.items[evict_idx].evicted = true;
        const evict_id = stems.items[evict_idx].id;

        var name_buf: [80]u8 = undefined;
        if (std.mem.print(&name_buf, "{s}.log", .{evict_id})) |log_name| {
            dir.deleteFile(io, log_name) catch {}; // already gone or raced is fine
        } else |_| {}
        if (std.mem.print(&name_buf, "{s}.log.1", .{evict_id})) |rolled_name| {
            dir.deleteFile(io, rolled_name) catch {}; // rolled file may not exist
        } else |_| {}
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

/// Removes any prior `<monitor-id>.log` and `<monitor-id>.log.1` so a new
/// monitor reusing `monitor_id` starts with a clean log and never mixes its
/// output with an earlier run. Missing files are ignored.
pub fn reset(alloc: Allocator, home: []const u8, session_id: []const u8, monitor_id: []const u8) void {
    const path = filePath(alloc, home, session_id, monitor_id) catch return;
    defer alloc.free(path);
    const io = io_mod.getIo();
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const older = fmt_rt.allocPrint(alloc, "{s}.1", .{path}) catch return;
    defer alloc.free(older);
    std.Io.Dir.deleteFileAbsolute(io, older) catch {};
}

fn logStem(file_name: []const u8) ?[]const u8 {
    const base = if (std.mem.endsWith(u8, file_name, ".log.1"))
        file_name[0 .. file_name.len - ".log.1".len]
    else if (std.mem.endsWith(u8, file_name, ".log"))
        file_name[0 .. file_name.len - ".log".len]
    else
        return null;
    if (!plainName(base)) return null;
    return base;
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

test "reset removes an earlier monitor's log and rolled log without touching other logs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    try append(alloc, home, "sess1", "fx-main-ci", "old output\n");
    try append(alloc, home, "sess1", "other", "keep me\n");
    const path = try filePath(alloc, home, "sess1", "fx-main-ci");
    defer alloc.free(path);
    const rolled = try fmt_rt.allocPrint(alloc, "{s}.1", .{path});
    defer alloc.free(rolled);
    {
        var f = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), rolled, .{});
        defer f.close(io_mod.getIo());
        try f.writeStreamingAll(io_mod.getIo(), "older rolled\n");
    }

    reset(alloc, home, "sess1", "fx-main-ci");
    try std.testing.expectError(error.FileNotFound, readAll(alloc, path, 64));
    try std.testing.expectError(error.FileNotFound, readAll(alloc, rolled, 64));

    try append(alloc, home, "sess1", "fx-main-ci", "new output\n");
    const fresh = try readAll(alloc, path, 64);
    defer alloc.free(fresh);
    try std.testing.expectEqualStrings("new output\n", fresh);

    const other_path = try filePath(alloc, home, "sess1", "other");
    defer alloc.free(other_path);
    const other = try readAll(alloc, other_path, 64);
    defer alloc.free(other);
    try std.testing.expectEqualStrings("keep me\n", other);
}

test "session log folder bounds distinct monitor logs to max_session_logs by pruning oldest logs first" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var buf: [32]u8 = undefined;
    for (1..(max_session_logs + 4)) |n| {
        const mon_id = try std.mem.print(&buf, "job-{d:0>2}", .{n});
        try append(alloc, home, "sess1", mon_id, "line\n");
    }
    const folder = try folderPath(alloc, home, "sess1");
    defer alloc.free(folder);
    const io = io_mod.getIo();
    var dir = try std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (logStem(entry.name) != null) count += 1;
    }
    try std.testing.expectEqual(max_session_logs, count);
    const newest = try filePath(alloc, home, "sess1", "job-19");
    defer alloc.free(newest);
    _ = try std.Io.Dir.cwd().statFile(io, newest, .{});
}
