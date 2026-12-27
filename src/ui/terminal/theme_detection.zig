const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../../core/shared/io.zig");
const terminal_env = @import("../../core/shared/terminal_env.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const themes = @import("../../core/themes/themes.zig");
const shell_runtime = @import("../shell_runtime.zig");
const ready_read = @import("ready_read.zig");
const terminal_sequences = @import("terminal.zig");
const theme_protocol = @import("theme_protocol.zig");
const launch_cursor = shell_runtime.launch_cursor;

pub const Detection = struct {
    light: bool,
    rgb: ?theme_protocol.Rgb,
    /// Whether the terminal's answer or `COLORFGBG` gave `light`. False for
    /// a pin and for dark guessed when nothing said, which fx keeps from the
    /// programs its agent starts.
    known: bool = false,
};

const LaunchThemeProbe = struct {
    detection: Detection,
    /// Whether startup wrote `theme_background_query_with_fence` for the event
    /// loop's theme monitor to collect asynchronously.
    probe_asked: bool = false,
    /// True when writing `theme_background_query_with_fence` returned an error
    /// so the interactive DA1 ledger must start unknown (fail closed, RULES S1).
    probe_write_uncertain: bool = false,
};

const TerminalBackground = theme_protocol.Background;

pub fn explicitThemeOverride() ?bool {
    const value = themes.parseValue(themes.envOverride() orelse return null) orelse return null;
    return switch (value) {
        .light => true,
        .dark => false,
        else => null,
    };
}

/// Starts background detection for an interactive launch without waiting for
/// any terminal reply (`RULES.md` H3). Writes OSC 11 plus its DA1 fence so
/// `theme_monitor.Monitor` owns the reply asynchronously, and returns the
/// immediate initial theme from `FX_THEME`, `COLORFGBG`, or the dark fallback.
pub fn beginLaunchThemeDetection(terminal_state: *shell_runtime.TerminalState) LaunchThemeProbe {
    if (explicitThemeOverride()) |light| return .{ .detection = .{ .light = light, .rgb = null } };
    if (comptime builtin.target.os.tag == .wasi) return .{ .detection = .{ .light = false, .rgb = null } };
    var probe_asked = false;
    var probe_write_uncertain = false;
    if (terminal_state.requestThemeBackground()) |_| {
        probe_asked = true;
    } else |_| {
        probe_write_uncertain = true;
    }
    if (environmentMode()) |light| {
        return .{
            .detection = .{ .light = light, .rgb = null, .known = true },
            .probe_asked = probe_asked,
            .probe_write_uncertain = probe_write_uncertain,
        };
    }
    return .{
        .detection = .{ .light = false, .rgb = null },
        .probe_asked = probe_asked,
        .probe_write_uncertain = probe_write_uncertain,
    };
}

/// The terminal's background, from one probe. `launch`, when set, gets every
/// byte the probe reads that is not its reply, in order: the launch cursor
/// query goes out first, so its answer arrives before this reply.
pub fn detectTheme(
    _: std.mem.Allocator,
    terminal_state: *shell_runtime.TerminalState,
    launch: ?*launch_cursor.LaunchCursor,
) Detection {
    if (explicitThemeOverride()) |light| return .{ .light = light, .rgb = null };
    if (comptime builtin.target.os.tag == .wasi) return .{ .light = false, .rgb = null };

    // One probe derives both light/dark and the RGB used for bar shading.
    if (queryTerminalBackground(terminal_state, launch)) |info| {
        return .{ .light = info.light, .rgb = info.rgb, .known = true };
    }

    if (environmentMode()) |light| return .{ .light = light, .rgb = null, .known = true };
    // Nothing says, so fx shows dark colors, a guess it keeps to itself.
    return .{ .light = false, .rgb = null };
}

/// The terminal's mode that its environment gives when no probe answers:
/// `COLORFGBG`'s, or null. Startup takes it after its probe (`detectTheme`),
/// and a switch out of a pinned theme when the terminal answers neither its
/// background query nor with a color-scheme report
/// (`app_render_runtime.zig` `watchTerminalMode`).
pub fn environmentMode() ?bool {
    return terminal_env.colorFgBgLightFromEnv();
}

/// Terminals answer queries in order, so the device attributes fence after
/// the background query arrives last. A terminal that ignores the background
/// query then costs one round trip instead of the whole timeout, which stays
/// only for terminals that answer neither.
fn queryTerminalBackground(terminal_state: *shell_runtime.TerminalState, launch: ?*launch_cursor.LaunchCursor) ?TerminalBackground {
    var stdout_file = std.Io.File.stdout();
    stdout_file.writeStreamingAll(io_mod.getIo(), terminal_sequences.theme_background_query_with_fence) catch {
        if (launch) |owner| owner.startup_da1_write_uncertain = true;
        return null;
    };
    return readBackgroundReplyUntilDeadline(terminal_state, io_mod.milliTimestamp() + 200, launch);
}

/// As many bytes as the launch cursor can hold: the probe hands on every
/// byte it read that is not its reply, so a paste that came before the reply
/// leaves the probe its reply and its fence while they fit.
const read_max_bytes = launch_cursor.max_handed_bytes;

/// The longest fence the probe looks for at the end of what it read: room
/// for a full device attributes list.
const max_fence_bytes = 192;

fn readBackgroundReplyUntilDeadline(
    terminal_state: *shell_runtime.TerminalState,
    deadline_ms: i64,
    launch: ?*launch_cursor.LaunchCursor,
) ?TerminalBackground {
    var read: BackgroundBytes = .{};
    readBackgroundBytes(terminal_state, deadline_ms, &read);
    const bytes = read.bytes();
    const reply = backgroundReply(bytes);
    if (launch) |owner| {
        tellLaunchCursor(owner, &read, reply);
        // The probe stopped at its fence or its buffer while bytes waited: the launch cursor holds them now, so the
        // held delivery ends where the terminal has none, not where the probe stopped reading.
        if (read.continues) terminal_state.readLaunchBytesWhileReady(owner);
    }
    return reply.background;
}

/// Tells the launch cursor what the probe read: every byte that is not the
/// reply (`handOn`), then the fence, and the replies that a full buffer left
/// in the terminal. The `launch_terminal_input` fuzz target calls it too, so
/// it reads as the probe does.
fn tellLaunchCursor(owner: *launch_cursor.LaunchCursor, read: *const BackgroundBytes, reply: Reply) void {
    handOn(owner, read, reply);
    // The fence came after every byte handed on, an answer included.
    if (reply.fence_start != null) {
        owner.noteFence();
    } else {
        // The startup DA1 fence query was written, and its reply has not yet
        // arrived; carry it into the interactive DA1 ledger (RULES A4, RULES S1).
        owner.startup_da1_outstanding = true;
    }
    // A full buffer before the fence leaves the fence, and the reply if it has not come, in the terminal.
    if (read.continues and reply.fence_start == null) owner.owed.oweBackground(reply.osc == null);
}

/// What the probe read, and after which bytes the terminal had no byte
/// ready, so a delivery ended (`LaunchCursor.endDelivery`).
const BackgroundBytes = struct {
    buf: [read_max_bytes]u8 = undefined,
    len: usize = 0,
    delivery_ends: std.bit_set.Static(read_max_bytes) = .empty,
    /// The read stopped at the end of `buf` while the terminal had bytes
    /// ready (`LaunchCursor.continuesInTerminal`).
    continues: bool = false,

    fn bytes(self: *const BackgroundBytes) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Gives the launch cursor, in order, every byte read before the fence that
/// is not the background reply, with the end of each delivery. A delivery
/// that ended inside the reply or the fence ends at the byte handed on before
/// it. The reply and the fence end none themselves: a paste can hold bytes
/// that look like them.
fn handOn(owner: *launch_cursor.LaunchCursor, read: *const BackgroundBytes, reply: Reply) void {
    const bytes = read.bytes();
    const handed_end = reply.fence_start orelse bytes.len;
    std.debug.assert(handed_end <= launch_cursor.max_handed_bytes);
    for (bytes, 0..) |byte, index| {
        const in_reply = if (reply.osc) |osc| index >= osc.start and index < osc.end else false;
        if (index < handed_end and !in_reply) owner.feedBytes(&.{byte});
        if (read.delivery_ends.isSet(index)) owner.endDelivery();
    }
    if (read.continues) owner.continuesInTerminal();
}

/// What the probe read, up to the fence, the end of its buffer, or the
/// deadline.
fn readBackgroundBytes(terminal_state: *shell_runtime.TerminalState, deadline_ms: i64, read: *BackgroundBytes) void {
    while (read.len < read.buf.len) {
        // Past the deadline, bytes that already wait are still read: a reply
        // that came in time was only read late. The loop ends when none wait.
        const ready = terminal_state.pollInput(0) catch break;
        if (!ready.readable and !ready.closed() and read.len > 0) read.delivery_ends.set(read.len - 1);
        const now_ms = io_mod.milliTimestamp();
        const remaining_ms: i32 = if (now_ms >= deadline_ms) 0 else @intCast(deadline_ms - now_ms);
        const poll = if (ready.readable or ready.closed()) ready else terminal_state.pollInput(remaining_ms) catch break;
        if (poll.closed()) break;
        if (!poll.readable) {
            if (remaining_ms == 0) break;
            continue;
        }

        const n = switch (ready_read.afterReady(terminal_state.read(read.buf[read.len .. read.len + 1]))) {
            .bytes => |count| count,
            // Past the deadline, nothing waits after all.
            .again => if (remaining_ms == 0) break else continue,
            .ended, .failed => break,
        };
        read.len += n;
        if (terminal_state.takeTypeaheadEnd() and terminal_state.nothingWaits()) read.delivery_ends.set(read.len - 1);
        if (fenceStart(read.bytes()) != null) break;
    }
    // The read stopped at the fence or the end of `buf`, which the bytes decided, not the terminal: bytes still
    // ready may be the rest of this delivery, such as a paste that holds a forged fence.
    if (read.len == 0) return;
    const after = terminal_state.pollInput(0) catch return;
    if (after.readable) read.continues = true else if (!after.closed()) read.delivery_ends.set(read.len - 1);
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

/// Where the fence starts, when `bytes` ends with it whole. Only the last
/// `max_fence_bytes` are searched, so a probe that reads a long paste byte
/// by byte does not search it all again for each byte.
fn fenceStart(bytes: []const u8) ?usize {
    if (bytes.len == 0 or bytes[bytes.len - 1] != 'c') return null;
    const tail_start = bytes.len -| max_fence_bytes;
    const start = theme_protocol.trailingPrimaryDeviceAttributes(bytes[tail_start..]) orelse return null;
    return tail_start + start;
}

fn backgroundReply(bytes: []const u8) Reply {
    const fence_start = fenceStart(bytes);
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
    var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };

    const background = readBackgroundReplyUntilDeadline(&terminal, 0, null) orelse return error.TestUnexpectedResult;
    try std.testing.expect(background.light);
}

test "the background probe waits again when a read after a ready poll would block" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    const reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22c";
    try std.testing.expectEqual(@as(isize, reply.len), std.c.write(stdin_pipe[1], reply, reply.len));
    var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0], .test_would_block_reads = 1 };

    const background = readBackgroundReplyUntilDeadline(&terminal, io_mod.milliTimestamp() + 10_000, null) orelse return error.TestUnexpectedResult;
    try std.testing.expect(background.light);
}

