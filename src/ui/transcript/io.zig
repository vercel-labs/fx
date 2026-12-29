// Host contract:
// - fields: stdout_file, shadow_vt, shadow_vt_alloc, layout,
//   viewport_top_row, installed pre-fx document state
// This module owns the normal frame sink. Exact probes, lifecycle controls,
// titles, crash recovery, and noninteractive output stay with their domain
// owners.

const builtin = @import("builtin");
const poll_once = @import("../../core/shared/poll_once.zig");
const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const loop_trace = @import("../../core/shared/loop_trace.zig");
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
    // The transcript's own bytes can hold a link or a mark flood past the
    // engine's limits, as a terminal shows them, so the shadow drops them.
    grid.over_limit = .drop;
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

/// What a queued write is. An event keeps every copy, in order: a cut
/// frame's cleanup, a bell, a lifecycle control, an OSC 7501 or 7577 report.
/// A state report the terminal needs only the newest copy of replaces an
/// older copy that still waits whole (`OwedBytes.append`): OSC 9;4 progress,
/// which a running turn writes again every few seconds
/// (`terminal_progress.keepalive_interval_ms`), and the terminal title, of
/// which the terminal shows only the newest (`tests/tla/flow_ledger/OwedQueue.tla`
/// ProgressBounded, TitleBounded).
pub const OwedKind = enum { event, terminal_progress, terminal_title };

/// The bytes fx owes the terminal, in the order fx wrote them: only what a
/// busy terminal did not take. The one tty writer (`writeFrameBytes`,
/// `writeControlBytes`) sends them from the front before any new byte and
/// writes new bytes straight to the terminal; only their untaken rest is
/// queued. A byte leaves the queue only by being written, so no byte is ever
/// lost or sent out of order, and the queue drains as soon as the terminal
/// takes bytes, with or without a frame (`drainOwedBytes`;
/// `tests/tla/flow_ledger/OwedQueue.tla` OwedInOrder, OwedDrains).
pub const OwedBytes = struct {
    /// The queue holds the untaken rest of at most one write that started on
    /// an empty queue (a cut frame owes its cleanup instead, at most 48
    /// bytes), then what fx wrote while it waited: one progress report and
    /// one title waiting whole (a title is at most about 200 bytes), and
    /// OSC 7501 and 7577 reports, lifecycle controls, and terminal queries
    /// and modes, which fx writes only when what they report changes, not on
    /// a timer. 16 KiB holds the largest status report (4 KiB) several times.
    /// A control write that would not fit is not written at all, so a long
    /// stall never leaves the terminal inside a sequence and never ends fx;
    /// only a cleanup that does not fit ends fx. Frames, the approval screen
    /// included, never wait in the queue.
    const capacity = 16 * 1024;
    const max_segments = 64;

    const Segment = struct {
        kind: OwedKind,
        len: usize,
        /// Some of its bytes went out: it must finish before anything else.
        started: bool,
    };

    buf: [capacity]u8 = undefined,
    len: usize = 0,
    segments: [max_segments]Segment = undefined,
    segment_count: usize = 0,
    /// A frame write took some but not all of its bytes, and no cleanup is
    /// owed after them yet (`oweCleanup`).
    frame_cut_open: bool = false,
    /// The last write stopped because the terminal would block. Only
    /// `setWouldBlock` changes it, so `noteState` traces every change.
    would_block: bool = false,
    /// What `noteState` last traced, so it traces only a change.
    traced_owed: usize = 0,
    traced_blocked: bool = false,
    /// Unsent tail of the one in-flight frame whose first bytes already went
    /// out on a non-blocking terminal. Always drains before `buf` (control
    /// bytes that arrived after the frame started) and before any later frame.
    frame_buf: ?[]u8 = null,
    frame_alloc: ?Allocator = null,
    frame_offset: usize = 0,
    /// What the terminal holds while `frame_buf` is owed, for a sink that
    /// keeps it (`terminal_diff.FrameSink.hold_screen`): fed each byte of the
    /// tail that goes out, and dropped with the tail. Null while no tail is
    /// owed, and while one is owed that fx could not follow.
    held: ?terminal_diff.HeldScreen = null,

    pub fn initInto(self: *OwedBytes) void {
        const info = @typeInfo(OwedBytes).@"struct";
        inline for (info.field_names, info.field_types, info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "buf") or
                std.mem.eql(u8, field_name, "segments")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
    }

    pub fn deinit(self: *OwedBytes) void {
        const remaining = self.framePending().len;
        if (remaining > 0) {
            debug_trace.logf("terminal", "owed frame bytes dropped bytes={d} reason=deinit", .{remaining});
        }
        if (self.len > 0) {
            debug_trace.logf("terminal", "owed control bytes dropped bytes={d} reason=deinit", .{self.len});
        }
        self.clearFrame();
    }

    /// Drops everything owed, and says so in the trace, for a caller that
    /// gives up on the rest, such as fx ask's end after a Ctrl+C (RULES P2).
    /// Returns whether it dropped any byte: the terminal may then be inside
    /// a sequence that the dropped bytes would have ended.
    pub fn dropAll(self: *OwedBytes, reason: []const u8) bool {
        const remaining = self.framePending().len;
        const dropped = remaining > 0 or self.len > 0;
        if (remaining > 0) debug_trace.logf("terminal", "owed frame bytes dropped bytes={d} reason={s}", .{ remaining, reason });
        if (self.len > 0) debug_trace.logf("terminal", "owed control bytes dropped bytes={d} reason={s}", .{ self.len, reason });
        self.clearFrame();
        self.len = 0;
        self.segment_count = 0;
        self.frame_cut_open = false;
        self.noteState();
        return dropped;
    }

    /// Marks whether the last write stopped because the terminal would
    /// block: the one way `would_block` changes.
    fn setWouldBlock(self: *OwedBytes, blocked: bool) void {
        self.would_block = blocked;
        self.noteState();
    }

    /// Traces what fx owes the terminal and whether it is blocked on it,
    /// each time either changes: a cut frame's tail, a cleanup, a control
    /// report, or a write that took no byte. Every change to the queue, the
    /// frame tail, and `would_block` ends here, so this one line tells a test
    /// whether fx may write to the terminal now
    /// (`tests/e2e/busy-terminal.ts` `owesTerminal`).
    fn noteState(self: *OwedBytes) void {
        const owed = self.totalOwed();
        if (owed == self.traced_owed and self.would_block == self.traced_blocked) return;
        self.traced_owed = owed;
        self.traced_blocked = self.would_block;
        debug_trace.logf("terminal", "terminal_state owed_bytes={d} blocked={s}", .{ owed, if (self.would_block) "true" else "false" });
    }

    fn framePending(self: *const OwedBytes) []const u8 {
        const frame = self.frame_buf orelse return &.{};
        return frame[self.frame_offset..];
    }

    pub fn hasOwedFrame(self: *const OwedBytes) bool {
        return self.framePending().len > 0;
    }

    pub fn hasOwed(self: *const OwedBytes) bool {
        return self.hasOwedFrame() or self.len > 0;
    }

    pub fn totalOwed(self: *const OwedBytes) usize {
        return self.framePending().len + self.len;
    }

    /// Keeps the exact unsent tail of the one in-flight frame whose first
    /// bytes already went out. Precondition: nothing else is owed yet (at most
    /// one frame in flight, and any prior owed bytes drained before this frame
    /// wrote byte 0). Returns false if that does not hold or allocation fails.
    fn oweFrameTail(self: *OwedBytes, alloc: Allocator, bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        if (self.hasOwed()) return false;
        const copy = alloc.dupe(u8, bytes) catch return false;
        self.frame_buf = copy;
        self.frame_alloc = alloc;
        self.frame_offset = 0;
        self.frame_cut_open = false;
        debug_trace.logf("terminal", "frame owed bytes={d}", .{bytes.len});
        self.noteState();
        return true;
    }

    /// Keeps what the terminal holds while the owed frame tail goes out
    /// (`held`). Takes `held`; with no tail owed it is dropped.
    pub fn holdScreen(self: *OwedBytes, held: terminal_diff.HeldScreen) void {
        self.dropHeld();
        var screen = held;
        if (!self.hasOwedFrame()) return screen.deinit();
        self.held = screen;
    }

    /// What the terminal holds while a frame tail is owed, or null.
    pub fn heldScreen(self: *const OwedBytes) ?*const terminal_diff.HeldScreen {
        return if (self.held) |*held| held else null;
    }

    fn dropHeld(self: *OwedBytes) void {
        if (self.held) |*held| held.deinit();
        self.held = null;
    }

    /// Feeds the tail bytes that went out to the held screen, so it stays
    /// what the terminal holds.
    fn feedHeld(self: *OwedBytes, sent: []const u8) void {
        const held = if (self.held) |*value| value else return;
        var stats: vt_emulator.FeedStats = .{};
        held.grid.feedWithStats(sent, &stats) catch |err| {
            debug_trace.logf("terminal", "held screen dropped err={s}: fx cannot follow what the terminal holds", .{@errorName(err)});
            return self.dropHeld();
        };
        held.rest_scrolls -|= stats.scroll_rows;
    }

    fn consumeFrameWithoutNoting(self: *OwedBytes, written: usize) void {
        self.feedHeld(self.framePending()[0..written]);
        self.frame_offset += written;
        if (self.frame_buf) |frame| {
            if (self.frame_offset >= frame.len) self.clearFrameWithoutNoting();
        }
    }

    fn clearFrame(self: *OwedBytes) void {
        self.clearFrameWithoutNoting();
        self.noteState();
    }

    fn clearFrameWithoutNoting(self: *OwedBytes) void {
        self.dropHeld();
        if (self.frame_buf) |frame| {
            if (self.frame_alloc) |alloc| alloc.free(frame);
        }
        self.frame_buf = null;
        self.frame_alloc = null;
        self.frame_offset = 0;
    }

    /// Queues `bytes` after everything owed. A state report first takes the
    /// place of an older copy of its kind that has not started. False when
    /// `bytes` do not fit; the queue is then as it was.
    pub fn append(self: *OwedBytes, kind: OwedKind, bytes: []const u8) bool {
        return self.appendSegment(kind, bytes, false);
    }

    /// Queues the untaken rest of a write whose first bytes went out: it
    /// must finish, so no newer copy takes its place.
    fn appendRest(self: *OwedBytes, kind: OwedKind, rest: []const u8) bool {
        return self.appendSegment(kind, rest, true);
    }

    fn appendSegment(self: *OwedBytes, kind: OwedKind, bytes: []const u8, started: bool) bool {
        if (bytes.len == 0) return true;
        const older = if (kind == .event or started) null else self.waitingCopy(kind);
        const freed = if (older) |index| self.segments[index].len else 0;
        if (bytes.len > capacity - (self.len - freed)) return false;
        if (older == null and self.segment_count == max_segments) return false;
        if (older) |index| self.remove(index);
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
        self.segments[self.segment_count] = .{ .kind = kind, .len = bytes.len, .started = started };
        self.segment_count += 1;
        self.noteState();
        return true;
    }

    /// Queues the cleanup of a cut frame. A cleanup is owed only when some of
    /// a frame went out since the last one: a frame that took none of its
    /// bytes left the terminal as the queue leaves it.
    fn oweCleanup(self: *OwedBytes, bytes: []const u8) bool {
        if (!self.frame_cut_open) return true;
        if (!self.append(.event, bytes)) return false;
        self.frame_cut_open = false;
        return true;
    }

    /// How many copies of `kind` the queue holds.
    pub fn count(self: *const OwedBytes, kind: OwedKind) usize {
        var n: usize = 0;
        for (self.segments[0..self.segment_count]) |segment| {
            if (segment.kind == kind) n += 1;
        }
        return n;
    }

    fn waitingCopy(self: *const OwedBytes, kind: OwedKind) ?usize {
        for (self.segments[0..self.segment_count], 0..) |segment, index| {
            if (segment.kind == kind and !segment.started) return index;
        }
        return null;
    }

    fn remove(self: *OwedBytes, index: usize) void {
        var start: usize = 0;
        for (self.segments[0..index]) |segment| start += segment.len;
        const len = self.segments[index].len;
        @memmove(self.buf[start .. self.len - len], self.buf[start + len .. self.len]);
        self.len -= len;
        @memmove(self.segments[index .. self.segment_count - 1], self.segments[index + 1 .. self.segment_count]);
        self.segment_count -= 1;
    }

    fn pending(self: *const OwedBytes) []const u8 {
        return self.buf[0..self.len];
    }

    fn consumeWithoutNoting(self: *OwedBytes, written: usize) void {
        @memmove(self.buf[0 .. self.len - written], self.buf[written..self.len]);
        self.len -= written;
        var left = written;
        while (left > 0) {
            const head = &self.segments[0];
            if (left < head.len) {
                head.len -= left;
                head.started = true;
                return;
            }
            left -= head.len;
            @memmove(self.segments[0 .. self.segment_count - 1], self.segments[1..self.segment_count]);
            self.segment_count -= 1;
        }
    }
};

