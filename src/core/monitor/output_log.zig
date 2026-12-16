//! Everything a monitor prints, kept in a file the agent can read with
//! `read_file`, whatever the events showed. A session's files live in
//! `~/.fx/monitors/<session-id>/`, one `<monitor-id>.log` for each monitor. A
//! file that reaches `max_file_bytes` becomes `<monitor-id>.log.1`, replacing
//! the one before it, so a monitor keeps its newest output in at most twice
//! that size. Each session folder keeps at most `max_session_logs` distinct
//! `mon-N` log sets (pruning the lowest-numbered ones) and is removed when its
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

/// Maximum bytes loaded per retained log page in the `/monitor` log viewer (R3.7).
pub const page_bytes: usize = 64 * 1024;

/// The most distinct `mon-N` log sets kept in one session folder at once (R3.7).
pub const max_session_logs: usize = 16;

pub const PageRequest = union(enum) {
    tail,
    at_offset: u64,
    before_offset: u64,
};

pub const LogPage = struct {
    bytes: []u8,
    window_start: u64,
    window_end: u64,
    total_bytes: u64,
    older_bytes: u64,
    current_bytes: u64,

    pub fn deinit(self: LogPage, alloc: Allocator) void {
        if (self.bytes.len > 0) alloc.free(self.bytes);
    }

    pub fn hasEarlier(self: LogPage) bool {
        return self.window_start > 0;
    }

    pub fn hasLater(self: LogPage) bool {
        return self.window_end < self.total_bytes;
    }

    pub fn hasRolled(self: LogPage) bool {
        return self.older_bytes > 0;
    }
};

pub const PageResult = union(enum) {
    loaded: LogPage,
    missing,
    unsafe_path,
    unreadable,

    pub fn deinit(self: PageResult, alloc: Allocator) void {
        switch (self) {
            .loaded => |page| page.deinit(alloc),
            .missing, .unsafe_path, .unreadable => {},
        }
    }
};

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

/// Bounds a session's log folder to `max_session_logs` distinct `mon-N` log
/// sets by removing the lowest-numbered ones (never `keep_id` itself).
fn pruneSessionLogs(alloc: Allocator, folder: []const u8, keep_id: []const u8) void {
    const keep_num = saved.parseMonitorNumber(keep_id);
    const io = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var numbers: std.ArrayList(u64) = .empty;
    defer numbers.deinit(alloc);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const num = logMonitorNumber(entry.name) orelse continue;
        if (std.mem.findScalar(u64, numbers.items, num) == null) {
            numbers.append(alloc, num) catch return;
        }
    }

    var remaining = numbers.items.len;
    while (remaining > max_session_logs) : (remaining -= 1) {
        var min_index: ?usize = null;
        for (numbers.items, 0..) |num, idx| {
            if (num == 0) continue;
            if (keep_num != null and num == keep_num.?) continue;
            if (min_index == null or num < numbers.items[min_index.?]) min_index = idx;
        }
        const evict_idx = min_index orelse break;
        const evict_num = numbers.items[evict_idx];
        numbers.items[evict_idx] = 0;

        var name_buf: [32]u8 = undefined;
        if (std.mem.print(&name_buf, "mon-{d}.log", .{evict_num})) |log_name| {
            dir.deleteFile(io, log_name) catch {}; // already gone or raced is fine
        } else |_| {}
        if (std.mem.print(&name_buf, "mon-{d}.log.1", .{evict_num})) |rolled_name| {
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

/// Highest `N` from any `mon-N.log` or `mon-N.log.1` file in the session's
/// folder, or 0 when the folder does not exist or holds none. Older `shell-N.log`
/// files are ignored.
pub fn maxMonitorNumber(alloc: Allocator, home: []const u8, session_id: []const u8) u64 {
    const folder = folderPath(alloc, home, session_id) catch return 0;
    defer alloc.free(folder);
    const io = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var max_num: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (logMonitorNumber(entry.name)) |num| {
            if (num > max_num) max_num = num;
        }
    }
    return max_num;
}

fn logMonitorNumber(file_name: []const u8) ?u64 {
    const base = if (std.mem.endsWith(u8, file_name, ".log.1"))
        file_name[0 .. file_name.len - ".log.1".len]
    else if (std.mem.endsWith(u8, file_name, ".log"))
        file_name[0 .. file_name.len - ".log".len]
    else
        return null;
    return saved.parseMonitorNumber(base);
}

/// Removes a session's folder and every file in it. Nothing to remove is fine.
pub fn removeSession(alloc: Allocator, home: []const u8, session_id: []const u8) void {
    const folder = folderPath(alloc, home, session_id) catch return;
    defer alloc.free(folder);
    // A folder that is gone, or that cannot be removed, leaves only output
    // the next normal quit of that session removes again.
    std.Io.Dir.cwd().deleteTree(io_mod.getIo(), folder) catch return;
}

const OpenLogFileResult = union(enum) {
    file: std.Io.File,
    missing,
    unsafe_path,
    unreadable,
};

fn openRegularLogNoFollow(dir: std.Io.Dir, name: []const u8) OpenLogFileResult {
    const file = io_mod.openExistingReadOnlyRegularFile(dir, name, .no_follow) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        error.DurablePathUnsafe, error.SymLinkLoop, error.NotDir => .unsafe_path,
        else => .unreadable,
    };
    return .{ .file = file };
}

