const std = @import("std");
const debug_trace = @import("../core/shared/debug_trace.zig");
const input_loop_guard = @import("../core/shared/input_loop_guard.zig");
const io_mod = @import("../core/shared/io.zig");
const loop_trace = @import("../core/shared/loop_trace.zig");
const record_tape = @import("../core/workspace/record_tape.zig");
const shell_runtime = @import("shell_runtime.zig");

pub const EventLoopCallbacks = struct {
    ctx: *anyopaque,
    collect_facts: *const fn (*anyopaque) anyerror!void,
    next_collected_byte: *const fn (*anyopaque) ?u8,
    handle_byte: *const fn (*anyopaque, u8) anyerror!void,
    /// Optional chunk entry point for a direct terminal read. When set, the
    /// loop passes the whole read slice instead of invoking `handle_byte` once
    /// per byte, and receives the count of bytes consumed before returning (or
    /// before `should_exit` became true).
    handle_bytes: ?*const fn (*anyopaque, []const u8, *const bool) anyerror!usize = null,
    settle_delivery_epoch: *const fn (*anyopaque) anyerror!void,
    commit_frame: *const fn (*anyopaque) anyerror!void,
    poll_timeout_ms: ?*const fn (*anyopaque, i32) i32 = null,
    /// Whether the collected byte just handled ended a delivery, as the end
    /// of a read that leaves nothing waiting does, such as a byte read
    /// during fx's launch; the loop then settles that delivery before the
    /// next byte. Null when no collected byte ends one.
    collected_delivery_ended: ?*const fn (*anyopaque) bool = null,
    /// The terminal to watch for room while it holds back owed bytes, so the
    /// loop wakes to drain them (`transcript_io.owedOutputHandle`); null
    /// while nothing is owed.
    owed_output_handle: ?*const fn (*anyopaque) ?std.posix.fd_t = null,
    /// Optional extra descriptor to watch for readability (such as the
    /// intercom doorbell socket); returns `-1` when inactive.
    extra_read_handle: ?*const fn (*anyopaque) std.posix.fd_t = null,
    /// Returns true once a close signal (`SIGTERM`, `SIGHUP`, outside `SIGINT`)
    /// has claimed the end of fx so the loop exits immediately to run normal
    /// exit presentation before the closer re-raises the signal (RULES A4).
    close_signal_pending: ?*const fn () bool = null,
};

/// Waits for input, room on the terminal while it is owed bytes, and any
/// active extra wake descriptor.
fn pollLoop(terminal: anytype, callbacks: EventLoopCallbacks, timeout_ms: i32) !shell_runtime.PollResult {
    const Terminal = switch (@typeInfo(@TypeOf(terminal))) {
        .pointer => |pointer| pointer.child,
        else => @TypeOf(terminal),
    };
    if (comptime @hasDecl(Terminal, "pollInputOrWritable")) {
        const output: std.posix.fd_t = if (callbacks.owed_output_handle) |handle| handle(callbacks.ctx) orelse -1 else -1;
        const extra_read: std.posix.fd_t = if (callbacks.extra_read_handle) |handle| handle(callbacks.ctx) else -1;
        if (output >= 0 or extra_read >= 0) return terminal.pollInputOrWritable(timeout_ms, output, extra_read);
    }
    return terminal.pollInput(timeout_ms);
}

const max_input_reads_per_fact_collection = 32;
const input_read_buffer_bytes = 4096;

fn attemptFinalFrameCommit(callbacks: EventLoopCallbacks, reason: []const u8) void {
    callbacks.commit_frame(callbacks.ctx) catch |err| debug_trace.logf(
        "event_loop",
        "final_frame_commit_failed reason={s} err={s}",
        .{ reason, @errorName(err) },
    );
}

/// Handles a byte collected before this read, and settles the delivery it
/// ended, if it ended one and fx goes on.
fn handleCollectedByte(callbacks: EventLoopCallbacks, should_exit: *const bool, byte: u8) !void {
    try callbacks.handle_byte(callbacks.ctx, byte);
    if (should_exit.*) return;
    const ended = callbacks.collected_delivery_ended orelse return;
    if (ended(callbacks.ctx)) try callbacks.settle_delivery_epoch(callbacks.ctx);
}

/// Drains every byte currently held in `next_collected_byte` in wire order
/// (settling delivery boundaries and stopping immediately on exit). Called both
/// before entering the direct-read loop and after each direct read completes so
/// bytes captured synchronously during key dispatch (such as a resume cursor
/// query) always precede any unread suffix still queued in the terminal (RULES A4).
fn drainCollectedBytes(
    callbacks: EventLoopCallbacks,
    should_exit: *const bool,
    trace_input: bool,
    handled_input: ?*bool,
) !bool {
    while (callbacks.next_collected_byte(callbacks.ctx)) |byte| {
        if (handled_input) |handled| handled.* = true;
        if (trace_input) {
            loop_trace.noteKey();
            const input = loop_trace.span(.input);
            defer input.end();
            try handleCollectedByte(callbacks, should_exit, byte);
        } else {
            try handleCollectedByte(callbacks, should_exit, byte);
        }
        if (should_exit.*) return true;
    }
    return false;
}