test "the background probe finds its reply after the launch cursor answer, and hands the other bytes on in order, the key after the fence too" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    // The launch answer, a key, the background reply, a key, the fence, and a key after it.
    const bytes = "\x1b[2;1R\x1b[2;2Rk\x1b]11;rgb:ffff/ffff/ffff\x1b\\j\x1b[?62;22cz";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
    var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp());

    const background = readBackgroundReplyUntilDeadline(&terminal, 0, &launch) orelse return error.TestUnexpectedResult;
    try std.testing.expect(background.light);
    try std.testing.expectEqual(@as(u16, 2), launch.position.?.row);
    // The probe stopped at the fence, then held the key that waited after it.
    try std.testing.expectEqualStrings("kjz", launch.heldBytes());
    var rest: [8]u8 = undefined;
    try std.testing.expect(std.c.read(stdin_pipe[0], &rest, rest.len) <= 0);
}

test "a terminal that answers the theme probe but not the cursor query ends the launch wait at the fence" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    // A key, the background reply, and the fence; no cursor answer.
    const bytes = "k\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22c";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
    var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp());

    _ = readBackgroundReplyUntilDeadline(&terminal, io_mod.milliTimestamp() + 10_000, &launch) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!launch.waiting());
    try std.testing.expectEqual(launch_cursor.Miss.fence_first, launch.miss.?);
    try std.testing.expectEqualStrings("k", launch.heldBytes());
}

