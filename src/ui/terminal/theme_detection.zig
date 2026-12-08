const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../../core/shared/io.zig");
const terminal_env = @import("../../core/shared/terminal_env.zig");
const themes = @import("../../core/themes/themes.zig");
const shell_runtime = @import("../shell_runtime.zig");
const terminal_sequences = @import("terminal.zig");
const theme_protocol = @import("theme_protocol.zig");
const launch_cursor = shell_runtime.launch_cursor;

pub const Detection = struct {
    light: bool,
    rgb: ?theme_protocol.Rgb,
};

pub const TerminalBackground = theme_protocol.Background;

pub fn explicitThemeOverride() ?bool {
    const value = themes.parseValue(themes.envOverride() orelse return null) orelse return null;
    return switch (value) {
        .light => true,
        .dark => false,
        else => null,
    };
}

/// The terminal's background, from one probe. `launch`, when set, gets every
/// byte the probe reads that is not its reply, in order: the launch cursor
/// query goes out first, so its answer arrives before this reply.
pub fn detectTheme(
    _: std.mem.Allocator,
    terminal_state: *const shell_runtime.TerminalState,
    launch: ?*launch_cursor.LaunchCursor,
) Detection {
    if (explicitThemeOverride()) |light| return .{ .light = light, .rgb = null };
    if (comptime builtin.target.os.tag == .wasi) return .{ .light = false, .rgb = null };

    // One probe derives both light/dark and the RGB used for bar shading.
    if (queryTerminalBackground(terminal_state, launch)) |info| {
        return .{ .light = info.light, .rgb = info.rgb };
    }

    return .{ .light = terminal_env.colorFgBgLightFromEnv() orelse false, .rgb = null };
}

/// Terminals answer queries in order, so the device attributes fence after
/// the background query arrives last. A terminal that ignores the background
/// query then costs one round trip instead of the whole timeout, which stays
/// only for terminals that answer neither.
fn queryTerminalBackground(terminal_state: *const shell_runtime.TerminalState, launch: ?*launch_cursor.LaunchCursor) ?TerminalBackground {
    var stdout_file = std.Io.File.stdout();
    stdout_file.writeStreamingAll(io_mod.getIo(), terminal_sequences.theme_background_query_with_fence) catch return null;
    return readBackgroundReplyUntilDeadline(terminal_state, io_mod.milliTimestamp() + 200, launch);
}

/// Room for the longest background reply plus a full device attributes list.
const read_max_bytes = 192;

comptime {
    std.debug.assert(read_max_bytes <= launch_cursor.max_handed_bytes);
}

fn readBackgroundReplyUntilDeadline(
    terminal_state: *const shell_runtime.TerminalState,
    deadline_ms: i64,
    launch: ?*launch_cursor.LaunchCursor,
) ?TerminalBackground {
    var buf: [read_max_bytes]u8 = undefined;
    const bytes = readBackgroundBytes(terminal_state, deadline_ms, &buf);
    const reply = backgroundReply(bytes);
    if (launch) |owner| {
        const before_fence = bytes[0 .. reply.fence_start orelse bytes.len];
        if (reply.osc) |osc| {
            owner.feedBytes(before_fence[0..osc.start]);
            owner.feedBytes(before_fence[osc.end..]);
        } else {
            owner.feedBytes(before_fence);
        }
    }
    return reply.background;
}

/// What the probe read, up to the fence, the end of `buf`, or the deadline.
fn readBackgroundBytes(terminal_state: *const shell_runtime.TerminalState, deadline_ms: i64, buf: *[read_max_bytes]u8) []const u8 {
    var len: usize = 0;
    while (len < buf.len) {
        // Past the deadline, bytes that already wait are still read: a reply
        // that came in time was only read late. The loop ends when none wait.
        const now_ms = io_mod.milliTimestamp();
        const remaining_ms: i32 = if (now_ms >= deadline_ms) 0 else @intCast(deadline_ms - now_ms);
        const poll = terminal_state.pollInput(remaining_ms) catch break;
        if (poll.closed()) break;
        if (!poll.readable) {
            if (remaining_ms == 0) break;
            continue;
        }

        const n = terminal_state.read(buf[len .. len + 1]) catch break;
        if (n == 0) break;
        len += n;
        if (backgroundReply(buf[0..len]).fence_start != null) break;
    }
    return buf[0..len];
}