/// Writes a frame's `bytes` to the terminal, after the bytes it still owes
/// (`OwedBytes`). When those cannot all go out, none of `bytes` does. A write
/// that fails because the terminal hung up reports `error.TerminalHungUp`
/// (`terminal_hangup.terminalGone`), so the frame commit can close fx as a
/// hang-up; every other failure reports its own error. A frame the terminal
/// took only part of is the frame commit's to recover (`terminal_diff`
/// recoverPartialFrame), which owes its cleanup here (`oweFrameBytes`).
pub fn writeFrameBytes(shell: anytype, metrics: *Metrics, bytes: []const u8) terminal_diff.FrameSinkWriteResult {
    const write = loop_trace.span(.write);
    defer write.end();
    const Shell = @TypeOf(shell.*);
    // One write takes the owed frame tail, then owed control bytes, then
    // `bytes`, in that strict order, so none of `bytes` goes out while any
    // owed byte has not.
    var accepted_bytes: usize = 0;
    var owed_sent_total: usize = 0;
    while (true) {
        const frame_owed = owedFrameBytes(shell);
        const control_owed = owedControlBytes(shell);
        if (frame_owed.len == 0 and control_owed.len == 0 and accepted_bytes == bytes.len) break;
        const rest = bytes[accepted_bytes..];
        const test_tty: ?*TestTty = if (comptime builtin.is_test and @hasField(Shell, "test_tty")) shell.test_tty else null;
        const written = (if (test_tty) |tty|
            tty.write3(frame_owed, control_owed, rest)
        else blk: {
            var vecs: [3][]const u8 = undefined;
            var vec_len: usize = 0;
            if (frame_owed.len > 0) {
                vecs[vec_len] = frame_owed;
                vec_len += 1;
            }
            if (control_owed.len > 0) {
                vecs[vec_len] = control_owed;
                vec_len += 1;
            }
            if (rest.len > 0) {
                vecs[vec_len] = rest;
                vec_len += 1;
            }
            break :blk shell.stdout_file.writeStreaming(io_mod.getIo(), &.{}, vecs[0..vec_len], 1);
        }) catch |err| {
            if (owed_sent_total > 0) logOwedBytesSent(shell, owed_sent_total);
            return notePartialFrame(shell, metrics, bytes[0..accepted_bytes], writeError(shell, err));
        };
        if (written == 0) {
            if (owed_sent_total > 0) logOwedBytesSent(shell, owed_sent_total);
            return notePartialFrame(shell, metrics, bytes[0..accepted_bytes], error.NoProgress);
        }
        var left = written;
        if (comptime @hasField(Shell, "terminal_owed")) {
            const frame_written = @min(left, frame_owed.len);
            if (frame_written > 0) {
                record_tape.recordStdout(frame_owed[0..frame_written]);
                metrics.ansi_bytes += frame_written;
                shell.terminal_owed.consumeFrameWithoutNoting(frame_written);
                owed_sent_total += frame_written;
                left -= frame_written;
            }
            const control_written = @min(left, control_owed.len);
            if (control_written > 0) {
                record_tape.recordStdout(control_owed[0..control_written]);
                metrics.ansi_bytes += control_written;
                shell.terminal_owed.consumeWithoutNoting(control_written);
                owed_sent_total += control_written;
                left -= control_written;
            }
            if (owed_sent_total > 0 and !shell.terminal_owed.hasOwed()) {
                logOwedBytesSent(shell, owed_sent_total);
                owed_sent_total = 0;
                debug_trace.logf("terminal", "owed bytes drained", .{});
                shell.terminal_owed.noteState();
            }
        }
        accepted_bytes += left;
    }
    if (owed_sent_total > 0) logOwedBytesSent(shell, owed_sent_total);
    if (comptime @hasField(Shell, "terminal_owed")) {
        shell.terminal_owed.setWouldBlock(false);
        if (bytes.len > 0) shell.terminal_owed.frame_cut_open = false;
    }
    return recordCompleteFrame(metrics, bytes);
}