test "a background probe takes a key that waited as the type-ahead's paste ended into the paste, and its reply and fence out" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    // "ab" waited in the cooked tty when raw mode turned on; "e", the reply, and the fence came right after.
    const bytes = "ab\ne\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22c";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
    var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0], .joins_typeahead_tail = true };
    terminal.typeahead = .start(.{ .canonical = true, .cr_to_nl = true }, 3);
    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp());

    _ = readBackgroundReplyUntilDeadline(&terminal, io_mod.milliTimestamp() + 10_000, &launch) orelse return error.TestUnexpectedResult;
    // "e" joined the paste as text; the reply is the probe's own.
    try std.testing.expectEqualStrings("\x1b[200~ab\ne\x1b[201~", launch.heldBytes());
    var ends: [4]u8 = undefined;
    var ends_len: usize = 0;
    while (launch.takeHeldByte()) |byte| {
        if (launch.takeDeliveryEnd()) {
            ends[ends_len] = byte;
            ends_len += 1;
        }
    }
    try std.testing.expectEqualStrings("~", ends[0..ends_len]);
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
    var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp());

    try std.testing.expectEqual(@as(?TerminalBackground, null), readBackgroundReplyUntilDeadline(&terminal, 0, &launch));
    try std.testing.expectEqual(@as(u16, 2), launch.position.?.row);
    // The rest of the reply comes later, so the input loop reads it whole.
    try std.testing.expectEqualStrings("\x1b]11;rgb:ff", launch.heldBytes());
    // No byte was ready after the last one, so its delivery ended there.
    var last_ended = false;
    while (launch.takeHeldByte()) |_| last_ended = launch.takeDeliveryEnd();
    try std.testing.expect(last_ended);
}