const Span = struct { start: usize, end: usize };

/// Where the background reply and the fence sit in what the probe read.
const Reply = struct {
    background: ?TerminalBackground = null,
    /// The background reply, when it came whole before the fence.
    osc: ?Span = null,
    /// Where the fence starts, once it came whole: it ends the bytes.
    fence_start: ?usize = null,
};

fn backgroundReply(bytes: []const u8) Reply {
    const fence_start: ?usize = if (bytes.len > 0 and bytes[bytes.len - 1] == 'c')
        theme_protocol.trailingPrimaryDeviceAttributes(bytes)
    else
        null;
    const before_fence = bytes[0 .. fence_start orelse bytes.len];
    const osc = backgroundReplySpan(before_fence) orelse return .{ .fence_start = fence_start };
    return .{
        .background = theme_protocol.parseOsc11Response(before_fence[osc.start..osc.end]),
        .osc = osc,
        .fence_start = fence_start,
    };
}

/// The first background reply in `bytes`, from its `ESC ] 11 ;` to its BEL or
/// `ESC \`, when it is whole. Bytes may come before it, such as the launch
/// cursor answer or a key.
fn backgroundReplySpan(bytes: []const u8) ?Span {
    const start = std.mem.find(u8, bytes, "\x1b]11;") orelse return null;
    var i = start + "\x1b]11;".len;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] == 0x07) return .{ .start = start, .end = i + 1 };
        if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '\\') return .{ .start = start, .end = i + 2 };
    }
    return null;
}

const FencedReply = union(enum) {
    pending,
    /// The fence arrived; null when no background reply preceded it.
    done: ?TerminalBackground,
};

fn fencedBackgroundReply(bytes: []const u8) FencedReply {
    const reply = backgroundReply(bytes);
    if (reply.fence_start == null) return .pending;
    return .{ .done = reply.background };
}

test "the device attributes fence ends the background probe" {
    const dark = fencedBackgroundReply("\x1b]11;rgb:1c1c/1c1c/1c1c\x1b\\\x1b[?62;22c");
    try std.testing.expect(!dark.done.?.light);
    const light = fencedBackgroundReply("\x1b]11;rgb:ffff/ffff/ffff\x07\x1b[?1;2c");
    try std.testing.expect(light.done.?.light);
    // A terminal without OSC 11 answers only the fence.
    try std.testing.expectEqual(@as(?TerminalBackground, null), fencedBackgroundReply("\x1b[?62;22c").done);
}

test "the background probe keeps reading until the fence completes" {
    // Hex digits end in "c" without a fence.
    try std.testing.expect(fencedBackgroundReply("\x1b]11;rgb:cccc/cccc/cc") == .pending);
    try std.testing.expect(fencedBackgroundReply("\x1b]11;rgb:cccc/cccc/cccc\x1b\\") == .pending);
    try std.testing.expect(fencedBackgroundReply("\x1b]11;rgb:cccc/cccc/cccc\x1b\\\x1b[?62;2") == .pending);
    try std.testing.expect(fencedBackgroundReply("") == .pending);
}

test "the startup background query reads a reply that waited past its deadline" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    const reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22c";
    try std.testing.expectEqual(@as(isize, reply.len), std.c.write(stdin_pipe[1], reply, reply.len));
    const terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };

    const background = readBackgroundReplyUntilDeadline(&terminal, 0, null) orelse return error.TestUnexpectedResult;
    try std.testing.expect(background.light);
}

