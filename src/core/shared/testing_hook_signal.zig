//! A FIFO that a test's hook writes its pid to. The test waits for that write
//! instead of polling a file. Test-only: no product code reaches it.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const poll_once = @import("poll_once.zig");
const signal_storm = @import("testing_signal_storm.zig");
const testing_pid = @import("testing_pid.zig");

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// How many times `groupGone` asks the kernel while the answer is EPERM. XNU can
/// report EPERM for a short time after a group dies, so the answer settles later.
const settle_max_polls = 600;
/// The pause between two `groupGone` asks, in milliseconds.
const settle_poll_ms = 5;

/// Whether a process group has no members left, by the kernel's answer to signal 0.
/// ProcessNotFound means gone. EPERM is polled again, up to `settle_max_polls`, and
/// a group that still answers so after that is not gone. Any other answer is not gone.
pub fn groupGone(group: std.posix.pid_t) bool {
    if (comptime !builtin.is_test) @compileError("testing_hook_signal is test-only");
    return groupGoneWith(LibcKill, group);
}

const LibcKill = struct {
    fn call(group: std.posix.pid_t) std.posix.KillError!void {
        return std.posix.kill(-group, @fromBackingInt(@intCast(0)));
    }

    fn pause() void {
        io_mod.sleep(settle_poll_ms * std.time.ns_per_ms);
    }
};

fn groupGoneWith(comptime Killer: type, group: std.posix.pid_t) bool {
    // A group of 1 or less names no one group: negated, 1 would ask about every process of the user.
    _ = testing_pid.group(group) catch return false;
    for (0..settle_max_polls) |_| {
        Killer.call(group) catch |err| switch (err) {
            error.ProcessNotFound => return true,
            error.PermissionDenied => {
                Killer.pause();
                continue;
            },
            else => return false,
        };
        return false;
    }
    return false;
}

test "a group that answers EPERM and then ProcessNotFound counts as gone" {
    ScriptedKill.reset(&.{
        .{ .failed = error.PermissionDenied },
        .{ .failed = error.PermissionDenied },
        .{ .failed = error.ProcessNotFound },
    });
    try std.testing.expect(groupGoneWith(ScriptedKill, 7));
    try std.testing.expectEqual(@as(usize, 3), ScriptedKill.calls);
}

test "a group that still accepts signal 0 is not gone and is asked once" {
    ScriptedKill.reset(&.{.alive});
    try std.testing.expect(!groupGoneWith(ScriptedKill, 7));
    try std.testing.expectEqual(@as(usize, 1), ScriptedKill.calls);
}

test "a group that keeps answering EPERM is not gone after the settle bound" {
    ScriptedKill.reset(&.{.{ .failed = error.PermissionDenied }});
    try std.testing.expect(!groupGoneWith(ScriptedKill, 7));
    try std.testing.expectEqual(@as(usize, settle_max_polls), ScriptedKill.calls);
}

test "a group that names no one group is not gone and is never asked" {
    for ([_]std.posix.pid_t{ 1, 0, -1, std.math.minInt(std.posix.pid_t) }) |group| {
        ScriptedKill.reset(&.{.alive});
        try std.testing.expect(!groupGoneWith(ScriptedKill, group));
        try std.testing.expectEqual(@as(usize, 0), ScriptedKill.calls);
    }
}

test "an unexpected kill error is not gone and is not polled again" {
    ScriptedKill.reset(&.{.{ .failed = error.Unexpected }});
    try std.testing.expect(!groupGoneWith(ScriptedKill, 7));
    try std.testing.expectEqual(@as(usize, 1), ScriptedKill.calls);
}

/// A kill that answers each call with the next step of the script, and repeats the
/// last step once the script runs out.
const ScriptedKill = struct {
    const Step = union(enum) {
        alive,
        failed: std.posix.KillError,
    };
    var steps: []const Step = &.{};
    var calls: usize = 0;

    fn reset(script: []const Step) void {
        steps = script;
        calls = 0;
    }

    fn pause() void {}

    fn call(_: std.posix.pid_t) std.posix.KillError!void {
        const step = steps[@min(calls, steps.len - 1)];
        calls += 1;
        return switch (step) {
            .alive => {},
            .failed => |err| err,
        };
    }
};

pub const Signal = struct {
    path: [:0]u8,
    file: std.Io.File,

    /// Makes the FIFO `dir/name` and opens it for reading and writing. That open keeps a writer
    /// reference, so the reader never sees a hang-up before the hook writes. `deinit` frees it.
    pub fn create(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) !Signal {
        if (comptime !builtin.is_test) @compileError("testing_hook_signal is test-only");
        const path = try std.Io.Dir.path.joinZ(alloc, &.{ dir, name });
        errdefer alloc.free(path);
        if (mkfifo(path.ptr, 0o600) != 0) return error.MkfifoFailed;
        const file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{ .mode = .read_write });
        return .{ .path = path, .file = file };
    }

    /// Closes the FIFO and deletes it.
    pub fn deinit(self: *Signal, alloc: std.mem.Allocator) void {
        if (comptime !builtin.is_test) @compileError("testing_hook_signal is test-only");
        const io = io_mod.getIo();
        self.file.close(io);
        // A failed delete leaves the FIFO in the test's tmp dir, which the test removes.
        std.Io.Dir.deleteFileAbsolute(io, self.path) catch {};
        alloc.free(self.path);
    }

    /// Waits up to `limit_ms` for one line the hook wrote, and returns it without its newline.
    /// Returns error.Timeout when no line arrives in time.
    pub fn waitLine(self: *Signal, buf: []u8, limit_ms: u32) ![]const u8 {
        if (comptime !builtin.is_test) @compileError("testing_hook_signal is test-only");
        const io = io_mod.getIo();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + @as(i64, limit_ms);
        var filled: usize = 0;
        while (true) {
            if (std.mem.findScalar(u8, buf[0..filled], '\n')) |end| return buf[0..end];
            if (filled == buf.len) return error.LineTooLong;
            const left = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
            if (left <= 0) return error.Timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = self.file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            switch (try poll_once.pollOnce(&fds, left)) {
                .interrupted => continue,
                .timed_out => return error.Timeout,
                .ready => {},
            }
            const n = try std.posix.read(self.file.handle, buf[filled..]);
            if (n == 0) return error.EndOfStream;
            filled += n;
        }
    }
};

test "a signal returns the line its writer sends, without the newline" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var signal = try Signal.create(alloc, dir, "pid");
    defer signal.deinit(alloc);

    const writer = try std.Io.Dir.openFileAbsolute(io, signal.path, .{ .mode = .write_only });
    defer writer.close(io);
    try writer.writeStreamingAll(io, "4242\n");

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("4242", try signal.waitLine(&buf, 5000));
}

test "a signal with no writer times out" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var signal = try Signal.create(alloc, dir, "pid");
    defer signal.deinit(alloc);

    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.Timeout, signal.waitLine(&buf, 10));
}

test "a signal with no writer keeps its deadline while SIGUSR1 interrupts the wait" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var signal = try Signal.create(alloc, dir, "pid");
    defer signal.deinit(alloc);

    var storm: signal_storm.Storm = .{};
    try storm.start();
    defer storm.stop();
    var buf: [64]u8 = undefined;
    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(error.Timeout, signal.waitLine(&buf, 300));
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    std.testing.expect(elapsed_ms < 1_000) catch |err| {
        std.debug.print("the line wait took {d} ms against its 300 ms deadline\n", .{elapsed_ms});
        return err;
    };
}