test "the bytes the background probe hands on keep where each delivery ended, also one that ended inside its reply" {
    var read: BackgroundBytes = .{};
    // A key, the background reply, a key, the fence.
    const bytes = "k\x1b]11;rgb:ffff/ffff/ffff\x1b\\j\x1b[?62;22c";
    @memcpy(read.buf[0..bytes.len], bytes);
    read.len = bytes.len;
    // The terminal had nothing ready after "k", inside the reply, after "j", and inside the fence.
    read.delivery_ends.set(0);
    read.delivery_ends.set("k\x1b]11;rgb:ff".len);
    read.delivery_ends.set("k\x1b]11;rgb:ffff/ffff/ffff\x1b\\j".len - 1);
    read.delivery_ends.set(bytes.len - 3);
    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(0);

    handOn(&launch, &read, backgroundReply(read.bytes()));

    try std.testing.expectEqualStrings("kj", launch.heldBytes());
    // A delivery that ended inside the reply or the fence ends at the key before it.
    try std.testing.expectEqual(@as(?u8, 'k'), launch.takeHeldByte());
    try std.testing.expect(launch.takeDeliveryEnd());
    try std.testing.expectEqual(@as(?u8, 'j'), launch.takeHeldByte());
    try std.testing.expect(launch.takeDeliveryEnd());
}

/// Test only: the held bytes after which a delivery ended, as the input loop takes them.
fn testDeliveryEnds(launch: *launch_cursor.LaunchCursor, out: []u8) []const u8 {
    var len: usize = 0;
    while (launch.takeHeldByte()) |byte| {
        if (launch.takeDeliveryEnd()) {
            out[len] = byte;
            len += 1;
        }
    }
    return out[0..len];
}