fn readPositionalUpTo(file: std.Io.File, io: std.Io, dest: []u8, start_offset: u64) !usize {
    var total: usize = 0;
    while (total < dest.len) {
        const n = try file.readPositional(io, &.{dest[total..]}, start_offset + total);
        if (n == 0) break;
        total += n;
    }
    return total;
}

fn alignUtf8Start(bytes: []const u8, start: usize) usize {
    const base = @min(start, bytes.len);
    var i = base;
    var skipped: usize = 0;
    while (i < bytes.len and skipped < 3 and (bytes[i] & 0xC0) == 0x80) {
        i += 1;
        skipped += 1;
    }
    // More than 3 continuation bytes (or hitting the end of `bytes`) indicates
    // malformed UTF-8 rather than a split valid codepoint: keep `base` so we
    // never drop bytes or stall paging progress.
    if (i >= bytes.len or (bytes[i] & 0xC0) == 0x80) return base;
    return i;
}

fn alignUtf8End(bytes: []const u8, end: usize) usize {
    const clamped = @min(end, bytes.len);
    if (clamped == 0) return 0;
    var start = clamped;
    while (start > 0 and clamped - start < 4) {
        start -= 1;
        if ((bytes[start] & 0xC0) != 0x80) {
            const seq_len = std.unicode.utf8ByteSequenceLength(bytes[start]) catch return clamped;
            if (start + seq_len > clamped) return if (start > 0) start else clamped;
            return clamped;
        }
    }
    return clamped;
}

