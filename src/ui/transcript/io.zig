// Host contract:
// - fields: stdout_file, shadow_vt, shadow_vt_alloc, layout,
//   viewport_top_row, installed pre-fx document state
// This module owns the normal frame sink. Exact probes, lifecycle controls,
// titles, crash recovery, and noninteractive output stay with their domain
// owners.

const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const record_tape = @import("../../core/workspace/record_tape.zig");
const types = @import("../../core/shared/types.zig");
const terminal_diff = @import("../render_engine/terminal_diff.zig");
const terminal_hangup = @import("../../core/shared/terminal_hangup.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;

pub fn enableShadowVt(shell: anytype, alloc: Allocator) !void {
    if (shell.shadow_vt != null) return;
    const cols: u16 = if (shell.layout.cols > 0) shell.layout.cols else 80;
    const rows: u16 = if (shell.layout.rows > 0) shell.layout.rows else 24;
    const grid = try alloc.create(vt_emulator.Grid);
    errdefer alloc.destroy(grid);
    grid.* = try vt_emulator.Grid.init(alloc, cols, rows);
    // The render oracle needs committed cells, not deferred sync state.
    grid.defer_sync_updates = false;
    grid.autowrap = false;
    shell.shadow_vt = grid;
    shell.shadow_vt_alloc = alloc;
}

pub fn disableShadowVt(shell: anytype) void {
    if (shell.shadow_vt) |grid| {
        grid.deinit();
        if (shell.shadow_vt_alloc) |alloc| alloc.destroy(grid);
        shell.shadow_vt = null;
        shell.shadow_vt_alloc = null;
    }
}

/// Bytes the terminal must get before any other byte fx writes to it: the
/// rest of a cut frame's cleanup that a busy terminal did not take
/// (`terminal_diff` recoverPartialFrame). New bytes replace old ones, because
/// a cleanup makes an earlier one moot.
pub const OwedBytes = struct {
    /// The rest of a cut character and one cleanup fit.
    pub const capacity = 48;

    buf: [capacity]u8 = undefined,
    len: usize = 0,
    /// The last write stopped because the terminal would block.
    would_block: bool = false,

    /// False when `bytes` do not fit; the bytes owed before stay.
    pub fn replace(self: *OwedBytes, bytes: []const u8) bool {
        if (bytes.len > capacity) return false;
        @memcpy(self.buf[0..bytes.len], bytes);
        self.len = bytes.len;
        return true;
    }

    fn pending(self: *const OwedBytes) []const u8 {
        return self.buf[0..self.len];
    }

    fn consume(self: *OwedBytes, written: usize) void {
        @memmove(self.buf[0 .. self.len - written], self.buf[written..self.len]);
        self.len -= written;
    }
};

/// Writes `bytes` to the terminal, after the bytes it still owes
/// (`OwedBytes`). When those cannot all go out, none of `bytes` does. A write
/// that fails because the terminal hung up reports `error.TerminalHungUp`
/// (`terminal_hangup.terminalGone`), so the frame commit can close fx as a
/// hang-up; every other failure reports its own error.
pub fn writeFrameBytes(shell: anytype, metrics: *Metrics, bytes: []const u8) terminal_diff.FrameSinkWriteResult {
    // One write takes the owed bytes and then `bytes`, in that order, so none
    // of `bytes` goes out while any owed byte has not.
    var accepted_bytes: usize = 0;
    while (true) {
        const owed = owedBytes(shell);
        if (owed.len == 0 and accepted_bytes == bytes.len) break;
        const written = shell.stdout_file.writeStreaming(
            io_mod.getIo(),
            &.{},
            &.{ owed, bytes[accepted_bytes..] },
            1,
        ) catch |err| return notePartialFrame(shell, metrics, bytes[0..accepted_bytes], writeError(shell, err));
        if (written == 0) return notePartialFrame(shell, metrics, bytes[0..accepted_bytes], error.NoProgress);
        const owed_written = @min(written, owed.len);
        if (comptime @hasField(@TypeOf(shell.*), "terminal_owed")) {
            if (owed_written > 0) {
                record_tape.recordStdout(owed[0..owed_written]);
                metrics.ansi_bytes += owed_written;
                shell.terminal_owed.consume(owed_written);
            }
        }
        accepted_bytes += written - owed_written;
    }
    if (comptime @hasField(@TypeOf(shell.*), "terminal_owed")) shell.terminal_owed.would_block = false;
    return recordCompleteFrame(metrics, bytes);
}

/// Records the part of a frame the terminal took, and whether it stopped
/// because the terminal would block (`terminalTakesBytes`).
fn notePartialFrame(shell: anytype, metrics: *Metrics, accepted: []const u8, err: anyerror) terminal_diff.FrameSinkWriteResult {
    if (comptime @hasField(@TypeOf(shell.*), "terminal_owed")) {
        shell.terminal_owed.would_block = err == error.WouldBlock;
    }
    return recordPartialFrame(metrics, accepted, err);
}

fn owedBytes(shell: anytype) []const u8 {
    if (comptime !@hasField(@TypeOf(shell.*), "terminal_owed")) return "";
    return shell.terminal_owed.pending();
}

/// True unless the last write stopped because the terminal would block and
/// a poll that does not wait shows it still would. A terminal that hung up
/// counts as ready, so the next write ends fx as a hang-up does.
pub fn terminalTakesBytes(shell: anytype) bool {
    if (!shell.terminal_owed.would_block) return true;
    if (comptime builtin.target.os.tag == .wasi) return true;
    var fds = [_]std.posix.pollfd{.{ .fd = shell.stdout_file.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return true;
    if (ready == 0) return false;
    shell.terminal_owed.would_block = false;
    return true;
}

fn writeError(shell: anytype, err: anyerror) anyerror {
    return if (terminal_hangup.terminalGone(shell.stdout_file.handle, err)) error.TerminalHungUp else err;
}

/// Keeps `bytes` as owed to the terminal (`OwedBytes`), for a frame sink's
/// `owe_bytes`.
pub fn oweFrameBytes(shell: anytype, bytes: []const u8) bool {
    return shell.terminal_owed.replace(bytes);
}

fn recordPartialFrame(metrics: *Metrics, accepted: []const u8, err: anyerror) terminal_diff.FrameSinkWriteResult {
    record_tape.recordStdout(accepted);
    metrics.ansi_bytes += accepted.len;
    return .{ .partial = .{
        .accepted_bytes = accepted.len,
        .err = err,
    } };
}

fn recordCompleteFrame(metrics: *Metrics, bytes: []const u8) terminal_diff.FrameSinkWriteResult {
    record_tape.recordStdout(bytes);
    metrics.ansi_bytes += bytes.len;
    return .complete;
}

pub fn frameSinkFrom(
    ctx: *anyopaque,
    write_frame: *const fn (*anyopaque, *Metrics, []const u8) terminal_diff.FrameSinkWriteResult,
    owe_bytes: *const fn (*anyopaque, []const u8) bool,
) terminal_diff.FrameSink {
    return .{ .ctx = ctx, .write_frame = write_frame, .owe_bytes = owe_bytes };
}

test "writeFrameBytes writes the frame without feeding shadow" {
    const FakeShell = struct {
        stdout_file: std.Io.File,
        shadow_vt: ?*vt_emulator.Grid = null,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "frame-bytes.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var shadow = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer shadow.deinit();

    var shell = FakeShell{
        .stdout_file = file,
        .shadow_vt = &shadow,
    };
    var metrics: Metrics = .{};

    try std.testing.expect(writeFrameBytes(&shell, &metrics, "abc") == .complete);
    try std.testing.expectEqual(@as(u21, ' '), shadow.cellAt(1, 1).?.codepoint);
    try std.testing.expectEqual(@as(usize, 3), metrics.ansi_bytes);
}

test "standalone presentation bell is written without changing the shadow grid" {
    const FakeShell = struct {
        stdout_file: std.Io.File,
        shadow_vt: ?*vt_emulator.Grid = null,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "bell.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var shadow = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer shadow.deinit();
    var shell = FakeShell{ .stdout_file = file, .shadow_vt = &shadow };
    var metrics: Metrics = .{};

    try std.testing.expect(writeFrameBytes(&shell, &metrics, "\x07") == .complete);
    var bytes: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try file.readPositionalAll(io_mod.getIo(), &bytes, 0));
    try std.testing.expectEqual(@as(u8, 0x07), bytes[0]);
    try std.testing.expectEqual(@as(u21, ' '), shadow.cellAt(1, 1).?.codepoint);
}

test "writeFrameBytes reports a terminal that hung up as a hang-up" {
    const test_pty = @import("../../core/shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const FakeShell = struct { stdout_file: std.Io.File };

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    var shell = FakeShell{ .stdout_file = slave };
    var metrics: Metrics = .{};
    try std.testing.expect(writeFrameBytes(&shell, &metrics, "abc") == .complete);

    // The window closes: its side of the pty goes away.
    master.?.close(io_mod.getIo());
    master = null;
    switch (writeFrameBytes(&shell, &metrics, "abc")) {
        .complete => return error.TestUnexpectedResult,
        .partial => |partial| {
            try std.testing.expectEqual(@as(usize, 0), partial.accepted_bytes);
            try std.testing.expectEqual(error.TerminalHungUp, partial.err);
        },
    }
}

test "bytes the terminal still owes go out before the next write" {
    const FakeShell = struct { stdout_file: std.Io.File, terminal_owed: OwedBytes = .{} };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "owed.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var shell = FakeShell{ .stdout_file = file };
    var metrics: Metrics = .{};
    try std.testing.expect(oweFrameBytes(&shell, "\x18\x1b[0m"));
    try std.testing.expect(writeFrameBytes(&shell, &metrics, "abc") == .complete);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 8), try file.readPositionalAll(io_mod.getIo(), &bytes, 0));
    try std.testing.expectEqualStrings("\x18\x1b[0mabc", &bytes);
    try std.testing.expectEqual(@as(usize, 0), shell.terminal_owed.len);
    try std.testing.expectEqual(@as(usize, 8), metrics.ansi_bytes);
}

test "a frame waits while a busy terminal has not taken the bytes it owes" {
    const FakeShell = struct { stdout_file: std.Io.File, terminal_owed: OwedBytes = .{} };

    const fds = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    const reader: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer reader.close(io_mod.getIo());
    const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = true } };
    defer writer.close(io_mod.getIo());

    // Fill the pipe until the terminal would block.
    var fill: [4096]u8 = @splat('f');
    while (true) {
        _ = writer.writeStreaming(io_mod.getIo(), &.{}, &.{&fill}, 1) catch |err| switch (err) {
            error.WouldBlock => break,
            else => return err,
        };
    }
    var shell = FakeShell{ .stdout_file = writer };
    var metrics: Metrics = .{};
    try std.testing.expect(oweFrameBytes(&shell, "OWED"));
    switch (writeFrameBytes(&shell, &metrics, "frame")) {
        .complete => return error.TestUnexpectedResult,
        .partial => |partial| {
            try std.testing.expectEqual(@as(usize, 0), partial.accepted_bytes);
            try std.testing.expectEqual(error.WouldBlock, partial.err);
        },
    }
    try std.testing.expectEqualStrings("OWED", shell.terminal_owed.pending());
    // No frame is built while the terminal still would block.
    try std.testing.expect(shell.terminal_owed.would_block);
    try std.testing.expect(!terminalTakesBytes(&shell));

    // The terminal reads everything; the owed bytes go out, then the frame.
    var drain: [4096]u8 = undefined;
    while (true) {
        const n = reader.readStreaming(io_mod.getIo(), &.{&drain}) catch |err| switch (err) {
            error.WouldBlock => break,
            else => return err,
        };
        if (n == 0) break;
    }
    try std.testing.expect(terminalTakesBytes(&shell));
    try std.testing.expect(!shell.terminal_owed.would_block);
    try std.testing.expect(writeFrameBytes(&shell, &metrics, "frame") == .complete);
    var got: [9]u8 = undefined;
    const n = try reader.readStreaming(io_mod.getIo(), &.{&got});
    try std.testing.expectEqualStrings("OWEDframe", got[0..n]);
}

test "a terminal that went away while busy counts as ready, so its write ends fx" {
    const FakeShell = struct { stdout_file: std.Io.File, terminal_owed: OwedBytes = .{} };

    const fds = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = true } };
    defer writer.close(io_mod.getIo());
    var shell = FakeShell{ .stdout_file = writer, .terminal_owed = .{ .would_block = true } };
    (std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = true } }).close(io_mod.getIo());
    try std.testing.expect(terminalTakesBytes(&shell));
}

test "writeFrameBytes keeps the error of a write that fails another way" {
    const FakeShell = struct { stdout_file: std.Io.File };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    (try tmp.dir.createFile(std.testing.io, "read-only.log", .{})).close(io_mod.getIo());
    const file = try tmp.dir.openFile(std.testing.io, "read-only.log", .{});
    defer file.close(io_mod.getIo());

    var shell = FakeShell{ .stdout_file = file };
    var metrics: Metrics = .{};
    switch (writeFrameBytes(&shell, &metrics, "abc")) {
        .complete => return error.TestUnexpectedResult,
        .partial => |partial| {
            try std.testing.expectEqual(@as(usize, 0), partial.accepted_bytes);
            try std.testing.expect(partial.err != error.TerminalHungUp);
        },
    }
}

test "enableShadowVt matches fx's no-autowrap terminal mode" {
    const FakeShell = struct {
        layout: types.Layout,
        shadow_vt: ?*vt_emulator.Grid = null,
        shadow_vt_alloc: ?Allocator = null,
    };

    var shell = FakeShell{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 24,
    } };
    defer disableShadowVt(&shell);

    try enableShadowVt(&shell, std.testing.allocator);

    try std.testing.expect(!shell.shadow_vt.?.autowrap);
}