/// Whether the read just taken ended a delivery at the type-ahead's paste
/// end marker: it handed the marker on with nothing else waiting
/// (`TerminalState.takeTypeaheadEnd`), and nothing waits right after it. The
/// delivery ends where a poll finds nothing, as every delivery does; this
/// poll only comes before the read's bytes are handled, not after, so a key
/// typed after raw mode while they are handled is a delivery of its own, and
/// never the paste's suffix, which would drop it. A byte that already waits
/// keeps the paste's suffix protection.
fn typeaheadEndSettles(terminal: anytype) !bool {
    const Terminal = switch (@typeInfo(@TypeOf(terminal))) {
        .pointer => |pointer| pointer.child,
        else => @TypeOf(terminal),
    };
    if (comptime !@hasDecl(Terminal, "takeTypeaheadEnd")) return false;
    if (!terminal.takeTypeaheadEnd()) return false;
    return !(try terminal.pollInput(0)).readable;
}

/// Passes one direct terminal read slice through `handle_bytes` when provided,
/// or byte-by-byte through `handle_byte`. Returns true if `should_exit` was set.
fn handleReadSlice(
    callbacks: EventLoopCallbacks,
    slice: []const u8,
    should_exit: *const bool,
    trace_keys: bool,
) !bool {
    if (callbacks.handle_bytes) |handle_bytes| {
        const consumed = try handle_bytes(callbacks.ctx, slice, should_exit);
        std.debug.assert(consumed <= slice.len and (consumed == slice.len or should_exit.*));
        if (trace_keys) loop_trace.noteKeys(consumed);
        if (should_exit.*) {
            traceReadDropAfterExit(slice.len -| consumed);
            return true;
        }
        return false;
    }
    for (slice, 0..) |byte, index| {
        if (trace_keys) loop_trace.noteKey();
        try callbacks.handle_byte(callbacks.ctx, byte);
        if (should_exit.*) {
            traceReadDropAfterExit(slice.len - index - 1);
            return true;
        }
    }
    return false;
}

/// Once a byte ends fx, the rest of its read is never handled: traces how
/// many, never the bytes.
fn traceReadDropAfterExit(dropped: usize) void {
    if (dropped > 0) debug_trace.logf("input", "event loop input dropped bytes={d} reason=quit", .{dropped});
}

fn commitFrame(callbacks: EventLoopCallbacks) !void {
    const commit = loop_trace.span(.commit);
    defer commit.end();
    try callbacks.commit_frame(callbacks.ctx);
}

const ExitCause = enum {
    requested_exit,
    input_closed,
    close_signal,
};

fn closeSignalPending(callbacks: EventLoopCallbacks) bool {
    const check = callbacks.close_signal_pending orelse return false;
    return check();
}

pub fn pump_ready_input(terminal: anytype, should_exit: *bool, callbacks: EventLoopCallbacks) !?ExitCause {
    // As `run` checks after its facts: an exit a step before the pump asked
    // for, such as a replayed `/exit`, handles no further byte.
    if (should_exit.*) return .requested_exit;
    var buf: [input_read_buffer_bytes]u8 = undefined;
    var handled_input = false;

    if (try drainCollectedBytes(callbacks, should_exit, false, &handled_input)) return .requested_exit;

    var poll_result = try terminal.pollInput(0);
    var input_reads: usize = 0;

    while (poll_result.readable and input_reads < max_input_reads_per_fact_collection) : (input_reads += 1) {
        const read_len = try terminal.read(&buf);
        if (read_len == 0) {
            if (input_reads > 0) attemptFinalFrameCommit(callbacks, "eof");
            return .input_closed;
        }

        handled_input = true;
        const end_settles = try typeaheadEndSettles(terminal);
        record_tape.recordStdin(buf[0..read_len]);
        if (try handleReadSlice(callbacks, buf[0..read_len], should_exit, false)) return .requested_exit;
        if (end_settles) try callbacks.settle_delivery_epoch(callbacks.ctx);
        if (try drainCollectedBytes(callbacks, should_exit, false, &handled_input)) return .requested_exit;
        poll_result = try terminal.pollInput(0);
    }

    if (poll_result.readable) {
        try callbacks.commit_frame(callbacks.ctx);
        return null;
    }
    if (poll_result.closed()) {
        if (input_reads > 0) attemptFinalFrameCommit(callbacks, "hangup");
        return .input_closed;
    }

    if (handled_input) {
        try callbacks.settle_delivery_epoch(callbacks.ctx);
        try callbacks.commit_frame(callbacks.ctx);
    }
    return null;
}