/// Reads one bounded page (at most `page_bytes`) from the retained chronological
/// log stream `[<mon-N>.log.1][<mon-N>.log]` derived strictly from `home`,
/// `session_id`, and a valid `mon-N` `monitor_id`. Refuses symlinks on both the
/// monitors/session folders and log files, and refuses FIFOs, directories, and
/// other non-regular files. Caller owns the returned `PageResult` (`deinit`).
pub fn readPage(
    alloc: Allocator,
    home: []const u8,
    session_id: []const u8,
    monitor_id: []const u8,
    req: PageRequest,
) Allocator.Error!PageResult {
    if (!plainName(session_id) or saved.parseMonitorNumber(monitor_id) == null) return .unsafe_path;

    const io = io_mod.getIo();
    const profile_root = try profile_paths.rootPath(alloc, home, &.{});
    defer alloc.free(profile_root);

    var profile_dir = std.Io.Dir.openDirAbsolute(io, profile_root, .{}) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        else => .unreadable,
    };
    defer profile_dir.close(io);

    var monitors_dir = profile_dir.openDir(io, folder_name, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        error.SymLinkLoop, error.NotDir => .unsafe_path,
        else => .unreadable,
    };
    defer monitors_dir.close(io);

    var session_dir = monitors_dir.openDir(io, session_id, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        error.SymLinkLoop, error.NotDir => .unsafe_path,
        else => .unreadable,
    };
    defer session_dir.close(io);

    var older_name_buf: [40]u8 = undefined;
    const older_name = std.mem.print(&older_name_buf, "{s}.log.1", .{monitor_id}) catch return .unsafe_path;
    var current_name_buf: [40]u8 = undefined;
    const current_name = std.mem.print(&current_name_buf, "{s}.log", .{monitor_id}) catch return .unsafe_path;

    const older_file: ?std.Io.File = switch (openRegularLogNoFollow(session_dir, older_name)) {
        .file => |f| f,
        .missing => null,
        .unsafe_path => return .unsafe_path,
        .unreadable => return .unreadable,
    };
    defer if (older_file) |f| f.close(io);

    const current_file: ?std.Io.File = switch (openRegularLogNoFollow(session_dir, current_name)) {
        .file => |f| f,
        .missing => null,
        .unsafe_path => return .unsafe_path,
        .unreadable => return .unreadable,
    };
    defer if (current_file) |f| f.close(io);

    if (older_file == null and current_file == null) return .missing;

    const older_size: u64 = if (older_file) |f| (f.stat(io) catch return .unreadable).size else 0;
    const current_size: u64 = if (current_file) |f| (f.stat(io) catch return .unreadable).size else 0;
    const total_bytes: u64 = older_size +| current_size;
    if (total_bytes == 0) {
        return .{ .loaded = .{
            .bytes = &.{},
            .window_start = 0,
            .window_end = 0,
            .total_bytes = 0,
            .older_bytes = older_size,
            .current_bytes = current_size,
        } };
    }

    const page_u64: u64 = @intCast(page_bytes);
    const raw_start: u64 = switch (req) {
        .tail => total_bytes -| page_u64,
        .at_offset => |off| @min(off, total_bytes),
        .before_offset => |off| @min(off, total_bytes) -| page_u64,
    };
    const raw_end: u64 = switch (req) {
        .tail => total_bytes,
        .at_offset => @min(total_bytes, raw_start +| page_u64),
        .before_offset => |off| @min(off, total_bytes),
    };
    if (raw_end <= raw_start) {
        return .{ .loaded = .{
            .bytes = &.{},
            .window_start = raw_start,
            .window_end = raw_start,
            .total_bytes = total_bytes,
            .older_bytes = older_size,
            .current_bytes = current_size,
        } };
    }

    const want_len: usize = @intCast(raw_end - raw_start);
    const raw = try alloc.alloc(u8, want_len);
    defer alloc.free(raw);

    var filled: usize = 0;
    if (older_file) |f| {
        if (raw_start < older_size) {
            const older_part: usize = @intCast(@min(raw_end, older_size) - raw_start);
            const got = readPositionalUpTo(f, io, raw[0..older_part], raw_start) catch return .unreadable;
            filled += got;
        }
    }
    if (current_file) |f| {
        if (raw_end > older_size) {
            const cur_start: u64 = raw_start -| older_size;
            const cur_part: usize = @intCast(raw_end - @max(raw_start, older_size));
            const room = @min(cur_part, raw.len - filled);
            const got = readPositionalUpTo(f, io, raw[filled .. filled + room], cur_start) catch return .unreadable;
            filled += got;
        }
    }

    const actual = raw[0..filled];
    const actual_end = raw_start + filled;

    // Keep adjoining page boundaries strictly contiguous: only trim the outer
    // edge away from the caller's anchor (`.at_offset` keeps `raw_start`;
    // `.tail` and `.before_offset` keep `actual_end`). Never trim EOF partial
    // bytes or continuation bytes from an adjoining page.
    const trim_start: usize = switch (req) {
        .at_offset => 0,
        .tail, .before_offset => blk: {
            if (raw_start == 0 or actual.len == 0) break :blk 0;
            if (std.mem.findScalar(u8, actual, '\n')) |nl| {
                if (nl + 1 < actual.len) break :blk nl + 1;
            }
            break :blk alignUtf8Start(actual, 0);
        },
    };

    const trim_end: usize = switch (req) {
        .tail, .before_offset => actual.len,
        .at_offset => blk: {
            if (actual_end >= total_bytes or actual.len == 0) break :blk actual.len;
            if (std.mem.findScalarLast(u8, actual, '\n')) |nl| {
                break :blk nl + 1;
            }
            break :blk alignUtf8End(actual, actual.len);
        },
    };

    const slice = actual[trim_start..trim_end];
    const owned: []u8 = if (slice.len > 0) try alloc.dupe(u8, slice) else &.{};
    return .{ .loaded = .{
        .bytes = owned,
        .window_start = raw_start + trim_start,
        .window_end = raw_start + trim_end,
        .total_bytes = total_bytes,
        .older_bytes = older_size,
        .current_bytes = current_size,
    } };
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