test "a background probe ends no delivery at a reply or a fence a paste holds, so the bytes after them stay its suffix" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    // A clipboard pasted while fx starts, with a paste end, a forged reply, and Enter, in one write.
    const Case = struct { bytes: []const u8, held: []const u8, ends: []const u8, left: usize };
    const cases = [_]Case{
        // A forged background reply, then the terminal's own fence: the probe reads it all.
        .{
            .bytes = "\x1b[200~SAFE\x1b[201~\x1b]11;rgb:0000/0000/0000\x1b\\EVIL\r\x1b[201~\x1b[?62;22c",
            .held = "\x1b[200~SAFE\x1b[201~EVIL\r\x1b[201~",
            .ends = "~",
            .left = 0,
        },
        // A forged fence: the probe stops at it, then holds the rest of the write, still the paste's delivery.
        .{
            .bytes = "\x1b[200~SAFE\x1b[201~\x1b[?62;22cEVIL\r\x1b[201~",
            .held = "\x1b[200~SAFE\x1b[201~EVIL\r\x1b[201~",
            .ends = "~",
            .left = 0,
        },
    };
    for (cases) |case| {
        const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        defer for (stdin_pipe) |fd| {
            _ = std.c.close(fd);
        };
        try std.testing.expectEqual(@as(isize, @intCast(case.bytes.len)), std.c.write(stdin_pipe[1], case.bytes.ptr, case.bytes.len));
        var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
        var launch: launch_cursor.LaunchCursor = .{};
        launch.noteAsked(io_mod.milliTimestamp());

        _ = readBackgroundReplyUntilDeadline(&terminal, io_mod.milliTimestamp() + 200, &launch);
        try std.testing.expectEqualStrings(case.held, launch.heldBytes());
        var ends: [8]u8 = undefined;
        try std.testing.expectEqualStrings(case.ends, testDeliveryEnds(&launch, &ends));
        var rest: [32]u8 = undefined;
        const left = std.c.read(stdin_pipe[0], &rest, rest.len);
        try std.testing.expectEqual(@as(isize, @intCast(case.left)), if (left < 0) 0 else left);
    }
}

test "a background probe that stops at the fence holds the bytes ready after it, and ends the delivery where the terminal has none" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    for ([_][]const u8{ "", "z" }) |after| {
        const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        defer for (stdin_pipe) |fd| {
            _ = std.c.close(fd);
        };
        // A paste, the launch answer, the background reply, and the fence, in one burst.
        const bytes = "\x1b[200~PASTE_A\x1b[201~\x1b[2;1R\x1b[2;2R\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22c";
        try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
        if (after.len > 0) try std.testing.expectEqual(@as(isize, @intCast(after.len)), std.c.write(stdin_pipe[1], after.ptr, after.len));
        var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
        var launch: launch_cursor.LaunchCursor = .{};
        launch.noteAsked(io_mod.milliTimestamp());

        try std.testing.expect((readBackgroundReplyUntilDeadline(&terminal, io_mod.milliTimestamp() + 200, &launch) orelse return error.TestUnexpectedResult).light);
        // A key that waits after the fence may be the rest of the same write, so it joins the paste's delivery.
        try std.testing.expectEqualStrings(if (after.len == 0) "\x1b[200~PASTE_A\x1b[201~" else "\x1b[200~PASTE_A\x1b[201~z", launch.heldBytes());
        var ends: [8]u8 = undefined;
        try std.testing.expectEqualStrings(if (after.len == 0) "~" else "z", testDeliveryEnds(&launch, &ends));
    }
}

test "a background probe whose buffer fills holds the bytes ready after it, and ends the delivery where the terminal has none" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    for ([_]usize{ read_max_bytes, read_max_bytes + 1 }) |count| {
        const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        defer for (stdin_pipe) |fd| {
            _ = std.c.close(fd);
        };
        const noise: [read_max_bytes + 1]u8 = @splat('x');
        try std.testing.expectEqual(@as(isize, @intCast(count)), std.c.write(stdin_pipe[1], &noise, count));
        var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
        var launch: launch_cursor.LaunchCursor = .{};
        launch.noteAsked(io_mod.milliTimestamp());

        try std.testing.expectEqual(@as(?TerminalBackground, null), readBackgroundReplyUntilDeadline(&terminal, 0, &launch));
        try std.testing.expectEqual(count, launch.heldBytes().len);
        var ends: [8]u8 = undefined;
        try std.testing.expectEqualStrings("x", testDeliveryEnds(&launch, &ends));
    }
}

test "the startup background query ends at its deadline when nothing waits" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };

    const started = io_mod.awakeMilliTimestamp();
    try std.testing.expectEqual(@as(?TerminalBackground, null), readBackgroundReplyUntilDeadline(&terminal, 0, null));
    try std.testing.expect(io_mod.awakeMilliTimestamp() - started < 1_000);
}