pub fn run(terminal: anytype, should_exit: *bool, poll_timeout_ms: i32, callbacks: EventLoopCallbacks) !ExitCause {
    input_loop_guard.enter();
    defer input_loop_guard.leave();
    var buf: [input_read_buffer_bytes]u8 = undefined;

    while (!should_exit.*) {
        if (closeSignalPending(callbacks)) return .close_signal;
        loop_trace.beginPass();
        defer loop_trace.endPass();

        const collect = loop_trace.span(.collect);
        try callbacks.collect_facts(callbacks.ctx);
        collect.end();
        if (closeSignalPending(callbacks)) return .close_signal;
        if (should_exit.*) return .requested_exit;

        if (try drainCollectedBytes(callbacks, should_exit, true, null)) return .requested_exit;

        const timeout_ms = if (callbacks.poll_timeout_ms) |resolve|
            resolve(callbacks.ctx, poll_timeout_ms)
        else
            poll_timeout_ms;
        const wait = loop_trace.span(.wait);
        var poll_result = try pollLoop(terminal, callbacks, timeout_ms);
        wait.end();
        if (closeSignalPending(callbacks)) return .close_signal;
        var input_reads: usize = 0;
        while (poll_result.readable and input_reads < max_input_reads_per_fact_collection) : (input_reads += 1) {
            const read_len = try terminal.read(&buf);
            if (read_len == 0) {
                if (input_reads > 0) attemptFinalFrameCommit(callbacks, "eof");
                return .input_closed;
            }

            const end_settles = try typeaheadEndSettles(terminal);
            record_tape.recordStdin(buf[0..read_len]);
            {
                const input = loop_trace.span(.input);
                defer input.end();
                if (try handleReadSlice(callbacks, buf[0..read_len], should_exit, true)) return .requested_exit;
            }
            if (end_settles) try callbacks.settle_delivery_epoch(callbacks.ctx);
            if (try drainCollectedBytes(callbacks, should_exit, true, null)) return .requested_exit;
            poll_result = try terminal.pollInput(0);
        }

        if (poll_result.readable) {
            try commitFrame(callbacks);
            continue;
        }
        if (poll_result.closed()) {
            if (input_reads > 0) attemptFinalFrameCommit(callbacks, "hangup");
            return .input_closed;
        }

        const settle = loop_trace.span(.settle);
        try callbacks.settle_delivery_epoch(callbacks.ctx);
        settle.end();
        try commitFrame(callbacks);
    }
    return .requested_exit;
}

test "event loop exposes a post-input commit callback" {
    try std.testing.expect(@hasField(EventLoopCallbacks, "commit_frame"));
    try std.testing.expect(@hasField(EventLoopCallbacks, "settle_delivery_epoch"));
}

const EventLoopTestTrace = struct {
    bytes: [8]u8 = undefined,
    len: usize = 0,
    collected: [2]u8 = undefined,
    collected_len: usize = 0,
    collected_index: usize = 0,
    should_exit: *bool,

    fn append(self: *EventLoopTestTrace, byte: u8) void {
        self.bytes[self.len] = byte;
        self.len += 1;
    }
};

const EventLoopTestTerminal = struct {
    polls: *usize,
    burst_reads: ?*usize = null,
    observed_timeout_ms: ?*i32 = null,

    fn pollInput(self: EventLoopTestTerminal, timeout_ms: i32) !shell_runtime.PollResult {
        self.polls.* += 1;
        if (self.observed_timeout_ms) |observed| {
            if (self.polls.* == 1) observed.* = timeout_ms;
        }
        if (self.burst_reads) |reads| {
            if (reads.* < 2) return .{ .readable = true };
            return if (timeout_ms == 0) .{} else .{ .hung_up = true };
        }
        if (self.polls.* > 1) return .{ .hung_up = true };
        return .{ .readable = true };
    }

    fn read(self: EventLoopTestTerminal, buf: []u8) !usize {
        const bytes = if (self.burst_reads) |reads| blk: {
            const chunk = if (reads.* == 0) "ab" else "de";
            reads.* += 1;
            break :blk chunk;
        } else "ab";
        @memcpy(buf[0..bytes.len], bytes);
        return bytes.len;
    }
};

fn collectEventLoopTestFacts(ctx: *anyopaque) !void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('t');
}

fn noCollectedEventLoopByte(_: *anyopaque) ?u8 {
    return null;
}

fn nextCollectedEventLoopByte(ctx: *anyopaque) ?u8 {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    if (trace.collected_index >= trace.collected_len) return null;
    const byte = trace.collected[trace.collected_index];
    trace.collected_index += 1;
    return byte;
}

fn handleEventLoopTestByte(ctx: *anyopaque, byte: u8) !void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append(byte);
}

fn commitEventLoopTestFrame(ctx: *anyopaque) !void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('c');
    trace.should_exit.* = true;
}

fn commitEventLoopTestFrameWithoutExit(ctx: *anyopaque) !void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('c');
}

fn settleEventLoopTestDeliveryEpoch(ctx: *anyopaque) !void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('s');
}

fn collectAndExitEventLoopTest(ctx: *anyopaque) !void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('t');
    trace.should_exit.* = true;
}

fn handleAndExitEventLoopTestByte(ctx: *anyopaque, byte: u8) !void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append(byte);
    trace.should_exit.* = true;
}

fn rejectUnexpectedEventLoopByte(_: *anyopaque, _: u8) !void {
    return error.UnexpectedByte;
}

fn rejectUnexpectedEventLoopCommit(_: *anyopaque) !void {
    return error.UnexpectedCommit;
}

fn failEventLoopTestCommit(ctx: *anyopaque) !void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append('c');
    return error.FinalCommitFailed;
}

fn useLongerPollTimeout(_: *anyopaque, default_timeout_ms: i32) i32 {
    return default_timeout_ms * 2;
}