fn logOwedBytesSent(shell: anytype, sent: usize) void {
    if (comptime !@hasField(@TypeOf(shell.*), "terminal_owed")) return;
    debug_trace.logf("terminal", "owed bytes sent bytes={d} remaining={d}", .{ sent, shell.terminal_owed.totalOwed() });
}

/// A terminal for tests that takes only `budget` more bytes, as a busy one
/// does, and then refuses with `error.WouldBlock`. What it takes goes to
/// `file`, so a test reads it as the terminal got it.
pub const TestTty = struct {
    file: std.Io.File,
    budget: usize = std.math.maxInt(usize),
    /// Every write fails with this error, as a terminal that went wrong does.
    fail: ?anyerror = null,

    fn write3(self: *TestTty, frame_owed: []const u8, control_owed: []const u8, rest: []const u8) !usize {
        if (self.fail) |err| return err;
        if (self.budget == 0) return error.WouldBlock;
        var left = self.budget;
        const from_frame = @min(left, frame_owed.len);
        left -= from_frame;
        const from_control = @min(left, control_owed.len);
        left -= from_control;
        const from_rest = @min(left, rest.len);
        if (from_frame > 0) try self.file.writeStreamingAll(io_mod.getIo(), frame_owed[0..from_frame]);
        if (from_control > 0) try self.file.writeStreamingAll(io_mod.getIo(), control_owed[0..from_control]);
        if (from_rest > 0) try self.file.writeStreamingAll(io_mod.getIo(), rest[0..from_rest]);
        const total = from_frame + from_control + from_rest;
        self.budget -= total;
        return total;
    }
};

/// What became of a control write (`writeControlBytes`).
pub const ControlWrite = enum {
    /// The terminal took all of it.
    written,
    /// The terminal took part or none of it; the rest goes out, whole and in
    /// order, before any later byte.
    owed,
    /// It does not fit in the queue, so none of it went out; or, for a
    /// sequence longer than the queue, its first bytes went out and CAN ended
    /// it.
    dropped,
};

/// Writes a whole control sequence to the terminal, after the bytes it still
/// owes: straight to the terminal when nothing is owed, and only the rest a
/// busy terminal did not take is queued, so the sequence always reaches the
/// terminal whole and in order and never leaves it inside an OSC that would
/// swallow the next frame. A hang-up or a write error other than a terminal
/// that would block is returned, and nothing of the sequence is queued then.
pub fn writeControlBytes(shell: anytype, metrics: *Metrics, kind: OwedKind, bytes: []const u8) anyerror!ControlWrite {
    // A control write is no frame: it neither opens nor closes a frame cut.
    const cut_open = shell.terminal_owed.frame_cut_open;
    defer shell.terminal_owed.frame_cut_open = cut_open;
    const accepted = switch (writeFrameBytes(shell, metrics, bytes)) {
        .complete => return .written,
        .partial => |partial| if (partial.err != error.WouldBlock) return partial.err else partial.accepted_bytes,
    };
    if (accepted > 0) {
        // The terminal is inside the sequence now: its rest goes first. It
        // fits, since the queue was empty for its first bytes to go out; a
        // sequence longer than the queue gets CAN, which ends it.
        if (shell.terminal_owed.appendRest(kind, bytes[accepted..])) return .owed;
        if (shell.terminal_owed.appendRest(.event, "\x18")) return .dropped;
        return error.TerminalSyncRecoveryFailed;
    }
    return if (shell.terminal_owed.append(kind, bytes)) .owed else .dropped;
}

/// Writes what the terminal is owed, if it takes bytes now: no frame is
/// needed for owed bytes to go out (`tests/tla/flow_ledger/OwedQueue.tla`
/// OwedDrains). Returns `error.TerminalHungUp` when the terminal hung up, so
/// fx closes quietly; other write errors stay traced for the next write.
pub fn drainOwedBytes(shell: anytype, metrics: *Metrics) !void {
    if (!hasOwedBytes(shell) or !terminalTakesBytes(shell)) return;
    switch (writeFrameBytes(shell, metrics, "")) {
        .complete => {},
        .partial => |partial| {
            if (partial.err == error.TerminalHungUp) {
                const dropped = shell.terminal_owed.totalOwed();
                debug_trace.logf(
                    "terminal",
                    "owed bytes dropped: the terminal hung up owed={d}",
                    .{dropped},
                );
                shell.terminal_owed.clearFrame();
                return error.TerminalHungUp;
            }
            if (partial.err != error.WouldBlock) debug_trace.logf(
                "terminal",
                "owed bytes drain failed owed={d} err={s}",
                .{ shell.terminal_owed.totalOwed(), @errorName(partial.err) },
            );
        },
    }
}

pub fn totalOwedBytes(shell: anytype) usize {
    if (comptime !@hasField(@TypeOf(shell.*), "terminal_owed")) return 0;
    return shell.terminal_owed.totalOwed();
}

fn logOwedBytesDropped(shell: anytype, reason: []const u8) void {
    const owed = totalOwedBytes(shell);
    if (owed == 0) return;
    debug_trace.logf("terminal", "owed bytes dropped: {s} owed={d}", .{ reason, owed });
}

/// Drains any bytes owed to the terminal (or clears a transient `would_block`
/// state) by polling for `POLLOUT` until `deadline_ms` on `now_ms_fn`.
/// Returns `true` once the terminal can accept the next frame, or `false` if
/// the terminal hung up, failed, or stayed full past `deadline_ms` (RULES P2).
pub fn drainOwedBytesUntilWithClock(
    shell: anytype,
    metrics: *Metrics,
    deadline_ms: i64,
    now_ms_fn: *const fn () i64,
) bool {
    while (hasOwedBytes(shell) or owedOutputHandle(shell) != null) {
        const remaining_ms = deadline_ms - now_ms_fn();
        if (remaining_ms <= 0) {
            logOwedBytesDropped(shell, "deadline");
            return false;
        }
        if (comptime builtin.target.os.tag == .wasi) {
            drainOwedBytes(shell, metrics) catch {
                logOwedBytesDropped(shell, "wasi_drain_error");
                return false;
            };
            if (hasOwedBytes(shell) or owedOutputHandle(shell) != null) {
                logOwedBytesDropped(shell, "wasi_blocked");
                return false;
            }
            return true;
        }
        if (owedOutputHandle(shell)) |fd| {
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
            const wait_ms: i32 = @intCast(@min(remaining_ms, std.math.maxInt(i32)));
            const outcome = poll_once.pollOnce(&fds, wait_ms) catch {
                logOwedBytesDropped(shell, "poll_error");
                return false;
            };
            switch (outcome) {
                .timed_out => {
                    logOwedBytesDropped(shell, "timed_out");
                    return false;
                },
                .interrupted => continue,
                .ready => {
                    if (fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
                        logOwedBytesDropped(shell, "poll_hup_err");
                        return false;
                    }
                    if (fds[0].revents & std.posix.POLL.OUT == 0) continue;
                },
            }
            if (comptime @hasField(@TypeOf(shell.*), "terminal_owed")) {
                shell.terminal_owed.setWouldBlock(false);
            }
        }
        if (hasOwedBytes(shell)) {
            drainOwedBytes(shell, metrics) catch {
                logOwedBytesDropped(shell, "drain_error");
                return false;
            };
        }
        // Avoid spinning when a test stub owes bytes without a pollable fd.
        if (hasOwedBytes(shell) and owedOutputHandle(shell) == null) {
            logOwedBytesDropped(shell, "no_pollable_fd");
            return false;
        }
    }
    return true;
}

/// Whether a frame may go out now: the one rule the TUI and fx ask both
/// follow before they plan a frame. What fx owes goes out first, if the
/// terminal takes bytes (`drainOwedBytes`). While a frame's tail is still
/// owed, or the terminal still would block, no new frame goes out: the
/// request stays, and its changes go into the next frame once the terminal
/// took the bytes, so at most one frame is in flight
/// (`tests/tla/flow_ledger/OwedQueue.tla` OwedDrains). Returns
/// `error.TerminalHungUp` when the terminal hung up.
pub fn frameMayGoOut(shell: anytype, metrics: *Metrics) !bool {
    try drainOwedBytes(shell, metrics);
    if (hasOwedFrameBytes(shell)) return false;
    return terminalTakesBytes(shell);
}