test "the startup background query reads at most its buffer past its deadline" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    const noise: [read_max_bytes + 108]u8 = @splat('x');
    try std.testing.expectEqual(@as(isize, noise.len), std.c.write(stdin_pipe[1], &noise, noise.len));
    var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };

    try std.testing.expectEqual(@as(?TerminalBackground, null), readBackgroundReplyUntilDeadline(&terminal, 0, null));
    var left: usize = 0;
    var buf: [256]u8 = undefined;
    while (true) {
        const n = std.c.read(stdin_pipe[0], &buf, buf.len);
        if (n <= 0) break;
        left += @intCast(n);
    }
    try std.testing.expectEqual(@as(usize, 108), left);
}

test "a background probe finds its reply and its fence after a paste that came first, and hands on the paste alone" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    // A paste made while fx starts, longer than a few lines, then the terminal's answers, in one write.
    const paste = "\x1b[200~" ++ text_utils.repeat("p", 600) ++ "\x1b[201~";
    const bytes = paste ++ "\x1b[2;1R\x1b[2;2R\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22c";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
    var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp());

    const background = readBackgroundReplyUntilDeadline(&terminal, io_mod.milliTimestamp() + 200, &launch) orelse return error.TestUnexpectedResult;
    try std.testing.expect(background.light);
    try std.testing.expectEqual(@as(u16, 2), launch.position.?.row);
    // Nothing but the paste is left for the input loop, so no reply follows its end.
    try std.testing.expectEqualStrings(paste, launch.heldBytes());
    try std.testing.expect(!launch.owed.any());
    var ends: [8]u8 = undefined;
    try std.testing.expectEqualStrings("~", testDeliveryEnds(&launch, &ends));
}

test "a background probe whose buffer fills before its fence leaves the terminal owing the fence, and the reply unless it came" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
    for ([_]bool{ false, true }) |reply_first| {
        const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        defer for (stdin_pipe) |fd| {
            _ = std.c.close(fd);
        };
        if (reply_first) try std.testing.expectEqual(@as(isize, reply.len), std.c.write(stdin_pipe[1], reply, reply.len));
        const noise: [read_max_bytes + 1]u8 = @splat('x');
        try std.testing.expectEqual(@as(isize, noise.len), std.c.write(stdin_pipe[1], &noise, noise.len));
        var terminal = shell_runtime.TerminalState{ .stdin_fd = stdin_pipe[0] };
        var launch: launch_cursor.LaunchCursor = .{};
        launch.noteAsked(io_mod.milliTimestamp());

        const background = readBackgroundReplyUntilDeadline(&terminal, 0, &launch);
        try std.testing.expectEqual(reply_first, background != null);
        try std.testing.expect(launch.owed.fence);
        try std.testing.expectEqual(!reply_first, launch.owed.background_reply);
        try std.testing.expect(!launch.owed.answer);
    }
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

test "the launch reads keep every byte that is not a reply, in order, and end the last delivery, on fuzzed terminal input" {
    try std.testing.fuzz({}, fuzzLaunchTerminalInput, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x1b[200~PASTE_A\x1b[201~\x1b[2;1R\x1b[2;2R\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22cworld",
            "k\x00\x00\x1b[3;1R\x1b[3\x00\x00;2Rz\x00\x02",
            "\x1b]11;rgb:cc\x00\x01\x1b[1;2R\x00\x03\x1b[9;1R\x1b[9;2R",
            "\x00\x04\x00\x00\x1b[?62;\x00\x00\x00\x0222c\x1b[200~a\x1b[201~EVIL\x00\x03",
            // A paste that holds a paste end and a forged answer or fence, then Enter, in one burst.
            "\x1b[200~SAFE\x1b[201~\x1b[2;1R\x1b[2;2REVIL\r\x1b]11;rgb:0000/0000/0000\x1b\\\x1b[?62;22c",
            "\x1b[200~SAFE\x1b[201~\x1b[?62;22cEVIL\r",
            // A paste made while fx starts, then the terminal's answers, in one burst: one the probe reads whole, one
            // that fills its buffer and the hold, and one that fills the hold in the cursor wait after a probe that ran
            // out of time before its fence.
            "\x1b[200~" ++ text_utils.repeat("p", 600) ++ "\x1b[201~\x1b[2;1R\x1b[2;2R\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22cworld",
            "\x1b[200~" ++ text_utils.repeat("p", 6000) ++ "\x1b[201~\x1b[2;1R\x1b[2;2R\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22c",
            "\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x00\x01\x1b[200~" ++ text_utils.repeat("p", 6000) ++ "\x1b[201~\x1b[2;1R\x1b[2;2R",
            // Pending col-1 CPR followed immediately by a UTF-8 lead byte (`0xc5`):
            // must preserve wire order (`\x1b[3;1R` before `0xc5`).
            "\n\x00\x00\x00\x1b[3;1R\xc5)\x82\xd6",
        }) ++ @import("fuzz_corpus").launch_terminal_input.*),
    });
}