test "maxMonitorNumber reads mon-N logs and rolled files and ignores shell-N logs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try std.testing.expectEqual(@as(u64, 0), maxMonitorNumber(alloc, home, "sess1"));
    try append(alloc, home, "sess1", "shell-99", "old\n");
    try std.testing.expectEqual(@as(u64, 0), maxMonitorNumber(alloc, home, "sess1"));
    try append(alloc, home, "sess1", "mon-2", "a\n");
    try append(alloc, home, "sess1", "mon-5", "b\n");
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
        const mon_id = try std.mem.print(&buf, "mon-{d}", .{n});
        try append(alloc, home, "sess1", mon_id, "line\n");
    }
    const oldest = try filePath(alloc, home, "sess1", "mon-1");
    defer alloc.free(oldest);
    const second = try filePath(alloc, home, "sess1", "mon-2");
    defer alloc.free(second);
    const newest = try filePath(alloc, home, "sess1", "mon-19");
    defer alloc.free(newest);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), oldest, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io_mod.getIo(), second, .{}));
    _ = try std.Io.Dir.cwd().statFile(io_mod.getIo(), newest, .{});
    try std.testing.expectEqual(@as(u64, max_session_logs + 3), maxMonitorNumber(alloc, home, "sess1"));
}

test "monitor log: readPage reads .log.1 then .log in chronological order with bounded paging" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const folder = try folderPath(alloc, home, "sess1");
    defer alloc.free(folder);
    try io_mod.makeDirRecursive(folder);

    // Write > page_bytes across .log.1 (70 KiB) and .log (30 KiB).
    var older_buf: std.ArrayList(u8) = .empty;
    defer older_buf.deinit(alloc);
    var line_buf: [64]u8 = undefined;
    for (0..1400) |i| {
        const line = try std.mem.print(&line_buf, "old-line-{d:0>4}-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", .{i});
        try older_buf.appendSlice(alloc, line);
    }
    var cur_buf: std.ArrayList(u8) = .empty;
    defer cur_buf.deinit(alloc);
    for (0..600) |i| {
        const line = try std.mem.print(&line_buf, "cur-line-{d:0>4}-yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\n", .{i});
        try cur_buf.appendSlice(alloc, line);
    }

    const cur_path = try filePath(alloc, home, "sess1", "mon-1");
    defer alloc.free(cur_path);
    const old_path = try alloc.print("{s}.1", .{cur_path});
    defer alloc.free(old_path);
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = old_path, .data = older_buf.items });
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = cur_path, .data = cur_buf.items });

    // Tail page is bounded <= page_bytes and ends at the newest current line.
    const tail = try readPage(alloc, home, "sess1", "mon-1", .tail);
    defer tail.deinit(alloc);
    try std.testing.expect(tail == .loaded);
    try std.testing.expect(tail.loaded.bytes.len <= page_bytes);
    try std.testing.expect(tail.loaded.hasEarlier());
    try std.testing.expect(!tail.loaded.hasLater());
    try std.testing.expect(tail.loaded.hasRolled());
    try std.testing.expect(std.mem.find(u8, tail.loaded.bytes, "cur-line-0599") != null);

    // Paging backward crosses cleanly into `.log.1` all the way to byte 0.
    var cursor = tail.loaded.window_start;
    var saw_first_old = false;
    var hops: usize = 0;
    while (cursor > 0 and hops < 10) : (hops += 1) {
        const prev = try readPage(alloc, home, "sess1", "mon-1", .{ .before_offset = cursor });
        defer prev.deinit(alloc);
        try std.testing.expect(prev == .loaded);
        try std.testing.expect(prev.loaded.bytes.len <= page_bytes);
        if (std.mem.find(u8, prev.loaded.bytes, "old-line-0000") != null) saw_first_old = true;
        try std.testing.expect(prev.loaded.window_start < cursor);
        cursor = prev.loaded.window_start;
    }
    try std.testing.expectEqual(@as(u64, 0), cursor);
    try std.testing.expect(saw_first_old);
}