/// Whether the terminal takes at least one byte now, by a poll that does not
/// wait. A terminal that takes none is marked blocked, so whoever waits for
/// it watches it for room (`owedOutputHandle`). fx ask asks before each
/// frame: a frame the terminal takes in part owes its tail and stays in
/// order, but one it refuses whole leaves the transcript to recover, which
/// paints the live view before the rows above it.
pub fn terminalHasRoom(shell: anytype) bool {
    if (comptime builtin.target.os.tag == .wasi) return true;
    var fds = [_]std.posix.pollfd{.{ .fd = shell.stdout_file.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return true;
    if (ready > 0) return true;
    shell.terminal_owed.setWouldBlock(true);
    return false;
}

/// Non-mutating readiness check for optional terminal probes (`RULES.md` H3):
/// returns false when bytes are already owed, output is blocked, or a
/// non-blocking stdout fd would block right now, without mutating
/// `terminal_owed.would_block` so the frame write path itself observes and
/// traces `WouldBlock`.
pub fn terminalOutputReadyForProbe(shell: anytype) bool {
    if (hasOwedBytes(shell) or owedOutputHandle(shell) != null) return false;
    if (comptime builtin.target.os.tag == .wasi) return true;
    var fds = [_]std.posix.pollfd{.{
        .fd = shell.stdout_file.handle,
        .events = std.posix.POLL.OUT,
        .revents = 0,
    }};
    const ready = std.posix.poll(&fds, 0) catch return true;
    // Match `terminalHasRoom`: on macOS `poll(2)` on `/dev/null` returns
    // `ready == 1` with `POLLNVAL` rather than `POLL.OUT`, whereas a full
    // non-blocking pipe or stopped PTY returns `ready == 0`.
    return ready > 0;
}

/// The terminal to watch for room while a busy one holds back owed bytes or a
/// blocked frame, so the loop wakes on POLLOUT; null otherwise, so an idle
/// loop never polls a terminal that is always writable.
pub fn owedOutputHandle(shell: anytype) ?std.posix.fd_t {
    if (!shell.terminal_owed.would_block) return null;
    const pending_render = if (comptime @hasField(@TypeOf(shell.*), "render_requests"))
        shell.render_requests.hasPending()
    else
        false;
    if (!shell.terminal_owed.hasOwed() and !pending_render) return null;
    return shell.stdout_file.handle;
}

/// What ended a wait for room (`waitForRoom`).
const Room = enum {
    /// The terminal takes bytes again.
    room,
    /// `wake` became readable: whoever waits decides why.
    woken,
    /// The terminal hung up or went bad.
    hung_up,
};

/// Waits until `output`, a busy terminal that `owedOutputHandle` names, has
/// room again, or until `wake` becomes readable. A front end without a loop
/// of its own, such as fx ask, waits here; the TUI's loop waits for room and
/// for keys together (`shell_runtime.TerminalState.pollInputOrWritable`).
/// A signal that interrupts the poll does not end the wait: one that must,
/// such as a Ctrl+C, writes to `wake`.
pub fn waitForRoom(output: std.posix.fd_t, wake: std.posix.fd_t) Room {
    while (true) {
        var fds = [_]std.posix.pollfd{
            .{ .fd = output, .events = std.posix.POLL.OUT, .revents = 0 },
            // poll skips a negative descriptor.
            .{ .fd = wake, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const outcome = poll_once.pollOnce(&fds, std.math.maxInt(i32)) catch |err| {
            debug_trace.logf("terminal", "wait for room failed err={s}", .{@errorName(err)});
            return .hung_up;
        };
        if (outcome != .ready) continue;
        if (wake >= 0 and fds[1].revents != 0) return .woken;
        if (fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) return .hung_up;
        if (fds[0].revents & std.posix.POLL.OUT != 0) return .room;
    }
}

/// Records the part of a frame the terminal took, and whether it stopped
/// because the terminal would block (`terminalTakesBytes`).
fn notePartialFrame(shell: anytype, metrics: *Metrics, accepted: []const u8, err: anyerror) terminal_diff.FrameSinkWriteResult {
    if (comptime @hasField(@TypeOf(shell.*), "terminal_owed")) {
        shell.terminal_owed.setWouldBlock(err == error.WouldBlock);
        // Some of a frame went out: it needs its cleanup unless its tail is owed.
        if (accepted.len > 0) shell.terminal_owed.frame_cut_open = true;
    }
    return recordPartialFrame(metrics, accepted, err);
}

fn owedFrameBytes(shell: anytype) []const u8 {
    if (comptime !@hasField(@TypeOf(shell.*), "terminal_owed")) return "";
    return shell.terminal_owed.framePending();
}

fn owedControlBytes(shell: anytype) []const u8 {
    if (comptime !@hasField(@TypeOf(shell.*), "terminal_owed")) return "";
    return shell.terminal_owed.pending();
}

pub fn hasOwedBytes(shell: anytype) bool {
    if (comptime !@hasField(@TypeOf(shell.*), "terminal_owed")) return false;
    return shell.terminal_owed.hasOwed();
}

pub fn hasOwedFrameBytes(shell: anytype) bool {
    if (comptime !@hasField(@TypeOf(shell.*), "terminal_owed")) return false;
    return shell.terminal_owed.hasOwedFrame();
}

/// Owes the unsent tail of the one in-flight frame to the terminal
/// (`OwedBytes.oweFrameTail`), for a frame sink's `owe_frame_bytes`.
pub fn oweFrameTail(shell: anytype, alloc: Allocator, bytes: []const u8) bool {
    return shell.terminal_owed.oweFrameTail(alloc, bytes);
}

/// True unless the last write stopped because the terminal would block and
/// a poll that does not wait shows it still would. A terminal that hung up
/// counts as ready, so the next write ends fx as a hang-up does.
fn terminalTakesBytes(shell: anytype) bool {
    if (!shell.terminal_owed.would_block) return true;
    if (comptime builtin.target.os.tag == .wasi) return true;
    var fds = [_]std.posix.pollfd{.{ .fd = shell.stdout_file.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return true;
    if (ready == 0) return false;
    shell.terminal_owed.setWouldBlock(false);
    return true;
}

fn writeError(shell: anytype, err: anyerror) anyerror {
    return if (terminal_hangup.terminalGone(shell.stdout_file.handle, err)) error.TerminalHungUp else err;
}

/// Owes a cut frame's cleanup to the terminal after what it still owes
/// (`OwedBytes.oweCleanup`), for a frame sink's `owe_bytes`.
pub fn oweFrameBytes(shell: anytype, bytes: []const u8) bool {
    return shell.terminal_owed.oweCleanup(bytes);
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
    try std.testing.expect(shell.terminal_owed.append(.event, "\x18\x1b[0m"));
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
    try std.testing.expect(shell.terminal_owed.append(.event, "OWED"));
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
    var shell = FakeShell{ .stdout_file = writer };
    shell.terminal_owed.setWouldBlock(true);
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
    } };
    defer disableShadowVt(&shell);

    try enableShadowVt(&shell, std.testing.allocator);

    try std.testing.expect(!shell.shadow_vt.?.autowrap);
}

const frame_scroll_plan = @import("../render_engine/frame_scroll_plan.zig");
const frame_surface = @import("../render_engine/frame_surface.zig");
const paint_plan = @import("../render_engine/paint_plan.zig");

/// A shell with the one tty writer, writing to a busy test terminal.
const BusyShell = struct {
    stdout_file: std.Io.File,
    terminal_owed: OwedBytes = .{},
    test_tty: ?*TestTty = null,

    fn sink(self: *BusyShell) terminal_diff.FrameSink {
        return .{ .ctx = self, .write_frame = writeFrame, .owe_bytes = owe };
    }

    fn writeFrame(ctx: *anyopaque, metrics: *Metrics, bytes: []const u8) terminal_diff.FrameSinkWriteResult {
        const self: *BusyShell = @ptrCast(@alignCast(ctx));
        return writeFrameBytes(self, metrics, bytes);
    }

    fn owe(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *BusyShell = @ptrCast(@alignCast(ctx));
        return oweFrameBytes(self, bytes);
    }
};

fn busyTestPlan() paint_plan.PaintPlan {
    return .{
        .layout = .{ .rows = 4, .cols = 8, .content_bottom = 2, .divider_top_row = 3, .input_row = 3 },
        .viewport = .{ .top_row = 2, .bottom_row = 2, .start_line = 0, .partial_skip_rows = 0, .line_count = 1, .last_visible_row = 2 },
        .footer = .{ .top = 3, .top_divider = 3, .banner = 3, .banner_active = false, .input_base = 3, .picker_divider = 3, .picker_start = 4, .bottom_divider = 3, .hint = 4, .total_rows = 2 },
        .activity = .none,
        .preserved_band = .{ .top = 1, .bottom = 1, .owner = .preserved_shell },
        .transcript_band = .{ .top = 2, .bottom = 2, .owner = .transcript },
        .activity_band = paint_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = 3, .bottom = 4, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = 3, .col = 1, .visible = true },
    };
}

const SplitCharacterCase = struct {
    /// What the terminal shows before the frame.
    seed: []const u8,
    /// The frame's history append; its first character is the one the cut
    /// splits.
    append: []const u8,
    start_col: u16,
    start_pending_wrap: bool = false,
    scroll_rows: u16,
    /// A character the terminal shows: the split one, or for a combining
    /// mark the character it joins.
    codepoint: u21,
    /// The bytes of the split character the first frame gets.
    taken_of_character: usize = 1,
    /// What the terminal takes in each frame after the cut, while it drains.
    drains: []const usize,
};

/// A frame cut inside a character, then frames that the busy terminal takes
/// only `case.drains` bytes of: the terminal shows the character the frame
/// meant, no replacement character, and the frames count every row that
/// scrolled.
fn expectSplitCharacterSurvivesDrains(case: SplitCharacterCase) !void {
    const alloc = std.testing.allocator;
    const plan = busyTestPlan();
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    try previous.feed(case.seed);
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
    defer surface.deinit();
    _ = try surface.writeAnsiBand(plan.footer_band.top, 1, ">", .footer, .same_owner);
    surface.cursor_target = .{ .row = 4, .col = 2, .visible = true };
    const append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = case.append,
        .start_row = 4,
        .start_col = case.start_col,
        .start_pending_wrap = case.start_pending_wrap,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var metrics: Metrics = .{};

    // Where the character starts on the wire, from a frame nothing cuts.
    const lead = blk: {
        var dry_previous = try previous.duplicate(alloc);
        defer dry_previous.deinit();
        var dry_file = try tmp.dir.createFile(std.testing.io, "dry.log", .{ .read = true });
        defer dry_file.close(io_mod.getIo());
        var dry = BusyShell{ .stdout_file = dry_file };
        _ = try terminal_diff.flushFrame(.{
            .previous = &dry_previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = frame_scroll_plan.merge(4, 1, 0, case.scroll_rows),
            .document_append = append,
            .sink = dry.sink(),
            .metrics = &metrics,
        });
        const len = try dry_file.length(std.testing.io);
        const wire = try alloc.alloc(u8, @intCast(len));
        defer alloc.free(wire);
        _ = try dry_file.readPositionalAll(std.testing.io, wire, 0);
        break :blk std.mem.find(u8, wire, case.append[0..1]) orelse return error.TestLeadByteMissing;
    };

    var tty = TestTty{ .file = file, .budget = lead + case.taken_of_character };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    var scrolled: u32 = 0;
    const cut = try terminal_diff.flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = frame_scroll_plan.merge(4, 1, 0, case.scroll_rows),
        .document_append = append,
        .sink = shell.sink(),
        .metrics = &metrics,
    });
    try std.testing.expect(!cut.is_committed());
    scrolled += cut.terminal_scroll_rows_applied();
    // The cut split the character: the rest of it is owed first.
    const character_len = try std.unicode.utf8ByteSequenceLength(case.append[0]);
    try std.testing.expect(std.mem.startsWith(u8, shell.terminal_owed.pending(), case.append[case.taken_of_character..character_len]));
    for (case.drains) |drain| {
        tty.budget = drain;
        const next = try terminal_diff.flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = frame_scroll_plan.merge(4, 1, 0, 0),
            .sink = shell.sink(),
            .metrics = &metrics,
        });
        scrolled += next.terminal_scroll_rows_applied();
    }
    // The terminal reads again: what it is owed goes out.
    tty.budget = std.math.maxInt(usize);
    try std.testing.expect(writeFrameBytes(&shell, &metrics, "") == .complete);
    try std.testing.expectEqual(@as(usize, 0), shell.terminal_owed.len);

    const len = try file.length(std.testing.io);
    const wire = try alloc.alloc(u8, @intCast(len));
    defer alloc.free(wire);
    _ = try file.readPositionalAll(std.testing.io, wire, 0);
    var physical = try vt_emulator.Grid.init(alloc, 8, 4);
    defer physical.deinit();
    try physical.feed(case.seed);
    var stats: vt_emulator.FeedStats = .{};
    try physical.feedWithStats(wire, &stats);
    var shown = false;
    for (1..5) |row| for (1..9) |col| {
        const cell = physical.cellAt(@intCast(row), @intCast(col)) orelse continue;
        try std.testing.expect(cell.codepoint != 0xfffd);
        if (cell.codepoint == case.codepoint) shown = true;
    };
    try std.testing.expect(shown);
    try std.testing.expectEqual(@as(u32, stats.scroll_rows), scrolled);
}