/// The delivery trace of `pump_ready_input` over a terminal that hands on a
/// type-ahead paste, then "e": a byte per handled byte, and `|` per settled
/// delivery. `end_is_boundary` says nothing but its text waited when the
/// paste ended; `waits_after_read`, that "e" already waits right after the
/// read that handed the end marker on.
fn typeaheadEndTrace(end_is_boundary: bool, waits_after_read: bool, out: []u8) ![]const u8 {
    const Terminal = struct {
        step: usize = 0,
        polls_after_read: usize = 0,
        end_is_boundary: bool,
        waits_after_read: bool,
        ended: bool = false,

        pub fn pollInput(self: *@This(), _: i32) !shell_runtime.PollResult {
            if (self.step == 1) {
                defer self.polls_after_read += 1;
                // Right after the end marker's read, "e" waits only if it came with it.
                if (self.polls_after_read == 0) return .{ .readable = self.waits_after_read };
            }
            return .{ .readable = self.step < 2 };
        }
        pub fn read(self: *@This(), out_buf: []u8) !usize {
            defer self.step += 1;
            const chunk: []const u8 = switch (self.step) {
                0 => "\x1b[200~ab\x1b[201~",
                1 => "e",
                else => return error.WouldBlock,
            };
            if (self.step == 0) self.ended = self.end_is_boundary;
            @memcpy(out_buf[0..chunk.len], chunk);
            return chunk.len;
        }
        pub fn takeTypeaheadEnd(self: *@This()) bool {
            defer self.ended = false;
            return self.ended;
        }
    };
    const Trace = struct {
        events: []u8,
        len: usize = 0,

        fn append(ctx: *anyopaque, byte: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.events[self.len] = byte;
            self.len += 1;
        }
        fn handle(ctx: *anyopaque, byte: u8) !void {
            append(ctx, byte);
        }
        fn settle(ctx: *anyopaque) !void {
            append(ctx, '|');
        }
        fn commit(_: *anyopaque) !void {}
    };
    var terminal: Terminal = .{ .end_is_boundary = end_is_boundary, .waits_after_read = waits_after_read };
    var trace: Trace = .{ .events = out };
    var should_exit = false;
    _ = try pump_ready_input(&terminal, &should_exit, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = Trace.handle,
        .settle_delivery_epoch = Trace.settle,
        .commit_frame = Trace.commit,
    });
    return out[0..trace.len];
}

test "the event loop settles a delivery at a type-ahead paste end that nothing waits after, so a key that comes while its bytes are handled is a delivery of its own" {
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[200~ab\x1b[201~|e|", try typeaheadEndTrace(true, false, &out));
}

test "a type-ahead paste end that a byte waits after, or that bytes waited after at its end, settles no delivery, so they stay its suffix" {
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[200~ab\x1b[201~e|", try typeaheadEndTrace(true, true, &out));
    try std.testing.expectEqualStrings("\x1b[200~ab\x1b[201~e|", try typeaheadEndTrace(false, true, &out));
}

test "event loop commits once after every byte from the current read" {
    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
    });

    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    try std.testing.expectEqualStrings("tabc", trace.bytes[0..trace.len]);
}

test "event loop batches already readable input before committing a frame" {
    var should_exit = false;
    var polls: usize = 0;
    var reads: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls, .burst_reads = &reads }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
    });

    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqualStrings("tabdesc", trace.bytes[0..trace.len]);
}

test "cooperative input pump renders ready input without collecting facts" {
    var should_exit = false;
    var polls: usize = 0;
    var reads: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try pump_ready_input(EventLoopTestTerminal{
        .polls = &polls,
        .burst_reads = &reads,
    }, &should_exit, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrameWithoutExit,
    });

    try std.testing.expectEqual(@as(?ExitCause, null), exit_cause);
    try std.testing.expect(!should_exit);
    try std.testing.expectEqualStrings("abdesc", trace.bytes[0..trace.len]);
}

test "cooperative input pump is idle when no input is ready" {
    const Terminal = struct {
        fn pollInput(_: @This(), timeout_ms: i32) !shell_runtime.PollResult {
            try std.testing.expectEqual(@as(i32, 0), timeout_ms);
            return .{};
        }

        fn read(_: @This(), _: []u8) !usize {
            return error.UnexpectedRead;
        }
    };

    var should_exit = false;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };
    const exit_cause = try pump_ready_input(Terminal{}, &should_exit, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = rejectUnexpectedEventLoopByte,
        .settle_delivery_epoch = rejectUnexpectedEventLoopCommit,
        .commit_frame = rejectUnexpectedEventLoopCommit,
    });

    try std.testing.expectEqual(@as(?ExitCause, null), exit_cause);
    try std.testing.expect(!should_exit);
    try std.testing.expectEqual(@as(usize, 0), trace.len);
}