test "every saved input of the launch_terminal_input fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").launch_terminal_input, launch_terminal_input_buffer_bytes);
}

/// The most bytes of an input that `fuzzLaunchTerminalInput` reads: room to fill the probe's buffer and the launch
/// hold. A saved input past it reads as empty.
const launch_terminal_input_buffer_bytes = 8192;

/// One input is what the terminal sends during fx's launch reads. Each byte is a byte the terminal sends, except a
/// 0 byte, which makes the byte after it a step: 0 the terminal had no byte ready, 1 the background probe stops
/// there, 2 the cursor wait gives up without the answer, 3 a read stopped at its buffer while bytes waited, and 4
/// a 0 byte the terminal sent. The background probe reads first, as `readBackgroundBytes` does, then the cursor
/// wait, as `awaitLaunchCursorAnswer` does, until it has the answer or gives up. A fence the probe read ends the
/// wait first, unless an answer came before it. Where a read stops at a fence, an
/// answer, or a full buffer, the terminal has a byte ready when the input goes on with one. The terminal owes a
/// reply afterwards only where a read stopped at a full buffer or hold while bytes waited (`owed_replies.zig`).
fn fuzzLaunchTerminalInput(_: void, smith: *std.testing.Smith) !void {
    var input: [launch_terminal_input_buffer_bytes]u8 = undefined;
    const len: usize = smith.slice(&input);
    // Whether the terminal ever had no byte ready before the input ends, as at step 0 and at a probe that ran out of
    // time (step 1): without that, no read ended a delivery.
    var idle_free = true;
    var scan: usize = 0;
    while (scan + 1 < len) : (scan += 1) {
        if (input[scan] != 0) continue;
        if (input[scan + 1] % 5 <= 1) idle_free = false;
        scan += 1;
    }
    var sent: [launch_terminal_input_buffer_bytes]u8 = undefined;
    var sent_len: usize = 0;
    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(0);
    var at: usize = 0;

    var read: BackgroundBytes = .{};
    var probe_timed_out = false;
    probe: while (at < len and read.len < read.buf.len) {
        var byte = input[at];
        at += 1;
        if (byte == 0) {
            if (at == len) break;
            const step = input[at] % 5;
            at += 1;
            switch (step) {
                0 => if (read.len > 0) read.delivery_ends.set(read.len - 1),
                1 => {
                    probe_timed_out = true;
                    break :probe;
                },
                else => {},
            }
            if (step != 4) continue;
            byte = 0;
        }
        read.buf[read.len] = byte;
        read.len += 1;
        sent[sent_len] = byte;
        sent_len += 1;
        if (fenceStart(read.bytes()) != null) break;
    }
    // As `readBackgroundBytes` does where it stopped: a probe that ran out of time had no byte ready.
    if (read.len > 0) {
        if (stoppedOnByteReady(&input, at, len) and !probe_timed_out) read.continues = true else read.delivery_ends.set(read.len - 1);
    }
    const reply = backgroundReply(read.bytes());
    tellLaunchCursor(&launch, &read, reply);
    var continues = read.continues;
    // A full buffer before the fence leaves the fence to come.
    const probe_cut = read.continues and reply.fence_start == null;
    if (read.continues) continues = holdWhileReady(&launch, &input, &at, len, &sent, &sent_len);

    const waited = launch.waiting();
    while (at < len and launch.waiting()) {
        var byte = input[at];
        at += 1;
        if (byte == 0) {
            if (at == len) break;
            const step = input[at] % 5;
            at += 1;
            switch (step) {
                0 => launch.endDelivery(),
                2 => launch.giveUp(.no_answer),
                3 => {
                    launch.continuesInTerminal();
                    continues = true;
                },
                else => {},
            }
            if (step != 4) continue;
            byte = 0;
        }
        if (!launch.canTakeByte()) {
            launch.giveUp(.hold_full);
            // This byte waits unread, so the terminal had it ready.
            launch.continuesInTerminal();
            continues = true;
            break;
        }
        launch.feed(byte);
        continues = false;
        sent[sent_len] = byte;
        sent_len += 1;
    }
    // As `awaitLaunchCursorAnswer` does once it read the answer: the answer ends no delivery, the terminal does.
    if (waited and launch.position != null) continues = holdWhileReady(&launch, &input, &at, len, &sent, &sent_len);
    launch.giveUp(.no_answer);

    // The terminal owes the answer only where the cursor wait stopped at a full hold, and the fence only where the
    // probe stopped at a full buffer, both while bytes waited behind them.
    try std.testing.expectEqual(launch.miss == .hold_full, launch.owed.answer);
    try std.testing.expectEqual(probe_cut, launch.owed.fence);
    // The fence ends a wait that no answer before it ended, so the cursor wait reads nothing after it
    // (`tests/tla/flow_ledger/FlowLedger.tla` `WaitEndsAtFence`).
    if (reply.fence_start != null) try std.testing.expect(!waited);
    try std.testing.expectEqual(reply.fence_start != null and launch.position == null, launch.miss == .fence_first);

    // Every held byte is one the terminal sent, in the order it sent them: only replies are left out.
    const held = launch.heldBytes();
    try std.testing.expect(held.len <= sent_len);
    var next: usize = 0;
    for (held) |byte| {
        while (next < sent_len and sent[next] != byte) next += 1;
        if (next == sent_len) return error.TestUnexpectedResult;
        next += 1;
    }
    // Each delivery end is told once, with its byte, and the last held byte ends one unless it goes on in the terminal.
    var taken: usize = 0;
    var ends: usize = 0;
    var last_ended = false;
    while (launch.takeHeldByte()) |_| {
        taken += 1;
        last_ended = launch.takeDeliveryEnd();
        if (last_ended) ends += 1;
        try std.testing.expect(!launch.takeDeliveryEnd());
    }
    try std.testing.expectEqual(held.len, taken);
    if (taken > 0 and !continues) try std.testing.expect(last_ended);
    // Only the terminal ends a delivery, never a reply or a fence: with no byte ever missing, the bytes are one
    // delivery, which only the last held byte may end.
    if (idle_free) try std.testing.expect(ends == 0 or (ends == 1 and last_ended));
}