test "the background probe finds its reply after the launch cursor answer, and hands the other bytes on in order" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    // The launch answer, a key, the background reply, a key, the fence, and a key after it.
    const bytes = "\x1b[2;1R\x1b[2;2Rk\x1b]11;rgb:ffff/ffff/ffff\x1b\\j\x1b[?62;22cz";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
    const terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp());

    const background = readBackgroundReplyUntilDeadline(&terminal, 0, &launch) orelse return error.TestUnexpectedResult;
    try std.testing.expect(background.light);
    try std.testing.expectEqual(@as(u16, 2), launch.position.?.row);
    try std.testing.expectEqualStrings("kj", launch.heldBytes());
    // The probe stopped at the fence.
    var rest: [8]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 1), std.c.read(stdin_pipe[0], &rest, rest.len));
}

test "a background probe that runs out of time hands on every byte it read that is not its reply" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    // A slow terminal: the start of the background reply only.
    const bytes = "\x1b[2;1R\x1b[2;2R\x1b]11;rgb:ff";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
    const terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp());

    try std.testing.expectEqual(@as(?TerminalBackground, null), readBackgroundReplyUntilDeadline(&terminal, 0, &launch));
    try std.testing.expectEqual(@as(u16, 2), launch.position.?.row);
    // The rest of the reply comes later, so the input loop reads it whole.
    try std.testing.expectEqualStrings("\x1b]11;rgb:ff", launch.heldBytes());
}

test "the startup background query ends at its deadline when nothing waits" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    const terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };

    const started = io_mod.milliTimestamp();
    try std.testing.expectEqual(@as(?TerminalBackground, null), readBackgroundReplyUntilDeadline(&terminal, 0, null));
    try std.testing.expect(io_mod.milliTimestamp() - started < 1_000);
}

test "the startup background query reads at most its buffer past its deadline" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    const noise: [300]u8 = @splat('x');
    try std.testing.expectEqual(@as(isize, noise.len), std.c.write(stdin_pipe[1], &noise, noise.len));
    const terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };

    try std.testing.expectEqual(@as(?TerminalBackground, null), readBackgroundReplyUntilDeadline(&terminal, 0, null));
    var left: usize = 0;
    var buf: [256]u8 = undefined;
    while (true) {
        const n = std.c.read(stdin_pipe[0], &buf, buf.len);
        if (n <= 0) break;
        left += @intCast(n);
    }
    try std.testing.expectEqual(@as(usize, noise.len - 192), left);
}

test "queryTerminalBackground keeps waiting across SIGWINCH until reply arrives" {
    if (comptime !shell_runtime.supports_resize_signal) return error.SkipZigTest;

    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(stdin_pipe[0]);
    defer _ = std.c.close(stdin_pipe[1]);

    var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
    terminal.installResizeSignal(shell_runtime.test_winch.handler);
    defer {
        terminal.uninstallResizeSignal();
        for (&terminal.resize_wake_pipe) |*fd| {
            if (fd.* >= 0) {
                _ = std.c.close(fd.*);
                fd.* = -1;
            }
        }
    }

    const Peer = struct {
        fn run(pid: std.c.pid_t, write_fd: std.posix.fd_t, wake_fd: std.posix.fd_t, seen: u32) void {
            const winch = shell_runtime.test_winch;
            _ = std.c.kill(pid, std.posix.SIG.WINCH);
            // The reply goes only after the probe took the wake, so the wake comes first; with no wake the probe reaches its deadline and the test fails.
            if (!winch.awaitHandled(seen, winch.peer_wait_ms)) return;
            if (!winch.awaitWakeDrained(wake_fd, winch.peer_wait_ms)) return;
            const reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22c";
            _ = std.c.write(write_fd, reply.ptr, reply.len);
        }
    };
    const pid = std.c.getpid();
    var thread = try std.Thread.spawn(.{}, Peer.run, .{ pid, stdin_pipe[1], terminal.resize_wake_pipe[0], shell_runtime.test_winch.count() });
    defer thread.join();

    // The old code fails, because it stopped at the wake.
    const bg = readBackgroundReplyUntilDeadline(&terminal, io_mod.milliTimestamp() + shell_runtime.test_winch.poll_timeout_ms, null) orelse return error.TestUnexpectedResult;
    try std.testing.expect(bg.light);
}