test "a 3-byte combining mark a cut splits at the pending wrap survives a second cut while the rest drains a byte" {
    try expectSplitCharacterSurvivesDrains(.{
        .seed = "A\r\nB\r\nC\r\n12345678",
        .append = "\xe2\x83\x9dX\r\nY\r\n",
        .start_col = 8,
        .start_pending_wrap = true,
        .scroll_rows = 3,
        .codepoint = '8',
        .drains = &.{1},
    });
}

test "a character a cut splits survives on a terminal with autowrap off" {
    try expectSplitCharacterSurvivesDrains(.{
        .seed = "\x1b[?7lA\r\nB\r\nC\r\n1234",
        .append = "\xe7\x95\x8c\r\nY\r\n",
        .start_col = 5,
        .scroll_rows = 2,
        .codepoint = 0x754c,
        .drains = &.{1},
    });
}

test "a 3-byte character a cut splits survives a second cut while the rest drains a byte" {
    try expectSplitCharacterSurvivesDrains(.{
        .seed = "A\r\nB\r\nC\r\n1234",
        .append = "\xe7\x95\x8c\r\nY\r\n",
        .start_col = 5,
        .scroll_rows = 2,
        .codepoint = 0x754c,
        .drains = &.{1},
    });
}

test "a 2-byte and a 4-byte character a cut splits survive cuts while the rest drains" {
    try expectSplitCharacterSurvivesDrains(.{
        .seed = "A\r\nB\r\nC\r\n1234",
        .append = "\xc3\xa9\r\nY\r\n",
        .start_col = 5,
        .scroll_rows = 2,
        .codepoint = 0xe9,
        .drains = &.{ 0, 0 },
    });
    try expectSplitCharacterSurvivesDrains(.{
        .seed = "A\r\nB\r\nC\r\n1234",
        .append = "\xf0\x9f\x98\x80\r\nY\r\n",
        .start_col = 5,
        .scroll_rows = 2,
        .codepoint = 0x1f600,
        .taken_of_character = 2,
        .drains = &.{ 1, 0, 1, 2 },
    });
}

test "owed bytes go out in the order they were owed, and a new cleanup never replaces them" {
    var owed: OwedBytes = .{};
    owed.frame_cut_open = true;
    try std.testing.expect(owed.oweCleanup("\x83\x9d\x18A"));
    // A frame that took none of its bytes owes no second cleanup.
    try std.testing.expect(owed.oweCleanup("\x18B"));
    try std.testing.expectEqualStrings("\x83\x9d\x18A", owed.pending());
    owed.consumeWithoutNoting(1);
    owed.frame_cut_open = true;
    try std.testing.expect(owed.oweCleanup("\x18B"));
    try std.testing.expectEqualStrings("\x9d\x18A\x18B", owed.pending());
}

test "a progress report waiting whole gives way to a newer one; events keep every copy" {
    var owed: OwedBytes = .{};
    try std.testing.expect(owed.append(.terminal_progress, "\x1b]9;4;3\x07"));
    try std.testing.expect(owed.append(.event, "\x07"));
    for (0..1000) |_| try std.testing.expect(owed.append(.terminal_progress, "\x1b]9;4;3\x07"));
    try std.testing.expect(owed.append(.terminal_progress, "\x1b]9;4;0\x07"));
    try std.testing.expect(owed.append(.event, "\x07"));
    try std.testing.expectEqual(@as(usize, 1), owed.count(.terminal_progress));
    try std.testing.expectEqualStrings("\x07\x1b]9;4;0\x07\x07", owed.pending());

    // A report the terminal took part of finishes first; the newer one waits.
    var started: OwedBytes = .{};
    try std.testing.expect(started.append(.terminal_progress, "\x1b]9;4;3\x07"));
    started.consumeWithoutNoting(3);
    try std.testing.expect(started.append(.terminal_progress, "\x1b]9;4;0\x07"));
    try std.testing.expect(started.append(.terminal_progress, "\x1b]9;4;1\x07"));
    try std.testing.expectEqualStrings(";4;3\x07\x1b]9;4;1\x07", started.pending());
}