/// As `shell_runtime.TerminalState.readLaunchBytesWhileReady` does, on a `fuzzLaunchTerminalInput` input from
/// `at`: holds each byte until the terminal has none ready, or the hold fills. Returns whether the last held
/// delivery goes on in the terminal.
fn holdWhileReady(launch: *launch_cursor.LaunchCursor, input: []const u8, at: *usize, len: usize, sent: []u8, sent_len: *usize) bool {
    while (stoppedOnByteReady(input, at.*, len)) {
        if (!launch.canTakeByte()) {
            launch.continuesInTerminal();
            return true;
        }
        // Skip the steps before the byte; a 0 byte the terminal sent is step 4.
        while (input[at.*] == 0 and input[at.* + 1] % 5 != 4) at.* += 2;
        const byte = input[at.*];
        at.* += if (byte == 0) 2 else 1;
        launch.feed(byte);
        sent[sent_len.*] = byte;
        sent_len.* += 1;
    }
    launch.endDelivery();
    return false;
}

/// Whether the terminal has a byte ready at `at` of a `fuzzLaunchTerminalInput` input: one more byte comes before
/// the next step that says none was ready, or the end.
fn stoppedOnByteReady(input: []const u8, at: usize, len: usize) bool {
    var i = at;
    while (i < len) {
        if (input[i] != 0) return true;
        if (i + 1 == len) return false;
        switch (input[i + 1] % 5) {
            0 => return false,
            4 => return true,
            else => i += 2,
        }
    }
    return false;
}