test "monitor log: readPage enforces stable mon-N ids and refuses symlinks, FIFOs, and directories" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    // Non-mon-N IDs and traversal names are refused without disk reads.
    try std.testing.expectEqual(PageResult.unsafe_path, try readPage(alloc, home, "../evil", "mon-1", .tail));
    try std.testing.expectEqual(PageResult.unsafe_path, try readPage(alloc, home, "sess1", "shell-1", .tail));
    try std.testing.expectEqual(PageResult.unsafe_path, try readPage(alloc, home, "sess1", "mon-0", .tail));
    try std.testing.expectEqual(PageResult.unsafe_path, try readPage(alloc, home, "sess1", "mon-1/../../etc", .tail));

    const folder = try folderPath(alloc, home, "sess1");
    defer alloc.free(folder);
    try io_mod.makeDirRecursive(folder);

    const secret = try alloc.print("{s}/secret.txt", .{home});
    defer alloc.free(secret);
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = secret, .data = "TOP_SECRET\n" });

    // Symlink at mon-1.log is refused.
    const log1 = try filePath(alloc, home, "sess1", "mon-1");
    defer alloc.free(log1);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), secret, log1, .{});
    try std.testing.expectEqual(PageResult.unsafe_path, try readPage(alloc, home, "sess1", "mon-1", .tail));

    // Symlink at mon-2.log.1 alongside regular mon-2.log is refused.
    const log2 = try filePath(alloc, home, "sess1", "mon-2");
    defer alloc.free(log2);
    const log2_old = try alloc.print("{s}.1", .{log2});
    defer alloc.free(log2_old);
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = log2, .data = "ok\n" });
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), secret, log2_old, .{});
    try std.testing.expectEqual(PageResult.unsafe_path, try readPage(alloc, home, "sess1", "mon-2", .tail));

    // FIFO at mon-3.log is refused without blocking.
    const log3 = try filePath(alloc, home, "sess1", "mon-3");
    defer alloc.free(log3);
    const log3_z = try alloc.dupeSentinel(u8, log3, 0);
    defer alloc.free(log3_z);
    try testing_fifo.makeFifo(log3_z.ptr);
    try std.testing.expectEqual(PageResult.unsafe_path, try readPage(alloc, home, "sess1", "mon-3", .tail));

    // Directory at mon-4.log is refused.
    const log4 = try filePath(alloc, home, "sess1", "mon-4");
    defer alloc.free(log4);
    try io_mod.makeDirRecursive(log4);
    try std.testing.expectEqual(PageResult.unsafe_path, try readPage(alloc, home, "sess1", "mon-4", .tail));

    // Symlinked session directory is refused.
    const outside_dir = try alloc.print("{s}/outside-dir", .{home});
    defer alloc.free(outside_dir);
    try io_mod.makeDirRecursive(outside_dir);
    const sym_sess = try folderPath(alloc, home, "sess-link");
    defer alloc.free(sym_sess);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), outside_dir, sym_sess, .{});
    try std.testing.expectEqual(PageResult.unsafe_path, try readPage(alloc, home, "sess-link", "mon-1", .tail));
}