test "a control sequence a busy terminal cuts goes out whole before the next frame" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .budget = 5 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    var metrics: Metrics = .{};

    try std.testing.expectEqual(ControlWrite.owed, try writeControlBytes(&shell, &metrics, .event, "\x1b]7501;state=working\x07"));
    tty.budget = 0;
    try std.testing.expect(writeFrameBytes(&shell, &metrics, "\x1b[?2026h\x1b[1;1HVISIBLE\x1b[?2026l") != .complete);
    tty.budget = std.math.maxInt(usize);
    try std.testing.expect(writeFrameBytes(&shell, &metrics, "\x1b[?2026h\x1b[1;1HVISIBLE\x1b[?2026l") == .complete);

    const len = try file.length(std.testing.io);
    const wire = try std.testing.allocator.alloc(u8, @intCast(len));
    defer std.testing.allocator.free(wire);
    _ = try file.readPositionalAll(std.testing.io, wire, 0);
    try std.testing.expectEqualStrings("\x1b]7501;state=working\x07\x1b[?2026h\x1b[1;1HVISIBLE\x1b[?2026l", wire);
    var physical = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer physical.deinit();
    try physical.feed(wire);
    try std.testing.expectEqual(@as(u21, 'V'), physical.cellAt(1, 1).?.codepoint);
}

test "a control sequence that does not fit in the queue is not written at all" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .budget = 0 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    var metrics: Metrics = .{};
    const big: [OwedBytes.capacity - 8]u8 = @splat('x');
    try std.testing.expectEqual(ControlWrite.owed, try writeControlBytes(&shell, &metrics, .event, &big));
    try std.testing.expectEqual(ControlWrite.dropped, try writeControlBytes(&shell, &metrics, .event, "\x1b]7501;state=working\x07"));
    try std.testing.expectEqual(big.len, shell.terminal_owed.len);
}

test "a control write longer than the queue goes straight to a terminal that takes it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    var metrics: Metrics = .{};
    const big: [2 * OwedBytes.capacity]u8 = @splat('x');
    try std.testing.expectEqual(ControlWrite.written, try writeControlBytes(&shell, &metrics, .event, &big));
    try std.testing.expectEqual(@as(usize, 0), shell.terminal_owed.len);
    try std.testing.expectEqual(@as(u64, big.len), try file.length(std.testing.io));
}

test "a control write longer than the queue that a busy terminal cuts ends with CAN" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .budget = 100 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    var metrics: Metrics = .{};
    var big: [OwedBytes.capacity + 1024]u8 = @splat('x');
    @memcpy(big[0..5], "\x1b]52;");
    try std.testing.expectEqual(ControlWrite.dropped, try writeControlBytes(&shell, &metrics, .event, &big));
    // The terminal is inside the sequence: CAN ends it before any later byte.
    try std.testing.expectEqualStrings("\x18", shell.terminal_owed.pending());
    try std.testing.expectEqual(@as(u64, 100), try file.length(std.testing.io));
    tty.budget = std.math.maxInt(usize);
    try std.testing.expect(writeFrameBytes(&shell, &metrics, "") == .complete);
    var wire: [101]u8 = undefined;
    _ = try file.readPositionalAll(std.testing.io, &wire, 0);
    try std.testing.expectEqualStrings(big[0..100], wire[0..100]);
    try std.testing.expectEqual(@as(u8, 0x18), wire[100]);
}

test "only the rest a busy terminal did not take is queued, and it finishes before a newer report" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .budget = 3 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    var metrics: Metrics = .{};
    try std.testing.expectEqual(ControlWrite.owed, try writeControlBytes(&shell, &metrics, .terminal_progress, "\x1b]9;4;3\x07"));
    try std.testing.expectEqualStrings(";4;3\x07", shell.terminal_owed.pending());
    try std.testing.expectEqual(ControlWrite.owed, try writeControlBytes(&shell, &metrics, .terminal_progress, "\x1b]9;4;0\x07"));
    try std.testing.expectEqual(ControlWrite.owed, try writeControlBytes(&shell, &metrics, .terminal_progress, "\x1b]9;4;1\x07"));
    try std.testing.expectEqualStrings(";4;3\x07\x1b]9;4;1\x07", shell.terminal_owed.pending());
    // A write cut short on an idle terminal opens no frame cut.
    try std.testing.expect(!shell.terminal_owed.frame_cut_open);
}

test "a control write that fails another way queues nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .fail = error.InputOutput };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    var metrics: Metrics = .{};
    try std.testing.expectError(error.InputOutput, writeControlBytes(&shell, &metrics, .event, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 0), shell.terminal_owed.len);
    try std.testing.expectEqual(@as(usize, 0), shell.terminal_owed.segment_count);
}

test "a queue of 64 segments refuses a 65th and stays as it was" {
    var owed: OwedBytes = .{};
    for (0..OwedBytes.max_segments) |_| try std.testing.expect(owed.append(.event, "\x07"));
    try std.testing.expect(!owed.append(.event, "\x07"));
    try std.testing.expectEqual(@as(usize, OwedBytes.max_segments), owed.segment_count);
    try std.testing.expectEqual(@as(usize, OwedBytes.max_segments), owed.len);
    // A progress report with no waiting copy needs a segment too.
    try std.testing.expect(!owed.append(.terminal_progress, "\x1b]9;4;3\x07"));
    try std.testing.expectEqual(@as(usize, OwedBytes.max_segments), owed.len);
}

test "owed bytes drain without a frame, and the loop watches the terminal only while it holds them back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .budget = 0 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    var metrics: Metrics = .{};
    try std.testing.expect(owedOutputHandle(&shell) == null);
    try std.testing.expectEqual(ControlWrite.owed, try writeControlBytes(&shell, &metrics, .event, "\x07"));
    try std.testing.expectEqual(file.handle, owedOutputHandle(&shell).?);

    tty.budget = std.math.maxInt(usize);
    try drainOwedBytes(&shell, &metrics);
    try std.testing.expectEqual(@as(usize, 0), shell.terminal_owed.len);
    try std.testing.expect(owedOutputHandle(&shell) == null);
    var wire: [1]u8 = undefined;
    _ = try file.readPositionalAll(std.testing.io, &wire, 0);
    try std.testing.expectEqual(@as(u8, 0x07), wire[0]);
}

test "a frame may go out only once the tail of the last one went out, as the TUI and fx ask both ask" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .budget = 0 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    defer shell.terminal_owed.deinit();
    var metrics: Metrics = .{};
    try std.testing.expect(try frameMayGoOut(&shell, &metrics));

    const tail = "the rest of the last frame";
    try std.testing.expect(oweFrameTail(&shell, std.testing.allocator, tail));
    // The terminal takes no byte: the tail stays owed, and no frame goes out.
    try std.testing.expect(!try frameMayGoOut(&shell, &metrics));
    try std.testing.expect(hasOwedFrameBytes(&shell));

    tty.budget = std.math.maxInt(usize);
    // The tail goes out first, then a frame may.
    try std.testing.expect(try frameMayGoOut(&shell, &metrics));
    try std.testing.expect(!hasOwedBytes(&shell));
    var wire: [tail.len]u8 = undefined;
    _ = try file.readPositionalAll(std.testing.io, &wire, 0);
    try std.testing.expectEqualStrings(tail, &wire);
}

test "the shadow terminal reads past a link or a mark flood longer than the engine reads" {
    // The shadow reads every byte the transcript writes, such a link or
    // flood too.
    const Shell = struct {
        layout: struct { cols: u16 = 20, rows: u16 = 2 } = .{},
        shadow_vt: ?*vt_emulator.Grid = null,
        shadow_vt_alloc: ?Allocator = null,
    };
    var shell: Shell = .{};
    try enableShadowVt(&shell, std.testing.allocator);
    defer disableShadowVt(&shell);
    const link_target: [vt_emulator.max_string_bytes]u8 = @splat('x');
    try shell.shadow_vt.?.feed("a\x1b]8;;https://example.com/" ++ link_target ++ "\x1b\\b\x1b]8;;\x1b\\e");
    for (0..40) |_| try shell.shadow_vt.?.feed("\u{0301}");
    try shell.shadow_vt.?.feed("f");
}

