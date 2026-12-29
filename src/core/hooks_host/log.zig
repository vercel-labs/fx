//! One JSON line for each hook that ran, in `<profile>/logs/hook-runs.jsonl`.
//! The file keeps the old run log's 1 MiB cap and moves aside to
//! `hook-runs.jsonl.1` before the next line past the cap. Each line is one
//! small write and carries only the time, event, hook id, decision, and how
//! long the hook took: never a prompt, command, or answer text.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const folder_trust = @import("../folder_trust/folder_trust.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");

const Allocator = std.mem.Allocator;

pub const max_bytes: u64 = 1024 * 1024;
const current_name = "hook-runs.jsonl";
const old_name = "hook-runs.jsonl.1";
const lock_wait_ms: u32 = 200;

pub const Entry = struct {
    time_ms: i64,
    event: []const u8,
    hook: []const u8,
    decision: []const u8,
    duration_ms: i64,
};

/// `<profile>/logs/hook-runs.jsonl`. The caller frees the result.
pub fn path(alloc: Allocator, home: []const u8) Allocator.Error![]u8 {
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    return std.Io.Dir.path.join(alloc, &.{ dir, current_name });
}

/// `<profile>/logs/hook-runs.jsonl.1`. The caller frees the result.
pub fn oldPath(alloc: Allocator, home: []const u8) Allocator.Error![]u8 {
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    return std.Io.Dir.path.join(alloc, &.{ dir, old_name });
}

/// One compact JSON line ending in a newline. The caller frees the result.
pub fn line(alloc: Allocator, entry: Entry) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    const writer = &out.writer;
    fmt_rt.print(writer, "{{\"time_ms\":{d},\"event\":", .{entry.time_ms}) catch return error.OutOfMemory;
    std.json.Stringify.encodeJsonString(entry.event, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"hook\":") catch return error.OutOfMemory;
    std.json.Stringify.encodeJsonString(entry.hook, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"decision\":") catch return error.OutOfMemory;
    std.json.Stringify.encodeJsonString(entry.decision, .{}, writer) catch return error.OutOfMemory;
    fmt_rt.print(writer, ",\"duration_ms\":{d}}}\n", .{entry.duration_ms}) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Appends one entry with one write. A failed log drops the line and writes
/// one trace line instead; it never fails the hook run.
pub fn append(alloc: Allocator, home: []const u8, entry: Entry) void {
    const text = line(alloc, entry) catch |err| {
        debug_trace.logf("hooks", "dropped hook log line: {t}", .{err});
        return;
    };
    defer alloc.free(text);
    appendText(alloc, home, text) catch |err| {
        debug_trace.logf("hooks", "dropped hook log line: {t}", .{err});
    };
}

fn appendText(alloc: Allocator, home: []const u8, text: []const u8) !void {
    const io = io_mod.getIo();
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    try io_mod.makeDirRecursive(dir);
    const log_path = try std.Io.Dir.path.join(alloc, &.{ dir, current_name });
    defer alloc.free(log_path);
    const lock = try folder_trust.lockWriters(alloc, log_path, lock_wait_ms);
    defer lock.release();
    if (tooLarge(io, log_path)) {
        const old_path = try std.Io.Dir.path.join(alloc, &.{ dir, old_name });
        defer alloc.free(old_path);
        std.Io.Dir.renameAbsolute(log_path, old_path, io) catch {};
    }
    var file = try io_mod.openRegularFileForAppendAbsolute(log_path, .follow);
    defer file.close(io);
    _ = std.c.lseek(file.handle, 0, std.posix.SEEK.END);
    try file.writeStreamingAll(io, text);
}

fn tooLarge(io: std.Io, file_path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, file_path, .{}) catch return false;
    return stat.size > max_bytes;
}

test "a log line has only the five fields and one newline" {
    const alloc = std.testing.allocator;
    const text = try line(alloc, .{
        .time_ms = 1798368948106,
        .event = "PreToolUse",
        .hook = "no-rm",
        .decision = "deny",
        .duration_ms = 12,
    });
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "{\"time_ms\":1798368948106,\"event\":\"PreToolUse\",\"hook\":\"no-rm\",\"decision\":\"deny\",\"duration_ms\":12}\n",
        text,
    );
}