test "cooperative input pump handles no byte once an exit was asked" {
    const Terminal = struct {
        fn pollInput(_: @This(), _: i32) !shell_runtime.PollResult {
            return error.UnexpectedPoll;
        }

        fn read(_: @This(), _: []u8) !usize {
            return error.UnexpectedRead;
        }
    };

    var should_exit = true;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };
    trace.collected[0] = 'x';
    trace.collected_len = 1;
    const exit_cause = try pump_ready_input(Terminal{}, &should_exit, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = nextCollectedEventLoopByte,
        .handle_byte = rejectUnexpectedEventLoopByte,
        .settle_delivery_epoch = rejectUnexpectedEventLoopCommit,
        .commit_frame = rejectUnexpectedEventLoopCommit,
    });

    try std.testing.expectEqual(@as(?ExitCause, .requested_exit), exit_cause);
    try std.testing.expectEqual(@as(usize, 0), trace.collected_index);
}

test "event loop settles a facts-only delivery epoch before committing" {
    const Terminal = struct {
        fn pollInput(_: @This(), _: i32) !shell_runtime.PollResult {
            return .{};
        }

        fn read(_: @This(), _: []u8) !usize {
            return error.UnexpectedRead;
        }
    };

    var should_exit = false;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };
    const exit_cause = try run(Terminal{}, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
    });

    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqualStrings("tsc", trace.bytes[0..trace.len]);
}

test "event loop resolves a dynamic poll timeout" {
    var should_exit = false;
    var polls: usize = 0;
    var observed_timeout_ms: i32 = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(EventLoopTestTerminal{
        .polls = &polls,
        .observed_timeout_ms = &observed_timeout_ms,
    }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
        .poll_timeout_ms = useLongerPollTimeout,
    });

    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    try std.testing.expectEqual(@as(i32, 16), observed_timeout_ms);
}

test "event loop dispatches probe-collected input before polled input" {
    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{
        .collected = .{ 'x', 0 },
        .collected_len = 1,
        .should_exit = &should_exit,
    };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = nextCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
    });

    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    try std.testing.expectEqualStrings("txabc", trace.bytes[0..trace.len]);
}

fn firstCollectedByteEndsDelivery(ctx: *anyopaque) bool {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    return trace.collected_index == 1;
}

test "event loop settles a delivery that a collected byte ended before the next byte" {
    var should_exit = false;
    var polls: usize = 0;
    // "x" came in a read of its own, "y" in a later one, as keys read at launch.
    var trace = EventLoopTestTrace{
        .collected = .{ 'x', 'y' },
        .collected_len = 2,
        .should_exit = &should_exit,
    };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = nextCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = commitEventLoopTestFrame,
        .collected_delivery_ended = firstCollectedByteEndsDelivery,
    });

    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    // The delivery settles after "x"; "y" and the bytes read after it are the next one.
    try std.testing.expectEqualStrings("txsyabc", trace.bytes[0..trace.len]);
}

test "event loop stops after fact collection requests exit" {
    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectAndExitEventLoopTest,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = rejectUnexpectedEventLoopByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = rejectUnexpectedEventLoopCommit,
    });

    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqual(@as(usize, 0), polls);
    try std.testing.expectEqualStrings("t", trace.bytes[0..trace.len]);
}

test "event loop skips frame commit after input requests exit" {
    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(
        EventLoopTestTerminal{ .polls = &polls },
        &should_exit,
        8,
        .{
            .ctx = &trace,
            .collect_facts = collectEventLoopTestFacts,
            .next_collected_byte = noCollectedEventLoopByte,
            .handle_byte = handleAndExitEventLoopTestByte,
            .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
            .commit_frame = rejectUnexpectedEventLoopCommit,
        },
    );

    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqualStrings("ta", trace.bytes[0..trace.len]);
}

/// A terminal whose one read is a burst: a key, an Enter that ends fx, and
/// three more keys that fx then never handles.
const ExitBurstTerminal = struct {
    const burst = "a\rxyz";
    const dropped_after_exit = 3;

    reads: *usize,

    fn pollInput(self: ExitBurstTerminal, _: i32) !shell_runtime.PollResult {
        return if (self.reads.* == 0) .{ .readable = true } else .{};
    }

    fn read(self: ExitBurstTerminal, buf: []u8) !usize {
        if (self.reads.* > 0) return error.UnexpectedRead;
        self.reads.* += 1;
        @memcpy(buf[0..burst.len], burst);
        return burst.len;
    }
};

fn exitOnEnterEventLoopTestByte(ctx: *anyopaque, byte: u8) !void {
    const trace: *EventLoopTestTrace = @ptrCast(@alignCast(ctx));
    trace.append(byte);
    if (byte == '\r') trace.should_exit.* = true;
}

/// A test's own trace file for the `input` scope. `read` stops the trace
/// and returns what it wrote, owned by the caller.
const ExitBurstTraceLog = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(alloc: std.mem.Allocator) !ExitBurstTraceLog {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, "input");
        return .{ .tmp = tmp, .path = path };
    }

    fn read(self: *const ExitBurstTraceLog, alloc: std.mem.Allocator) ![]u8 {
        debug_trace.shutdown();
        var file = try std.Io.Dir.openFileAbsolute(std.testing.io, self.path, .{});
        defer file.close(std.testing.io);
        return io_mod.readFileToEnd(alloc, &file, 4096);
    }

    fn deinit(self: *ExitBurstTraceLog, alloc: std.mem.Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

fn expectExitBurstDropTrace(trace_log: *const ExitBurstTraceLog) !void {
    const alloc = std.testing.allocator;
    const trace = try trace_log.read(alloc);
    defer alloc.free(trace);
    var expected_buf: [64]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&expected_buf);
    try expected.print("event loop input dropped bytes={d} reason=quit", .{ExitBurstTerminal.dropped_after_exit});
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, expected.buffered()));
    // A count, never the bytes.
    try std.testing.expect(std.mem.find(u8, trace, "xyz") == null);
}