fn expectReconstructBothDirections(
    alloc: Allocator,
    home: []const u8,
    session_id: []const u8,
    monitor_id: []const u8,
    expected: []const u8,
    check_valid_utf8: bool,
) !void {
    const max_hops: usize = (expected.len / page_bytes) * 4 + 16;

    // 1. Forward walk: `.at_offset` from 0 to total_bytes must be strictly contiguous and reconstruct `expected`.
    var forward: std.ArrayList(u8) = .empty;
    defer forward.deinit(alloc);
    var cursor: u64 = 0;
    var fwd_hops: usize = 0;
    while (cursor < expected.len) : (fwd_hops += 1) {
        try std.testing.expect(fwd_hops < max_hops);
        const res = try readPage(alloc, home, session_id, monitor_id, .{ .at_offset = cursor });
        defer res.deinit(alloc);
        try std.testing.expect(res == .loaded);
        const page = res.loaded;
        try std.testing.expectEqual(@as(u64, expected.len), page.total_bytes);
        try std.testing.expectEqual(cursor, page.window_start);
        try std.testing.expect(page.window_end > page.window_start);
        try std.testing.expectEqual(@as(usize, @intCast(page.window_end - page.window_start)), page.bytes.len);
        try std.testing.expect(page.bytes.len <= page_bytes);
        if (check_valid_utf8) try std.testing.expect(std.unicode.utf8ValidateSlice(page.bytes));
        try forward.appendSlice(alloc, page.bytes);
        cursor = page.window_end;
    }
    try std.testing.expectEqual(@as(u64, expected.len), cursor);
    try std.testing.expectEqualSlices(u8, expected, forward.items);

    // 2. Backward walk: `.tail` then `.before_offset` down to 0 must be strictly contiguous and reconstruct `expected`.
    var rev_pages: std.ArrayList([]u8) = .empty;
    defer {
        for (rev_pages.items) |chunk| alloc.free(chunk);
        rev_pages.deinit(alloc);
    }
    const tail_res = try readPage(alloc, home, session_id, monitor_id, .tail);
    defer tail_res.deinit(alloc);
    try std.testing.expect(tail_res == .loaded);
    const tail = tail_res.loaded;
    try std.testing.expectEqual(@as(u64, expected.len), tail.total_bytes);
    try std.testing.expectEqual(@as(u64, expected.len), tail.window_end);
    try std.testing.expect(tail.window_end > tail.window_start);
    try std.testing.expectEqual(@as(usize, @intCast(tail.window_end - tail.window_start)), tail.bytes.len);
    try std.testing.expect(tail.bytes.len <= page_bytes);
    if (check_valid_utf8) try std.testing.expect(std.unicode.utf8ValidateSlice(tail.bytes));
    try rev_pages.append(alloc, try alloc.dupe(u8, tail.bytes));

    var back_cursor: u64 = tail.window_start;
    var back_hops: usize = 0;
    while (back_cursor > 0) : (back_hops += 1) {
        try std.testing.expect(back_hops < max_hops);
        const res = try readPage(alloc, home, session_id, monitor_id, .{ .before_offset = back_cursor });
        defer res.deinit(alloc);
        try std.testing.expect(res == .loaded);
        const page = res.loaded;
        try std.testing.expectEqual(@as(u64, expected.len), page.total_bytes);
        try std.testing.expectEqual(back_cursor, page.window_end);
        try std.testing.expect(page.window_start < page.window_end);
        try std.testing.expectEqual(@as(usize, @intCast(page.window_end - page.window_start)), page.bytes.len);
        try std.testing.expect(page.bytes.len <= page_bytes);
        if (check_valid_utf8) try std.testing.expect(std.unicode.utf8ValidateSlice(page.bytes));
        try rev_pages.append(alloc, try alloc.dupe(u8, page.bytes));
        back_cursor = page.window_start;
    }
    try std.testing.expectEqual(@as(u64, 0), back_cursor);

    var backward: std.ArrayList(u8) = .empty;
    defer backward.deinit(alloc);
    var idx = rev_pages.items.len;
    while (idx > 0) {
        idx -= 1;
        try backward.appendSlice(alloc, rev_pages.items[idx]);
    }
    try std.testing.expectEqualSlices(u8, expected, backward.items);
}