test "append waits for a held lock and writes after it is released" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const home = try alloc.dupe(u8, root);
    defer alloc.free(home);
    const current = try path(alloc, home);
    defer alloc.free(current);
    const held = try folder_trust.lockWriters(alloc, current, 0);
    const Worker = struct {
        alloc: Allocator,
        home: []const u8,
        started: *std.Io.Event,
        fn run(self: @This()) void {
            const io = io_mod.getIo();
            self.started.set(io);
            append(self.alloc, self.home, .{
                .time_ms = 2,
                .event = "PreToolUse",
                .hook = "guard",
                .decision = "allow",
                .duration_ms = 4,
            });
        }
    };
    var started: std.Io.Event = .unset;
    const worker = try std.Thread.spawn(.{}, Worker.run, .{Worker{ .alloc = alloc, .home = home, .started = &started }});
    started.waitUncancelable(io_mod.getIo());
    var pause: std.Io.Event = .unset;
    pause.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(50) } }) catch {};
    held.release();
    worker.join();
    const text = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), current, alloc, .limited(1024));
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "\"event\":\"PreToolUse\"") != null);
}

test "append gives up after the bounded lock wait" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const home = try alloc.dupe(u8, root);
    defer alloc.free(home);
    const current = try path(alloc, home);
    defer alloc.free(current);
    const held = try folder_trust.lockWriters(alloc, current, 0);
    defer held.release();
    const Worker = struct {
        alloc: Allocator,
        home: []const u8,
        started: *std.Io.Event,
        done: *std.Io.Event,
        elapsed: *std.atomic.Value(i64),
        fn run(self: @This()) void {
            const io = io_mod.getIo();
            self.started.set(io);
            const before = io_mod.awakeMilliTimestamp();
            append(self.alloc, self.home, .{
                .time_ms = 3,
                .event = "Stop",
                .hook = "guard",
                .decision = "none",
                .duration_ms = 5,
            });
            self.elapsed.store(io_mod.awakeMilliTimestamp() - before, .release);
            self.done.set(io);
        }
    };
    var started: std.Io.Event = .unset;
    var done: std.Io.Event = .unset;
    var elapsed: std.atomic.Value(i64) = .init(0);
    const worker = try std.Thread.spawn(.{}, Worker.run, .{Worker{
        .alloc = alloc,
        .home = home,
        .started = &started,
        .done = &done,
        .elapsed = &elapsed,
    }});
    started.waitUncancelable(io_mod.getIo());
    done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(2000) } }) catch {};
    try std.testing.expect(done.isSet());
    worker.join();
    const spent = elapsed.load(.acquire);
    try std.testing.expect(spent >= 100);
    try std.testing.expect(spent < 1000);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io_mod.getIo(), current, .{}));
}

test "append writes one JSON line per hook and rotates past the cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const home = try alloc.dupe(u8, root);
    defer alloc.free(home);
    const logs = try profile_paths.logsDir(alloc, home);
    defer alloc.free(logs);
    try tmp.dir.createDirPath(std.testing.io, ".fx/logs");
    const current = try path(alloc, home);
    defer alloc.free(current);
    var file = try std.Io.Dir.cwd().createFile(std.testing.io, current, .{});
    const big = try alloc.alloc(u8, max_bytes + 1);
    defer alloc.free(big);
    @memset(big, 'x');
    try file.writeStreamingAll(std.testing.io, big);
    file.close(std.testing.io);

    append(alloc, home, .{
        .time_ms = 1,
        .event = "Stop",
        .hook = "guard",
        .decision = "none",
        .duration_ms = 3,
    });
    const old_path = try oldPath(alloc, home);
    defer alloc.free(old_path);
    try std.testing.expect(std.Io.Dir.cwd().access(std.testing.io, old_path, .{}) != error.FileNotFound);
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, current, alloc, .limited(1024));
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "{\"time_ms\":1,\"event\":\"Stop\",\"hook\":\"guard\",\"decision\":\"none\",\"duration_ms\":3}\n"));
}