test "event loop traces how many bytes of a read it drops once a byte ends fx" {
    const alloc = std.testing.allocator;
    var trace_log = try ExitBurstTraceLog.start(alloc);
    defer trace_log.deinit(alloc);

    var should_exit = false;
    var reads: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };
    const exit_cause = try run(ExitBurstTerminal{ .reads = &reads }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = exitOnEnterEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = rejectUnexpectedEventLoopCommit,
    });

    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqualStrings("ta\r", trace.bytes[0..trace.len]);
    try expectExitBurstDropTrace(&trace_log);
}

test "cooperative input pump traces how many bytes of a read it drops once a byte ends fx" {
    const alloc = std.testing.allocator;
    var trace_log = try ExitBurstTraceLog.start(alloc);
    defer trace_log.deinit(alloc);

    var should_exit = false;
    var reads: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };
    const exit_cause = try pump_ready_input(ExitBurstTerminal{ .reads = &reads }, &should_exit, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = exitOnEnterEventLoopTestByte,
        .settle_delivery_epoch = rejectUnexpectedEventLoopCommit,
        .commit_frame = rejectUnexpectedEventLoopCommit,
    });

    try std.testing.expectEqual(@as(?ExitCause, .requested_exit), exit_cause);
    try std.testing.expectEqualStrings("a\r", trace.bytes[0..trace.len]);
    try expectExitBurstDropTrace(&trace_log);
}

const EventLoopClosedTerminal = struct {
    poll_result: shell_runtime.PollResult,

    fn pollInput(self: EventLoopClosedTerminal, _: i32) !shell_runtime.PollResult {
        return self.poll_result;
    }

    fn read(_: EventLoopClosedTerminal, _: []u8) !usize {
        return 0;
    }
};

test "event loop distinguishes requested exit from input closure" {
    var should_exit = false;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };
    const callbacks = EventLoopCallbacks{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = rejectUnexpectedEventLoopByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = rejectUnexpectedEventLoopCommit,
    };

    try std.testing.expectEqual(
        ExitCause.input_closed,
        try run(
            EventLoopClosedTerminal{ .poll_result = .{ .readable = true } },
            &should_exit,
            8,
            callbacks,
        ),
    );
    try std.testing.expect(!should_exit);

    try std.testing.expectEqual(
        ExitCause.input_closed,
        try run(
            EventLoopClosedTerminal{ .poll_result = .{ .hung_up = true } },
            &should_exit,
            8,
            callbacks,
        ),
    );
    try std.testing.expect(!should_exit);
}

test "event loop treats a failed final commit after hangup as a clean close" {
    var should_exit = false;
    var polls: usize = 0;
    var trace = EventLoopTestTrace{ .should_exit = &should_exit };

    const exit_cause = try run(EventLoopTestTerminal{ .polls = &polls }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = collectEventLoopTestFacts,
        .next_collected_byte = noCollectedEventLoopByte,
        .handle_byte = handleEventLoopTestByte,
        .settle_delivery_epoch = settleEventLoopTestDeliveryEpoch,
        .commit_frame = failEventLoopTestCommit,
    });

    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    try std.testing.expect(!should_exit);
    try std.testing.expectEqualStrings("tabc", trace.bytes[0..trace.len]);
}

test "event loop commits a frame before sustained readable input can starve it" {
    const Terminal = struct {
        fn pollInput(_: @This(), _: i32) !shell_runtime.PollResult {
            return .{ .readable = true };
        }

        fn read(_: @This(), buf: []u8) !usize {
            buf[0] = 'x';
            return 1;
        }
    };
    const Trace = struct {
        handled: usize = 0,
        should_exit: *bool,

        fn collect(_: *anyopaque) !void {}
        fn next(_: *anyopaque) ?u8 {
            return null;
        }
        fn handle(ctx: *anyopaque, _: u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.handled += 1;
        }
        fn settle(_: *anyopaque) !void {
            return error.UnexpectedSettlement;
        }
        fn commit(ctx: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.should_exit.* = true;
        }
    };

    var should_exit = false;
    var trace = Trace{ .should_exit = &should_exit };
    const exit_cause = try run(Terminal{}, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = Trace.collect,
        .next_collected_byte = Trace.next,
        .handle_byte = Trace.handle,
        .settle_delivery_epoch = Trace.settle,
        .commit_frame = Trace.commit,
    });
    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqual(max_input_reads_per_fact_collection, trace.handled);
}