test "owed frame tail drains strictly before queued control writes and watches POLLOUT until empty" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var tty = TestTty{ .file = file, .budget = 4 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    defer shell.terminal_owed.deinit();
    var metrics: Metrics = .{};

    // Frame writes first 4 bytes, hits WouldBlock, and owes the exact unsent tail.
    const frame = "FRAME_HEAD_AND_TAIL!";
    switch (writeFrameBytes(&shell, &metrics, frame)) {
        .complete => return error.TestUnexpectedResult,
        .partial => |partial| {
            try std.testing.expectEqual(@as(usize, 4), partial.accepted_bytes);
            try std.testing.expectEqual(error.WouldBlock, partial.err);
        },
    }
    try std.testing.expect(shell.terminal_owed.oweFrameTail(alloc, frame[4..]));
    try std.testing.expect(shell.terminal_owed.hasOwedFrame());
    try std.testing.expectEqual(file.handle, owedOutputHandle(&shell).?);
    // At most one frame tail in flight.
    try std.testing.expect(!shell.terminal_owed.oweFrameTail(alloc, "SECOND"));

    // Control writes arriving while the frame tail waits queue strictly after it,
    // and progress reports still coalesce in the bounded control queue.
    try std.testing.expectEqual(ControlWrite.owed, try writeControlBytes(&shell, &metrics, .terminal_progress, "\x1b]9;4;3\x07"));
    try std.testing.expectEqual(ControlWrite.owed, try writeControlBytes(&shell, &metrics, .terminal_progress, "\x1b]9;4;0\x07"));
    try std.testing.expectEqual(ControlWrite.owed, try writeControlBytes(&shell, &metrics, .terminal_title, "\x1b]0;Done\x1b\\"));

    // Drain 7 bytes at a time until empty.
    while (hasOwedBytes(&shell)) {
        tty.budget = 7;
        try drainOwedBytes(&shell, &metrics);
    }
    try std.testing.expect(owedOutputHandle(&shell) == null);
    try std.testing.expect(!shell.terminal_owed.hasOwed());

    const expected = frame ++ "\x1b]9;4;0\x07\x1b]0;Done\x1b\\";
    const len = try file.length(std.testing.io);
    const wire = try alloc.alloc(u8, @intCast(len));
    defer alloc.free(wire);
    _ = try file.readPositionalAll(std.testing.io, wire, 0);
    try std.testing.expectEqualStrings(expected, wire);
    try std.testing.expectEqual(expected.len, metrics.ansi_bytes);
}

test "drainOwedBytes drops owed frame tail and returns TerminalHungUp when the terminal hangs up" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var tty = TestTty{ .file = file, .fail = error.TerminalHungUp };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    defer shell.terminal_owed.deinit();
    var metrics: Metrics = .{};

    try std.testing.expect(shell.terminal_owed.oweFrameTail(alloc, "unsent frame bytes"));
    shell.terminal_owed.setWouldBlock(true);
    try std.testing.expectError(error.TerminalHungUp, drainOwedBytes(&shell, &metrics));
    try std.testing.expect(!shell.terminal_owed.hasOwedFrame());
}

/// The state `noteState` last traced is the state `OwedBytes` holds.
fn expectTracedState(owed: *const OwedBytes) !void {
    try std.testing.expectEqual(owed.totalOwed(), owed.traced_owed);
    try std.testing.expectEqual(owed.would_block, owed.traced_blocked);
}

test "the traced terminal state follows a control write the queue holds" {
    var owed: OwedBytes = .{};
    try std.testing.expect(owed.append(.event, "\x1b]7501;state=working\x07"));
    try expectTracedState(&owed);
    try std.testing.expectEqual(@as(usize, 21), owed.traced_owed);
    // A newer progress report takes the place of the one waiting whole.
    try std.testing.expect(owed.append(.terminal_progress, "\x1b]9;4;3\x07"));
    try std.testing.expect(owed.append(.terminal_progress, "\x1b]9;4;1\x07"));
    try expectTracedState(&owed);
    try std.testing.expect(owed.oweCleanup("unused") and owed.traced_owed == owed.totalOwed());
    owed.frame_cut_open = true;
    try std.testing.expect(owed.oweCleanup("\x18\x1b[0m"));
    try expectTracedState(&owed);
}

test "the traced terminal state follows a frame tail, a partial drain, and a full drain" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .budget = 4 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    defer shell.terminal_owed.deinit();
    var metrics: Metrics = .{};

    const frame = "FRAME_HEAD_AND_TAIL!";
    try std.testing.expect(writeFrameBytes(&shell, &metrics, frame) == .partial);
    try std.testing.expect(shell.terminal_owed.oweFrameTail(alloc, frame[4..]));
    try std.testing.expect(shell.terminal_owed.append(.event, "\x1b]7501;state=working\x07"));
    try expectTracedState(&shell.terminal_owed);
    try std.testing.expect(shell.terminal_owed.traced_blocked);

    // The terminal takes part of what is owed: of the frame tail, then of
    // the queue.
    tty.budget = 10;
    try drainOwedBytes(&shell, &metrics);
    try expectTracedState(&shell.terminal_owed);
    tty.budget = 10;
    try drainOwedBytes(&shell, &metrics);
    try expectTracedState(&shell.terminal_owed);
    try std.testing.expect(shell.terminal_owed.traced_owed > 0);

    tty.budget = 1024;
    try drainOwedBytes(&shell, &metrics);
    try expectTracedState(&shell.terminal_owed);
    try std.testing.expectEqual(@as(usize, 0), shell.terminal_owed.traced_owed);
    try std.testing.expect(!shell.terminal_owed.traced_blocked);
}

test "the traced terminal state follows the would-block setter and a write that took no byte" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .budget = 0 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    defer shell.terminal_owed.deinit();
    var metrics: Metrics = .{};

    try std.testing.expect(writeFrameBytes(&shell, &metrics, "frame") == .partial);
    try expectTracedState(&shell.terminal_owed);
    try std.testing.expectEqual(@as(usize, 0), shell.terminal_owed.traced_owed);
    try std.testing.expect(shell.terminal_owed.traced_blocked);
    // A poll that finds room clears it.
    try std.testing.expect(terminalTakesBytes(&shell));
    try expectTracedState(&shell.terminal_owed);
    shell.terminal_owed.setWouldBlock(true);
    try expectTracedState(&shell.terminal_owed);
    shell.terminal_owed.setWouldBlock(false);
    try expectTracedState(&shell.terminal_owed);
}

test "the traced terminal state follows a reset of the frame tail" {
    const alloc = std.testing.allocator;
    var owed: OwedBytes = .{};
    defer owed.deinit();
    try std.testing.expect(owed.oweFrameTail(alloc, "unsent frame bytes"));
    try expectTracedState(&owed);
    owed.clearFrame();
    try expectTracedState(&owed);
    try std.testing.expectEqual(@as(usize, 0), owed.traced_owed);
}

test "fx traces one terminal_state line for a write that took no byte and for an owed status report" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "terminal-state.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "terminal");

    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .budget = 0 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    defer shell.terminal_owed.deinit();
    var metrics: Metrics = .{};

    // A frame the full terminal took no byte of: nothing is owed, but fx is
    // blocked and writes no frame until a poll finds room.
    try std.testing.expect(writeFrameBytes(&shell, &metrics, "frame") == .partial);
    // A program status report (OSC 7501) the full terminal could not take.
    try std.testing.expectEqual(ControlWrite.owed, try writeControlBytes(&shell, &metrics, .event, "\x1b]7501;state=working\x07"));
    tty.budget = 1024;
    try drainOwedBytes(&shell, &metrics);
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    const blocked = std.mem.find(u8, trace, "terminal_state owed_bytes=0 blocked=true") orelse return error.TestUnexpectedResult;
    const report = std.mem.find(u8, trace, "terminal_state owed_bytes=21 blocked=true") orelse return error.TestUnexpectedResult;
    const free = std.mem.find(u8, trace, "terminal_state owed_bytes=0 blocked=false") orelse return error.TestUnexpectedResult;
    try std.testing.expect(blocked < report and report < free);
}