test "monitor log: contiguous bidirectional reconstruction over >3 pages of Unicode lines, >2-page line, .log.1 boundary, and partial EOF" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const folder = try folderPath(alloc, home, "sess-recon");
    defer alloc.free(folder);
    try io_mod.makeDirRecursive(folder);

    const cur_path = try filePath(alloc, home, "sess-recon", "mon-1");
    defer alloc.free(cur_path);
    const old_path = try alloc.print("{s}.1", .{cur_path});
    defer alloc.free(old_path);

    // Case 1: >3 pages (~236 KiB) of numbered multi-byte Unicode lines split across .log.1 and .log
    // (including a line split across the .log.1 -> .log boundary and a partial line with no '\n' at EOF).
    var full_unicode: std.ArrayList(u8) = .empty;
    defer full_unicode.deinit(alloc);
    var line_buf: [128]u8 = undefined;
    for (0..5500) |i| {
        const line = try std.mem.print(&line_buf, "u-{d:0>5} café 日本語 𠀋 payload-{d:0>5}\n", .{ i, i });
        try full_unicode.appendSlice(alloc, line);
    }
    try full_unicode.appendSlice(alloc, "eof-partial-no-newline-終");
    try std.testing.expect(full_unicode.items.len > page_bytes * 3);

    // Split inside a line (between UTF-8 codepoints) across .log.1 and .log.
    const split_at: usize = 100_000;
    const split = alignUtf8Start(full_unicode.items, split_at);
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = old_path, .data = full_unicode.items[0..split] });
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = cur_path, .data = full_unicode.items[split..] });
    try expectReconstructBothDirections(alloc, home, "sess-recon", "mon-1", full_unicode.items, true);

    // Case 2: A single Unicode line >2 pages (~150 KiB) spanning .log.1 and .log, surrounded by normal lines and partial EOF.
    var huge_line: std.ArrayList(u8) = .empty;
    defer huge_line.deinit(alloc);
    try huge_line.appendSlice(alloc, "before-huge-line-1\nbefore-huge-line-2\n");
    // 25,000 x "é𠀋" (6 bytes each = 150,000 bytes > 2 * 65,536).
    for (0..25_000) |_| {
        try huge_line.appendSlice(alloc, "é𠀋");
    }
    try huge_line.appendSlice(alloc, "\nafter-huge-1\nafter-huge-partial");
    try std.testing.expect(huge_line.items.len > page_bytes * 2);

    const huge_split = alignUtf8Start(huge_line.items, page_bytes + 12345);
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = old_path, .data = huge_line.items[0..huge_split] });
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = cur_path, .data = huge_line.items[huge_split..] });
    try expectReconstructBothDirections(alloc, home, "sess-recon", "mon-1", huge_line.items, true);
}

test "monitor log: malformed UTF-8 across >2 pages and .log.1 boundary makes strict contiguous progress without loops or dropped bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const folder = try folderPath(alloc, home, "sess-bad");
    defer alloc.free(folder);
    try io_mod.makeDirRecursive(folder);

    const cur_path = try filePath(alloc, home, "sess-bad", "mon-2");
    defer alloc.free(cur_path);
    const old_path = try alloc.print("{s}.1", .{cur_path});
    defer alloc.free(old_path);

    // >2 pages of hostile bytes: long runs of 0x80 continuation bytes, 0xFF, and truncated 4-byte leads with no newlines.
    const total = page_bytes * 2 + 5000;
    const hostile = try alloc.alloc(u8, total);
    defer alloc.free(hostile);
    @memset(hostile, 0x80);
    hostile[0] = 0xF0;
    hostile[page_bytes - 1] = 0xF0;
    hostile[page_bytes] = 0x9F;
    hostile[page_bytes + 1] = 0xFF;
    hostile[total - 2] = 0xE2;
    hostile[total - 1] = 0x82;

    const split = page_bytes + 17;
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = old_path, .data = hostile[0..split] });
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = cur_path, .data = hostile[split..] });
    try expectReconstructBothDirections(alloc, home, "sess-bad", "mon-2", hostile, false);
}