test "event loop commits handled input before read EOF" {
    const Terminal = struct {
        reads: *usize,

        fn pollInput(_: @This(), _: i32) !shell_runtime.PollResult {
            return .{ .readable = true };
        }

        fn read(self: @This(), buf: []u8) !usize {
            if (self.reads.* > 0) return 0;
            self.reads.* += 1;
            buf[0] = 'x';
            return 1;
        }
    };
    const Trace = struct {
        commits: usize = 0,

        fn collect(_: *anyopaque) !void {}
        fn next(_: *anyopaque) ?u8 {
            return null;
        }
        fn handle(_: *anyopaque, _: u8) !void {}
        fn settle(_: *anyopaque) !void {
            return error.UnexpectedSettlement;
        }
        fn commit(ctx: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.commits += 1;
            return error.FinalCommitFailed;
        }
    };

    var should_exit = false;
    var reads: usize = 0;
    var trace = Trace{};
    const exit_cause = try run(Terminal{ .reads = &reads }, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = Trace.collect,
        .next_collected_byte = Trace.next,
        .handle_byte = Trace.handle,
        .settle_delivery_epoch = Trace.settle,
        .commit_frame = Trace.commit,
    });
    try std.testing.expectEqual(ExitCause.input_closed, exit_cause);
    try std.testing.expect(!should_exit);
    try std.testing.expectEqual(@as(usize, 1), trace.commits);
}

test "event loop reads up to 4 KiB per terminal read call" {
    const Terminal = struct {
        reads: usize = 0,
        last_len: usize = 0,

        fn pollInput(self: *const @This(), _: i32) !shell_runtime.PollResult {
            return .{ .readable = self.reads == 0 };
        }
        fn read(self: *@This(), out: []u8) !usize {
            self.reads += 1;
            self.last_len = out.len;
            @memset(out, 'a');
            return out.len;
        }
    };
    const Trace = struct {
        handled: usize = 0,
        fn collect(_: *anyopaque) !void {}
        fn next(_: *anyopaque) ?u8 {
            return null;
        }
        fn handle(ctx: *anyopaque, _: u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.handled += 1;
        }
        fn settle(_: *anyopaque) !void {}
        fn commit(_: *anyopaque) !void {}
    };
    var term: Terminal = .{};
    var trace: Trace = .{};
    var should_exit = false;
    _ = try pump_ready_input(&term, &should_exit, .{
        .ctx = &trace,
        .collect_facts = Trace.collect,
        .next_collected_byte = Trace.next,
        .handle_byte = Trace.handle,
        .settle_delivery_epoch = Trace.settle,
        .commit_frame = Trace.commit,
    });
    try std.testing.expectEqual(@as(usize, 1), term.reads);
    try std.testing.expectEqual(@as(usize, 4096), term.last_len);
    try std.testing.expectEqual(@as(usize, 4096), trace.handled);
}

test "event loop drains bytes collected during a direct read before reading the terminal again" {
    const Pipe = struct {
        chunks: []const []const u8,
        index: usize = 0,

        fn pollInput(self: *const @This(), timeout_ms: i32) !shell_runtime.PollResult {
            if (self.index < self.chunks.len) return .{ .readable = true };
            return if (timeout_ms == 0) .{} else .{ .hung_up = true };
        }

        fn read(self: *@This(), out: []u8) !usize {
            if (self.index >= self.chunks.len) return 0;
            const chunk = self.chunks[self.index];
            self.index += 1;
            @memcpy(out[0..chunk.len], chunk);
            return chunk.len;
        }
    };
    const Trace = struct {
        order: [64]u8 = undefined,
        len: usize = 0,
        held: []const u8 = &.{},
        held_idx: usize = 0,
        held_end_settles: bool = false,
        settles: usize = 0,
        exit_on_byte: ?u8 = null,
        should_exit: *bool,

        fn collect(_: *anyopaque) !void {}
        fn next(ctx: *anyopaque) ?u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.held_idx >= self.held.len) return null;
            const b = self.held[self.held_idx];
            self.held_idx += 1;
            return b;
        }
        fn ended(ctx: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.held_end_settles and self.held_idx == self.held.len;
        }
        fn handle(ctx: *anyopaque, byte: u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.order[self.len] = byte;
            self.len += 1;
            if (byte == 26) {
                // Simulate Ctrl+Z resume cursor query buffering the paste opener.
                self.held = "\x1b[200~OPEN";
                self.held_idx = 0;
            }
            if (self.exit_on_byte) |stop_byte| {
                if (byte == stop_byte) self.should_exit.* = true;
            }
        }
        fn settle(ctx: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.settles += 1;
        }
        fn commit(_: *anyopaque) !void {}
    };

    const chunks = [_][]const u8{ "\x1a", "SUFFIX\r\x1b[201~" };
    const want = "\x1a\x1b[200~OPENSUFFIX\r\x1b[201~";

    // Both `run` and `pump_ready_input` must dispatch held opener before suffix.
    for ([_]bool{ false, true }) |use_pump| {
        var term = Pipe{ .chunks = &chunks };
        var should_exit = false;
        var trace = Trace{ .should_exit = &should_exit };
        const callbacks = EventLoopCallbacks{
            .ctx = &trace,
            .collect_facts = Trace.collect,
            .next_collected_byte = Trace.next,
            .handle_byte = Trace.handle,
            .settle_delivery_epoch = Trace.settle,
            .commit_frame = Trace.commit,
            .collected_delivery_ended = Trace.ended,
        };
        if (use_pump) {
            _ = try pump_ready_input(&term, &should_exit, callbacks);
        } else {
            _ = try run(&term, &should_exit, 8, callbacks);
        }
        try std.testing.expectEqualStrings(want, trace.order[0..trace.len]);
    }

    // Delivery boundary and exit checks inside collected bytes are honored too.
    for ([_]bool{ false, true }) |use_pump| {
        var term = Pipe{ .chunks = &chunks };
        var should_exit = false;
        var trace = Trace{ .should_exit = &should_exit, .held_end_settles = true, .exit_on_byte = 'P' };
        const callbacks = EventLoopCallbacks{
            .ctx = &trace,
            .collect_facts = Trace.collect,
            .next_collected_byte = Trace.next,
            .handle_byte = Trace.handle,
            .settle_delivery_epoch = Trace.settle,
            .commit_frame = Trace.commit,
            .collected_delivery_ended = Trace.ended,
        };
        const cause = if (use_pump)
            try pump_ready_input(&term, &should_exit, callbacks)
        else
            try run(&term, &should_exit, 8, callbacks);
        try std.testing.expectEqual(@as(?ExitCause, .requested_exit), cause);
        try std.testing.expectEqualStrings("\x1a\x1b[200~OP", trace.order[0..trace.len]);
        // Suffix was never read after exit during collected-byte drain.
        try std.testing.expectEqual(@as(usize, 1), term.index);
    }
}