test "owed bytes sent and drained are traced before terminal_state reports owed_bytes=0" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "drain-order.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "terminal");

    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var tty = TestTty{ .file = file, .budget = 4 };
    var shell = BusyShell{ .stdout_file = file, .test_tty = &tty };
    defer shell.terminal_owed.deinit();
    var metrics: Metrics = .{};

    const frame = "FRAME_HEAD_AND_TAIL!";
    try std.testing.expect(writeFrameBytes(&shell, &metrics, frame) == .partial);
    try std.testing.expect(shell.terminal_owed.oweFrameTail(alloc, frame[4..]));
    tty.budget = 6;
    try drainOwedBytes(&shell, &metrics);
    tty.budget = 1024;
    try drainOwedBytes(&shell, &metrics);
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    const partial_sent = std.mem.find(u8, trace, "owed bytes sent bytes=6 remaining=10") orelse return error.TestUnexpectedResult;
    const partial_state = std.mem.find(u8, trace, "terminal_state owed_bytes=10 blocked=true") orelse return error.TestUnexpectedResult;
    const sent = std.mem.find(u8, trace, "owed bytes sent bytes=10 remaining=0") orelse return error.TestUnexpectedResult;
    const drained = std.mem.find(u8, trace, "owed bytes drained") orelse return error.TestUnexpectedResult;
    const free = std.mem.find(u8, trace, "terminal_state owed_bytes=0 blocked=false") orelse return error.TestUnexpectedResult;
    try std.testing.expect(partial_sent < partial_state and partial_state < sent and sent < drained and drained < free);
}

test "the traced terminal state follows each partial and full drain of the queue and the frame tail" {
    const alloc = std.testing.allocator;
    var owed: OwedBytes = .{};
    defer owed.deinit();
    try std.testing.expect(owed.append(.event, "0123456789"));
    owed.consumeWithoutNoting(4);
    owed.noteState();
    try expectTracedState(&owed);
    try std.testing.expectEqual(@as(usize, 6), owed.traced_owed);
    owed.consumeWithoutNoting(6);
    owed.noteState();
    try expectTracedState(&owed);
    try std.testing.expectEqual(@as(usize, 0), owed.traced_owed);
    try std.testing.expect(owed.oweFrameTail(alloc, "abcdef"));
    owed.consumeFrameWithoutNoting(2);
    owed.noteState();
    try expectTracedState(&owed);
    try std.testing.expectEqual(@as(usize, 4), owed.traced_owed);
    owed.consumeFrameWithoutNoting(4);
    owed.noteState();
    try expectTracedState(&owed);
    try std.testing.expectEqual(@as(usize, 0), owed.traced_owed);
}

test "the held screen takes each byte of the owed frame tail that goes out, and goes with the tail" {
    const alloc = std.testing.allocator;
    var before = try vt_emulator.Grid.init(alloc, 10, 3);
    defer before.deinit();
    // A frame that writes three rows on a three-row screen from its last
    // row, so each of its line feeds scrolls.
    const wire = "\x1b[3;1Hone\r\ntwo\r\nsix\r\n";
    const taken = "\x1b[3;1Hone\r\n".len;
    var owed: OwedBytes = .{};
    defer owed.deinit();
    try std.testing.expect(owed.oweFrameTail(alloc, wire[taken..]));
    owed.holdScreen(try terminal_diff.heldScreen(alloc, &before, 10, 3, wire, taken));
    const held = owed.heldScreen() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 2), held.rest_scrolls);
    try std.testing.expectEqual(@as(u21, 'o'), held.grid.cellAt(2, 1).?.codepoint);

    // The terminal takes the next row: the held screen scrolls with it.
    owed.consumeFrameWithoutNoting("two\r\n".len);
    const after = owed.heldScreen() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 1), after.rest_scrolls);
    try std.testing.expectEqual(@as(u21, 't'), after.grid.cellAt(2, 1).?.codepoint);

    // The rest goes out: the terminal holds the frame, and the shadow says so.
    owed.consumeFrameWithoutNoting("six\r\n".len);
    try std.testing.expect(owed.heldScreen() == null);
}

test "a held screen with no owed frame tail is not kept" {
    const alloc = std.testing.allocator;
    var before = try vt_emulator.Grid.init(alloc, 10, 3);
    defer before.deinit();
    var owed: OwedBytes = .{};
    defer owed.deinit();
    owed.holdScreen(try terminal_diff.heldScreen(alloc, &before, 10, 3, "abc", 1));
    try std.testing.expect(owed.heldScreen() == null);
    try std.testing.expect(owed.oweFrameTail(alloc, "bc"));
    owed.holdScreen(try terminal_diff.heldScreen(alloc, &before, 10, 3, "abc", 1));
    try std.testing.expect(owed.dropAll("test"));
    try std.testing.expect(owed.heldScreen() == null);
}

test "drainOwedBytesUntil waits for POLLOUT, drains owed bytes, and stops at deadline when full" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const fds = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    const reader: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer reader.close(std.testing.io);
    const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = true } };
    defer writer.close(std.testing.io);

    const PipeShell = struct {
        stdout_file: std.Io.File,
        terminal_owed: OwedBytes = .{},
    };
    var shell: PipeShell = .{ .stdout_file = writer };
    defer shell.terminal_owed.deinit();
    var metrics: Metrics = .{};

    // Fill the non-blocking pipe until writes return WouldBlock.
    const filler: [1024]u8 = @splat('x');
    while (true) {
        switch (writeFrameBytes(&shell, &metrics, &filler)) {
            .complete => {},
            .partial => break,
        }
    }
    try std.testing.expect(shell.terminal_owed.oweFrameTail(alloc, "TAIL_BYTES"));
    try std.testing.expect(hasOwedBytes(&shell));
    try std.testing.expect(owedOutputHandle(&shell) != null);

    // While the pipe stays full with no reader, drainOwedBytesUntilWithClock stops at the deadline.
    try std.testing.expect(!drainOwedBytesUntilWithClock(&shell, &metrics, io_mod.awakeMilliTimestamp() + 5, io_mod.awakeMilliTimestamp));
    try std.testing.expect(hasOwedBytes(&shell));

    // Once the reader frees buffer space, drainOwedBytesUntilWithClock drains the owed tail and returns true.
    var drain_buf: [4096]u8 = undefined;
    while (true) {
        const n = std.c.read(reader.handle, &drain_buf, drain_buf.len);
        if (n <= 0) break;
    }
    try std.testing.expect(drainOwedBytesUntilWithClock(&shell, &metrics, io_mod.awakeMilliTimestamp() + 1_000, io_mod.awakeMilliTimestamp));
    try std.testing.expect(!hasOwedBytes(&shell));
    try std.testing.expect(owedOutputHandle(&shell) == null);

    var tail_buf: [32]u8 = undefined;
    const tail_n = std.c.read(reader.handle, &tail_buf, tail_buf.len);
    try std.testing.expectEqual(@as(isize, "TAIL_BYTES".len), tail_n);
    try std.testing.expectEqualStrings("TAIL_BYTES", tail_buf[0..@intCast(tail_n)]);
}

test "drainOwedBytesUntil logs dropped owed bytes on deadline and poll_hup_err" {
    if (comptime builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "owed-drop.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "terminal");

    const fds = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    var reader_open = true;
    const reader: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer if (reader_open) reader.close(std.testing.io);
    const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = true } };
    defer writer.close(std.testing.io);

    const PipeShell = struct {
        stdout_file: std.Io.File,
        terminal_owed: OwedBytes = .{},
    };
    var shell: PipeShell = .{ .stdout_file = writer };
    defer shell.terminal_owed.deinit();
    var metrics: Metrics = .{};

    const filler: [1024]u8 = @splat('x');
    while (true) {
        switch (writeFrameBytes(&shell, &metrics, &filler)) {
            .complete => {},
            .partial => break,
        }
    }
    try std.testing.expect(shell.terminal_owed.oweFrameTail(alloc, "DROPPED_TAIL"));
    const owed_len = shell.terminal_owed.totalOwed();

    // Already past deadline: logs reason=deadline with exact owed count.
    const PastClock = struct {
        fn now() i64 {
            return 2_000;
        }
    };
    try std.testing.expect(!drainOwedBytesUntilWithClock(&shell, &metrics, 1_500, PastClock.now));

    // Closed read end: POLLERR/POLLHUP logs reason=poll_hup_err with exact owed count.
    reader.close(std.testing.io);
    reader_open = false;
    try std.testing.expect(!drainOwedBytesUntilWithClock(&shell, &metrics, io_mod.awakeMilliTimestamp() + 1_000, io_mod.awakeMilliTimestamp));

    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);

    var deadline_needle_buf: [64]u8 = undefined;
    const deadline_needle = try std.mem.print(&deadline_needle_buf, "owed bytes dropped: deadline owed={d}", .{owed_len});
    try std.testing.expect(std.mem.find(u8, trace, deadline_needle) != null);

    var hup_needle_buf: [64]u8 = undefined;
    const hup_needle = try std.mem.print(&hup_needle_buf, "owed bytes dropped: poll_hup_err owed={d}", .{owed_len});
    try std.testing.expect(std.mem.find(u8, trace, hup_needle) != null);
}