test "event loop delivers a direct read slice through handle_bytes once per read and stops on exit" {
    const Pipe = struct {
        chunks: []const []const u8,
        index: usize = 0,
        fn pollInput(self: *@This(), _: i32) !shell_runtime.PollResult {
            return if (self.index < self.chunks.len) .{ .readable = true } else .{ .hung_up = true };
        }
        fn read(self: *@This(), out: []u8) !usize {
            if (self.index >= self.chunks.len) return 0;
            const chunk = self.chunks[self.index];
            self.index += 1;
            @memcpy(out[0..chunk.len], chunk);
            return chunk.len;
        }
    };
    const Trace = struct {
        chunk_calls: usize = 0,
        byte_calls: usize = 0,
        seen: [128]u8 = undefined,
        len: usize = 0,
        exit_on: ?u8 = null,
        should_exit: *bool,
        fn collect(_: *anyopaque) !void {}
        fn next(_: *anyopaque) ?u8 {
            return null;
        }
        fn handleByte(ctx: *anyopaque, _: u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.byte_calls += 1;
        }
        fn handleBytes(ctx: *anyopaque, bytes: []const u8, _: *const bool) !usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.chunk_calls += 1;
            for (bytes, 0..) |byte, index| {
                self.seen[self.len] = byte;
                self.len += 1;
                if (self.exit_on) |needle| if (byte == needle) {
                    self.should_exit.* = true;
                    return index + 1;
                };
            }
            return bytes.len;
        }
        fn settle(_: *anyopaque) !void {}
        fn commit(_: *anyopaque) !void {}
    };
    const chunks = [_][]const u8{ "ABCD", "EFGH" };
    for ([_]bool{ false, true }) |use_pump| {
        var term = Pipe{ .chunks = &chunks };
        var should_exit = false;
        var trace = Trace{ .should_exit = &should_exit };
        const callbacks = EventLoopCallbacks{
            .ctx = &trace,
            .collect_facts = Trace.collect,
            .next_collected_byte = Trace.next,
            .handle_byte = Trace.handleByte,
            .handle_bytes = Trace.handleBytes,
            .settle_delivery_epoch = Trace.settle,
            .commit_frame = Trace.commit,
        };
        const cause = if (use_pump)
            try pump_ready_input(&term, &should_exit, callbacks)
        else
            try run(&term, &should_exit, 8, callbacks);
        try std.testing.expectEqual(@as(?ExitCause, .input_closed), cause);
        try std.testing.expectEqual(@as(usize, 2), trace.chunk_calls);
        try std.testing.expectEqual(@as(usize, 0), trace.byte_calls);
        try std.testing.expectEqualStrings("ABCDEFGH", trace.seen[0..trace.len]);
    }
    for ([_]bool{ false, true }) |use_pump| {
        var term = Pipe{ .chunks = &chunks };
        var should_exit = false;
        var trace = Trace{ .should_exit = &should_exit, .exit_on = 'F' };
        const callbacks = EventLoopCallbacks{
            .ctx = &trace,
            .collect_facts = Trace.collect,
            .next_collected_byte = Trace.next,
            .handle_byte = Trace.handleByte,
            .handle_bytes = Trace.handleBytes,
            .settle_delivery_epoch = Trace.settle,
            .commit_frame = Trace.commit,
        };
        const cause = if (use_pump)
            try pump_ready_input(&term, &should_exit, callbacks)
        else
            try run(&term, &should_exit, 8, callbacks);
        try std.testing.expectEqual(@as(?ExitCause, .requested_exit), cause);
        try std.testing.expectEqual(@as(usize, 2), trace.chunk_calls);
        try std.testing.expectEqualStrings("ABCDEF", trace.seen[0..trace.len]);
    }
}
