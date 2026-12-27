//! The terminal's answer to fx's launch cursor query, which puts fx's first
//! row right below the shell's text. fx asks right after raw mode, before
//! theme detection and the session load, and reads the answer right before
//! the first frame (`app_lifecycle.finishLaunchViewport`), so the terminal
//! answers while fx does that work. fx waits until
//! `cursor_reply_deadline_ms` after the query, or until the terminal answers
//! the theme probe's later query first (`noteFence`); only then does fx place
//! its first row without the answer.
//!
//! The query asks twice, at columns 1 and 2 (`cursor_probe.queryBytes`), so
//! a key that looks like one answer is never taken for it. Every byte read
//! before the answer that is not part of it, a key or the answer to another
//! query, is held in order, and the input loop reads it before any later
//! byte (`input.Runtime.takeDeferredTerminalInputByte`). The caller passes
//! the time, so this module reads no clock and does no I/O.
//!
//! The held bytes keep where each delivery ended, so the input loop's paste
//! guard reads them as it reads the terminal (`RULES.md` D9). Only a read
//! ends a delivery, never a byte fx parsed: a delivery ends where the
//! terminal had no byte ready (`endDelivery`), and at the last held byte, so
//! a key typed after the launch is never part of a held paste's delivery. An
//! answer, the background reply, and its fence end none, because a paste can
//! hold bytes that look like them, and a delivery that ended inside one ends
//! at the byte held before it. A launch read that stops at an answer, a
//! fence, or the end of its buffer while bytes still wait holds them too, up
//! to where the terminal has none
//! (`shell_runtime.TerminalState.readLaunchBytesWhileReady`). Only a hold
//! that fills leaves the last held delivery open (`continuesInTerminal`): the
//! rest of it is in the terminal, and the input loop reads it next. So bytes
//! in the same write as a paste's end, after a reply-shaped sequence, stay
//! that paste's suffix.
//!
//! A launch read that stops at a full hold leaves the replies still to come
//! in the terminal, behind the bytes that filled it. The launch cursor keeps
//! which ones the terminal owes (`owed`), so the paste guard does not count
//! them as input it ignored when they come right after a paste's end
//! (`owed_replies.zig`).

const std = @import("std");
const cursor_probe = @import("cursor_probe.zig");
const owed_replies = @import("owed_replies.zig");

pub const Position = cursor_probe.Position;

/// How long fx listens for the launch cursor answer, counted from the query.
pub const cursor_reply_deadline_ms: i64 = 1000;
/// How long an unfinished lone-ESC candidate waits in the event loop before
/// flushing as ordinary input (matches `theme_monitor.response_idle_timeout_ms`).
const candidate_idle_timeout_ms: i64 = 75;

/// The most bytes held while fx waits. A full hold ends the wait, and the
/// bytes after it stay queued in the terminal, in order.
const held_capacity = 4096;
/// The most bytes one byte fed to the parser can release.
const max_release = @typeInfo(@FieldType(cursor_probe.ForwardBytes, "storage")).array.len;
/// The most bytes another launch reader hands over (`feedBytes`): as many as
/// always fit, whatever the parser holds. Theme detection, the one that does,
/// reads this much at most.
pub const max_handed_bytes = held_capacity - 2 * max_release;

comptime {
    // The bytes handed over always fit, whatever the parser holds.
    std.debug.assert(max_handed_bytes + 2 * max_release <= held_capacity);
}

/// Why fx stopped waiting without the answer.
pub const Miss = enum {
    /// The query was not sent.
    not_asked,
    /// No whole answer arrived by the deadline.
    no_answer,
    /// The terminal answered a query fx sent after this one, the theme
    /// probe's fence, first. Terminals answer in order, so this answer
    /// will never come.
    fence_first,
    /// The bytes before the answer filled the hold.
    hold_full,
    /// The terminal closed or could not be read.
    terminal_closed,
};

pub const LaunchCursor = struct {
    probe: cursor_probe.Parser = .{},
    asked: bool = false,
    /// Where the answer put the cursor, once it came whole.
    position: ?Position = null,
    /// Why fx stopped waiting without the answer.
    miss: ?Miss = null,
    held: [held_capacity]u8 = undefined,
    held_len: u16 = 0,
    held_taken: u16 = 0,
    /// The held bytes that ended a delivery: the terminal had no byte ready
    /// after them (`endDelivery`). The input loop settles a delivery at each
    /// one, as it does after a read that leaves nothing waiting
    /// (`event_loop.run`), so a key typed after a paste is not taken for
    /// bytes that came with the paste's end.
    delivery_ends: std.bit_set.Static(held_capacity) = .empty,
    /// Whether the held byte the input loop took last ended a delivery.
    taken_ends_delivery: bool = false,
    /// True when startup's theme probe wrote `theme_background_query_with_fence`
    /// and returned before consuming its DA1 reply, so the interactive DA1
    /// ledger starts with 1 outstanding DA1 (RULES A4, RULES S1).
    startup_da1_outstanding: bool = false,
    /// True when startup's theme probe failed/partially wrote its DA1 query so
    /// the interactive DA1 ledger must start in the unknown (fail-closed) state.
    startup_da1_write_uncertain: bool = false,
    /// The last launch read stopped at the end of its buffer while the
    /// terminal still had bytes ready, so the last held delivery goes on in
    /// the terminal (`continuesInTerminal`). Any byte fed after clears it.
    continues_in_terminal: bool = false,
    /// The replies to fx's launch queries that the terminal still owes after
    /// a launch read stopped at a full hold. The input loop matches them
    /// after a paste's end marker until the delivery that the hold left open
    /// is over.
    owed: owed_replies.Owed = .{},
    /// When an unfinished ESC candidate in the event loop flushes as input so
    /// a lone Escape key never waits out `cursor_reply_deadline_ms`.
    candidate_deadline_ms: i64 = 0,
    /// Whether `launch_cursor_unknown` was already traced for `miss`.
    miss_traced: bool = false,
    /// Deadline for an unanswered launch CPR query (even after an out-of-order
    /// DA1 fence cleared `waiting()`) so active paste strips at most that 1 late
    /// launch CPR within the launch deadline (`RULES.md` A4, RULES D9).
    late_cpr_deadline_ms: i64 = 0,

    /// Clears the previous query outcome so the same `LaunchCursor` can ask
    /// again (such as after a job-control resume), keeping any unread held
    /// bytes and their delivery boundaries in order (RULES D9).
    pub fn prepareRequery(self: *LaunchCursor) void {
        const remaining = self.held_len - self.held_taken;
        var next_delivery_ends: std.bit_set.Static(held_capacity) = .empty;
        if (remaining > 0) {
            @memmove(self.held[0..remaining], self.held[self.held_taken..self.held_len]);
            var i: u16 = 0;
            while (i < remaining) : (i += 1) {
                if (self.delivery_ends.isSet(self.held_taken + i)) {
                    next_delivery_ends.set(i);
                }
            }
        }
        self.probe = .{};
        self.asked = false;
        self.position = null;
        self.miss = null;
        self.late_cpr_deadline_ms = 0;
        self.held_len = remaining;
        self.held_taken = 0;
        self.delivery_ends = next_delivery_ends;
        self.taken_ends_delivery = false;
        if (remaining == 0) self.continues_in_terminal = false;
        self.owed.end();
    }

    /// The query went out at `now_ms`; the wait ends
    /// `cursor_reply_deadline_ms` later.
    pub fn noteAsked(self: *LaunchCursor, now_ms: i64) void {
        // A parser that has not begun can always begin.
        const deadline_ms = std.math.add(i64, now_ms, cursor_reply_deadline_ms) catch std.math.maxInt(i64);
        self.probe.begin(.ansi_tagged, deadline_ms) catch unreachable;
        self.asked = true;
        self.late_cpr_deadline_ms = deadline_ms;
    }

    /// The host has no rows of its own above fx, such as a JavaScript host's
    /// fresh terminal, so fx starts at the top without asking.
    pub fn noteFreshSurface(self: *LaunchCursor) void {
        self.position = .{ .row = 1, .col = 1 };
        self.late_cpr_deadline_ms = 0;
    }

    /// Whether the single launch CPR query is still unanswered and within its
    /// launch response deadline (`RULES.md` A4, RULES D9).
    pub fn hasOutstandingLateCpr(self: *const LaunchCursor, now_ms: i64) bool {
        return self.asked and
            self.position == null and
            self.late_cpr_deadline_ms != 0 and
            now_ms < self.late_cpr_deadline_ms;
    }

    /// Records that a late out-of-order launch CPR pair arriving mid-paste was
    /// consumed so subsequent pasted CPR bytes remain untouched.
    pub fn noteLateCprConsumed(self: *LaunchCursor) void {
        self.late_cpr_deadline_ms = 0;
    }

    /// Whether fx still waits for the answer.
    pub fn waiting(self: *const LaunchCursor) bool {
        return self.asked and self.position == null and self.miss == null;
    }

    /// The time left until the deadline, at `now_ms`.
    pub fn remainingMs(self: *const LaunchCursor, now_ms: i64) i32 {
        if (!self.waiting() or now_ms >= self.probe.deadline_ms) return 0;
        return @intCast(@min(self.probe.deadline_ms - now_ms, std.math.maxInt(i32)));
    }

    /// Whether one more byte fits: whatever it releases must fit in the hold.
    pub fn canTakeByte(self: *const LaunchCursor) bool {
        return held_capacity - self.held_len >= max_release;
    }

    /// One byte from the terminal: part of the answer, or a byte to hold.
    /// The caller checks `canTakeByte` first.
    pub fn feed(self: *LaunchCursor, byte: u8) void {
        self.continues_in_terminal = false;
        if (!self.waiting()) return self.hold(&.{byte});
        switch (self.probe.feed(byte)) {
            .pending => {},
            .forward => |bytes| self.hold(bytes.slice()),
            .position => |position| {
                self.position = position;
                self.late_cpr_deadline_ms = 0;
                self.moveDeliveryEndsOffAnswer();
            },
            // Only a parser that gave up reports a late answer, and fx stops
            // feeding it once it gives up.
            .late_response => unreachable,
        }
    }

    /// Bytes another launch reader took from the terminal and does not own,
    /// in the order they came: at most `max_handed_bytes`, which always fit.
    pub fn feedBytes(self: *LaunchCursor, bytes: []const u8) void {
        std.debug.assert(bytes.len + max_release <= held_capacity - self.held_len);
        for (bytes) |byte| self.feed(byte);
    }

    /// The terminal had no byte ready after the bytes fed so far, so they end
    /// one delivery, as one read of the input loop ends one when no more
    /// bytes wait. Bytes the parser still keeps, which may yet be the
    /// answer, count: a delivery that ended inside a partial answer ends
    /// after those bytes once they are held, or at the last held byte once
    /// they turn out to be the answer.
    pub fn endDelivery(self: *LaunchCursor) void {
        const fed_end: usize = @as(usize, self.held_len) + self.probe.candidate_len + self.probe.pending_response_len;
        if (fed_end == 0) return;
        // `canTakeByte` leaves room for every byte the parser keeps.
        std.debug.assert(fed_end <= held_capacity);
        self.delivery_ends.set(fed_end - 1);
    }

    /// The answer took the bytes the parser kept, so a delivery that ended
    /// inside them ends at the last byte held before them. The answer itself
    /// ends none: a paste can hold bytes that look like it.
    fn moveDeliveryEndsOffAnswer(self: *LaunchCursor) void {
        var ended = false;
        var index: usize = self.held_len;
        while (index < held_capacity) : (index += 1) {
            if (!self.delivery_ends.isSet(index)) continue;
            self.delivery_ends.unset(index);
            ended = true;
        }
        if (ended and self.held_len > 0) self.delivery_ends.set(self.held_len - 1);
    }

    /// The launch read that just stopped left bytes ready in the terminal, as
    /// a full hold does: they may be the rest of the delivery that the last
    /// held byte is in, so the input loop goes on with it.
    pub fn continuesInTerminal(self: *LaunchCursor) void {
        self.continues_in_terminal = true;
    }

    /// The theme probe's fence came, after every byte before it was fed: an
    /// answer that has not come by then never will, so the wait ends now
    /// (`tests/tla/flow_ledger/FlowLedger.tla` `WaitEndsAtFence`).
    pub fn noteFence(self: *LaunchCursor) void {
        if (self.waiting()) self.giveUp(.fence_first);
    }

    /// Stops waiting without the answer. Bytes that might have begun it are
    /// held, in order.
    pub fn giveUp(self: *LaunchCursor, miss: Miss) void {
        if (self.position != null or self.miss != null) return;
        self.miss = miss;
        if (!self.asked) return;
        // The answer waits in the terminal behind the bytes that filled the hold.
        if (miss == .hold_full) self.owed.oweAnswer();
        self.probe.cancel();
        while (self.probe.takeDeferredByte()) |byte| {
            std.debug.assert(self.probe.consumeDeferredInputDispatch());
            self.hold(&.{byte});
        }
    }

    /// The bytes held for the input loop that it has not read yet.
    pub fn heldBytes(self: *const LaunchCursor) []const u8 {
        return self.held[self.held_taken..self.held_len];
    }

    /// The next held byte, for the input loop, which takes them only once
    /// the launch reads are over. `takeDeliveryEnd` then says whether it
    /// ended a delivery: the last held byte does, unless the delivery goes on
    /// in the terminal (`continuesInTerminal`).
    pub fn takeHeldByte(self: *LaunchCursor) ?u8 {
        if (self.held_taken == self.held_len) return null;
        const byte = self.held[self.held_taken];
        const last = self.held_taken + 1 == self.held_len;
        self.taken_ends_delivery = self.delivery_ends.isSet(self.held_taken) or (last and !self.continues_in_terminal);
        self.held_taken += 1;
        return byte;
    }

    /// Whether the held byte taken last ended a delivery, once: the input
    /// loop asks right after it handles that byte.
    pub fn takeDeliveryEnd(self: *LaunchCursor) bool {
        defer self.taken_ends_delivery = false;
        return self.taken_ends_delivery;
    }

    pub fn noteDeliveryEnd(self: *LaunchCursor) void {
        self.probe.noteDeliveryEnd();
    }

    /// Feeds one event-loop byte after the first frame (or during Pass 1) while
    /// listening asynchronously for a late launch cursor answer (`RULES.md` H3).
    pub fn feedEventLoop(self: *LaunchCursor, byte: u8, now_ms: i64) cursor_probe.FeedResult {
        if (!self.waiting()) {
            var forwarded = cursor_probe.ForwardBytes{};
            forwarded.storage[0] = byte;
            forwarded.len = 1;
            return .{ .forward = forwarded };
        }
        switch (self.probe.feed(byte)) {
            .pending => {
                self.candidate_deadline_ms = std.math.add(i64, now_ms, self.candidateIdleTimeoutMs()) catch std.math.maxInt(i64);
                return .pending;
            },
            .forward => |bytes| {
                self.candidate_deadline_ms = if (self.probe.candidate_len > 0 or self.probe.pending_response_len > 0)
                    std.math.add(i64, now_ms, self.candidateIdleTimeoutMs()) catch std.math.maxInt(i64)
                else
                    0;
                return .{ .forward = bytes };
            },
            .position => |position| {
                self.position = position;
                self.late_cpr_deadline_ms = 0;
                self.candidate_deadline_ms = 0;
                return .{ .position = position };
            },
            // `LaunchCursor` never enters `discarding_late`.
            .late_response => unreachable,
        }
    }

    fn candidateIdleTimeoutMs(self: *const LaunchCursor) i64 {
        // Flush a lone 0x1b quickly as a real Esc key; hold multi-byte CPR
        // prefixes (`ESC [ digits [; digits]`) and first-half pairs up to the
        // non-blocking probe timeout so split launch replies never leak.
        if (self.probe.candidate_len == 1 and self.probe.pending_response_len == 0) {
            return candidate_idle_timeout_ms;
        }
        return cursor_probe.native_clear_idle_timeout_ms;
    }

    /// Whether the event-loop listener holds an unfinished candidate or
    /// deferred byte that needs a short wake deadline.
    pub fn hasPendingCandidate(self: *const LaunchCursor) bool {
        return self.probe.hasPendingInput();
    }

    /// Advances the event-loop listener's candidate idle timeout and overall
    /// launch deadline. Returns the `Miss` when the wait ends without an answer.
    pub fn pollEventLoop(self: *LaunchCursor, now_ms: i64) ?Miss {
        if (!self.waiting()) return null;
        if (now_ms >= self.probe.deadline_ms) {
            self.giveUpEventLoop(.no_answer);
            return .no_answer;
        }
        if (self.probe.candidate_len > 0 or self.probe.pending_response_len > 0) {
            if (self.candidate_deadline_ms == 0) {
                // Bytes arrived during `finishLaunchViewport`'s non-blocking
                // drain before the event loop began; start their idle window
                // now instead of flushing them on pass 1.
                self.candidate_deadline_ms = std.math.add(i64, now_ms, self.candidateIdleTimeoutMs()) catch std.math.maxInt(i64);
                return null;
            }
            if (now_ms >= self.candidate_deadline_ms) {
                self.probe.flushPendingCandidate();
                self.candidate_deadline_ms = 0;
            }
        }
        return null;
    }

    /// The theme monitor saw the DA1 fence in the event loop: any launch cursor
    /// answer would have arrived before it, so the listener ends now.
    pub fn noteFenceInEventLoop(self: *LaunchCursor) bool {
        if (!self.waiting()) return false;
        self.giveUpEventLoop(.fence_first);
        return true;
    }

    /// Next byte flushed from an unfinished event-loop candidate or expired
    /// wait, dispatched past `LaunchCursor` to avoid re-entering it.
    pub fn takeDeferredEventLoopByte(self: *LaunchCursor) ?u8 {
        return self.probe.takeDeferredByte();
    }

    pub fn consumeDeferredEventLoopDispatch(self: *LaunchCursor) bool {
        return self.probe.consumeDeferredInputDispatch();
    }

    /// Returns `miss` once so `launch_cursor_unknown` is traced exactly once.
    pub fn takeMissToTrace(self: *LaunchCursor) ?Miss {
        const miss = self.miss orelse return null;
        if (self.miss_traced) return null;
        self.miss_traced = true;
        return miss;
    }

    fn giveUpEventLoop(self: *LaunchCursor, miss: Miss) void {
        if (self.position != null or self.miss != null) return;
        self.miss = miss;
        self.candidate_deadline_ms = 0;
        if (!self.asked) return;
        // Leaves any partial candidate bytes in `self.probe.deferred` for
        // `takeDeferredEventLoopByte`.
        self.probe.cancel();
    }

    fn hold(self: *LaunchCursor, bytes: []const u8) void {
        std.debug.assert(bytes.len <= held_capacity - self.held_len);
        @memcpy(self.held[self.held_len..][0..bytes.len], bytes);
        self.held_len += @intCast(bytes.len);
    }
};

// --- tests ---

const testing = std.testing;
const answer_row_3 = "\x1b[3;1R\x1b[3;2R";

test "prepareRequery clears prior answer while keeping unread held bytes and delivery ends" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(100);
    feedAll(&launch, "a" ++ answer_row_3);
    launch.endDelivery();
    feedAll(&launch, "bc");
    launch.endDelivery();
    try testing.expectEqual(@as(?Position, .{ .row = 3, .col = 1 }), launch.position);
    try testing.expectEqual(@as(?u8, 'a'), launch.takeHeldByte());
    try testing.expect(launch.takeDeliveryEnd());

    launch.prepareRequery();
    try testing.expect(!launch.asked);
    try testing.expectEqual(@as(?Position, null), launch.position);
    try testing.expectEqual(@as(?Miss, null), launch.miss);
    try testing.expectEqualStrings("bc", launch.heldBytes());

    launch.noteAsked(200);
    feedAll(&launch, "\x1b[12;1R\x1b[12;2Rd");
    launch.endDelivery();
    try testing.expectEqual(@as(?Position, .{ .row = 12, .col = 1 }), launch.position);
    try testing.expectEqualStrings("bcd", launch.heldBytes());
    try testing.expectEqual(@as(?u8, 'b'), launch.takeHeldByte());
    try testing.expect(!launch.takeDeliveryEnd());
    try testing.expectEqual(@as(?u8, 'c'), launch.takeHeldByte());
    try testing.expect(launch.takeDeliveryEnd());
    try testing.expectEqual(@as(?u8, 'd'), launch.takeHeldByte());
    try testing.expect(launch.takeDeliveryEnd());
    try testing.expectEqual(@as(?u8, null), launch.takeHeldByte());
}

fn feedAll(launch: *LaunchCursor, bytes: []const u8) void {
    for (bytes) |byte| launch.feed(byte);
}

test "the theme probe's fence ends a wait the answer did not end, and keeps the held keys" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(10_000);
    feedAll(&launch, "ab");
    launch.noteFence();
    try testing.expect(!launch.waiting());
    try testing.expectEqual(Miss.fence_first, launch.miss.?);
    try testing.expectEqualStrings("ab", launch.heldBytes());

    // An answer that came before the fence stands.
    var answered: LaunchCursor = .{};
    answered.noteAsked(10_000);
    feedAll(&answered, answer_row_3);
    answered.noteFence();
    try testing.expectEqual(@as(u16, 3), answered.position.?.row);
    try testing.expect(answered.miss == null);
}

test "the wait ends cursor_reply_deadline_ms after the query" {
    var launch: LaunchCursor = .{};
    try testing.expect(!launch.waiting());
    launch.noteAsked(10_000);
    try testing.expect(launch.waiting());
    // fx used to stop 100 ms after its query; now the answer still counts.
    try testing.expectEqual(@as(i32, 900), launch.remainingMs(10_100));
    try testing.expectEqual(@as(i32, 400), launch.remainingMs(10_600));
    try testing.expectEqual(@as(i32, 0), launch.remainingMs(11_000));
    try testing.expectEqual(@as(i32, 0), launch.remainingMs(12_000));
}

test "the answer gives the cursor row, and keys around it are held in order" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(0);
    feedAll(&launch, "ab");
    feedAll(&launch, answer_row_3);
    try testing.expectEqual(Position{ .row = 3, .col = 1 }, launch.position.?);
    try testing.expect(!launch.waiting());
    feedAll(&launch, "c");
    try testing.expectEqualStrings("abc", launch.heldBytes());
    try testing.expectEqual(@as(?u8, 'a'), launch.takeHeldByte());
    try testing.expectEqualStrings("bc", launch.heldBytes());
}

test "a key shaped like one cursor answer is held, not taken for the answer" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(0);
    // Shift+F3 in xterm, then the real answer.
    feedAll(&launch, "\x1b[1;2R");
    feedAll(&launch, answer_row_3);
    try testing.expectEqual(@as(u16, 3), launch.position.?.row);
    try testing.expectEqualStrings("\x1b[1;2R", launch.heldBytes());

    // A first answer whose second half never comes is held too.
    var lone: LaunchCursor = .{};
    lone.noteAsked(0);
    feedAll(&lone, "\x1b[7;1Rx");
    try testing.expect(lone.waiting());
    try testing.expectEqualStrings("\x1b[7;1Rx", lone.heldBytes());
}

test "giving up holds the bytes of a partial answer, in order" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(0);
    feedAll(&launch, "k\x1b[3;1R\x1b[3");
    launch.giveUp(.no_answer);
    try testing.expectEqual(Miss.no_answer, launch.miss.?);
    try testing.expect(launch.position == null);
    try testing.expect(!launch.waiting());
    try testing.expectEqualStrings("k\x1b[3;1R\x1b[3", launch.heldBytes());
    // The rest of a late answer, read after, follows in order.
    feedAll(&launch, ";2R");
    try testing.expectEqualStrings("k\x1b[3;1R\x1b[3;2R", launch.heldBytes());
}

/// Takes every held byte and returns the ones after which a delivery ended.
fn takeDeliveryEnds(launch: *LaunchCursor, ends: *std.ArrayList(u8)) !void {
    while (launch.takeHeldByte()) |byte| {
        if (launch.takeDeliveryEnd()) try ends.append(testing.allocator, byte);
        // Asked once for each byte.
        try testing.expect(!launch.takeDeliveryEnd());
    }
}

test "each delivery's end stays with the held bytes, and the input loop learns it with the byte that ended it" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(0);
    // A paste that came in one read, then two keys in a later one, then the answer.
    feedAll(&launch, "\x1b[200~ab\x1b[201~");
    launch.endDelivery();
    feedAll(&launch, "cd");
    launch.endDelivery();
    launch.endDelivery();
    feedAll(&launch, answer_row_3);
    feedAll(&launch, "e");
    try testing.expectEqualStrings("\x1b[200~ab\x1b[201~cde", launch.heldBytes());

    var ends: std.ArrayList(u8) = .empty;
    defer ends.deinit(testing.allocator);
    try takeDeliveryEnds(&launch, &ends);
    // After the paste's end marker, after "d", and after "e", the last held byte: a key the input loop reads after
    // the launch is a delivery of its own.
    try testing.expectEqualStrings("~de", ends.items);
}

test "a delivery that ends inside a partial answer ends after its bytes, or before the answer they were" {
    // The bytes were not the answer: the delivery ends after them, where it ended.
    var key: LaunchCursor = .{};
    key.noteAsked(0);
    feedAll(&key, "k\x1b[3");
    key.endDelivery();
    feedAll(&key, ";9x");
    try testing.expectEqualStrings("k\x1b[3;9x", key.heldBytes());
    var key_ends: std.ArrayList(u8) = .empty;
    defer key_ends.deinit(testing.allocator);
    try takeDeliveryEnds(&key, &key_ends);
    try testing.expectEqualStrings("3x", key_ends.items);

    // They were the answer: the delivery ends at the last byte held before it.
    var answer: LaunchCursor = .{};
    answer.noteAsked(0);
    feedAll(&answer, "k\x1b[3;1R\x1b[3");
    answer.endDelivery();
    feedAll(&answer, ";2Rz");
    try testing.expectEqual(@as(u16, 3), answer.position.?.row);
    try testing.expectEqualStrings("kz", answer.heldBytes());
    var answer_ends: std.ArrayList(u8) = .empty;
    defer answer_ends.deinit(testing.allocator);
    try takeDeliveryEnds(&answer, &answer_ends);
    try testing.expectEqualStrings("kz", answer_ends.items);
}

test "the last held byte ends its delivery, so a key the input loop reads after the launch is not part of a held paste" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(0);
    // A paste read in one burst with what came after it, so no read found the terminal idle after it.
    feedAll(&launch, "\x1b[200~ab\x1b[201~");
    launch.giveUp(.no_answer);
    var ends: std.ArrayList(u8) = .empty;
    defer ends.deinit(testing.allocator);
    try takeDeliveryEnds(&launch, &ends);
    try testing.expectEqualStrings("~", ends.items);
}

test "the cursor answer ends no delivery, so a paste that holds a forged answer keeps the bytes after it as its suffix" {
    // A clipboard pasted while fx waits, with a paste end, an answer, and Enter inside, in one
    // burst. Only the terminal's reads end a delivery, so the Enter stays in the paste's delivery.
    var launch: LaunchCursor = .{};
    launch.noteAsked(0);
    feedAll(&launch, "\x1b[200~SAFE\x1b[201~");
    feedAll(&launch, answer_row_3);
    feedAll(&launch, "EVIL\r\x1b[201~");
    try testing.expectEqual(@as(u16, 3), launch.position.?.row);
    try testing.expectEqualStrings("\x1b[200~SAFE\x1b[201~EVIL\r\x1b[201~", launch.heldBytes());
    var ends: std.ArrayList(u8) = .empty;
    defer ends.deinit(testing.allocator);
    try takeDeliveryEnds(&launch, &ends);
    // Only the last held byte ends one, not the forged paste end before the answer.
    try testing.expectEqualStrings("~", ends.items);
}

test "the cursor answer ends no delivery of keys around it in one burst" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(0);
    feedAll(&launch, "k");
    feedAll(&launch, answer_row_3);
    feedAll(&launch, "z");
    var ends: std.ArrayList(u8) = .empty;
    defer ends.deinit(testing.allocator);
    try takeDeliveryEnds(&launch, &ends);
    try testing.expectEqualStrings("z", ends.items);
}

test "a launch read cut short by its buffer leaves the last delivery to go on in the terminal, until a byte is fed after" {
    var cut: LaunchCursor = .{};
    cut.noteAsked(0);
    feedAll(&cut, "\x1b[200~ab");
    cut.giveUp(.hold_full);
    cut.continuesInTerminal();
    var cut_ends: std.ArrayList(u8) = .empty;
    defer cut_ends.deinit(testing.allocator);
    try takeDeliveryEnds(&cut, &cut_ends);
    try testing.expectEqualStrings("", cut_ends.items);

    // A later launch read went on with that delivery, and its own stop decides.
    var read_on: LaunchCursor = .{};
    read_on.noteAsked(0);
    feedAll(&read_on, "ab");
    read_on.continuesInTerminal();
    feedAll(&read_on, "c");
    read_on.giveUp(.no_answer);
    var read_on_ends: std.ArrayList(u8) = .empty;
    defer read_on_ends.deinit(testing.allocator);
    try takeDeliveryEnds(&read_on, &read_on_ends);
    try testing.expectEqualStrings("c", read_on_ends.items);
}

test "keys that fill the hold end the wait, and every key read is held" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(0);
    // As the reader does: it reads a byte only while one more fits.
    var fed: usize = 0;
    while (launch.canTakeByte()) : (fed += 1) launch.feed('x');
    launch.giveUp(.hold_full);
    try testing.expectEqual(Miss.hold_full, launch.miss.?);
    try testing.expectEqual(fed, launch.heldBytes().len);
    for (launch.heldBytes()) |byte| try testing.expectEqual(@as(u8, 'x'), byte);
}

test "only a wait that stops at a full hold leaves the terminal owing the answer" {
    for (std.enums.values(Miss)) |miss| {
        var launch: LaunchCursor = .{};
        launch.noteAsked(0);
        launch.giveUp(miss);
        try testing.expectEqual(miss == .hold_full, launch.owed.answer);
    }
    // A wait that has the answer owes nothing.
    var answered: LaunchCursor = .{};
    answered.noteAsked(0);
    feedAll(&answered, answer_row_3);
    answered.giveUp(.hold_full);
    try testing.expect(!answered.owed.any());
}

test "a fresh surface starts at the top without asking" {
    var launch: LaunchCursor = .{};
    launch.noteFreshSurface();
    try testing.expectEqual(Position{ .row = 1, .col = 1 }, launch.position.?);
    try testing.expect(!launch.waiting());
}

test "event-loop launch cursor listener forwards keys, flushes lone Escape promptly, and accepts a late answer" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(1_000);

    // Ordinary key forwards immediately without waiting.
    const key = launch.feedEventLoop('a', 1_010);
    try testing.expectEqualStrings("a", key.forward.slice());
    try testing.expect(launch.waiting());

    // Lone Escape flushes after candidate_idle_timeout_ms while keeping the listener alive.
    try testing.expect(launch.feedEventLoop(0x1b, 1_020) == .pending);
    try testing.expect(launch.hasPendingCandidate());
    try testing.expectEqual(@as(?Miss, null), launch.pollEventLoop(1_020 + candidate_idle_timeout_ms));
    try testing.expect(launch.waiting());
    try testing.expectEqual(@as(?u8, 0x1b), launch.takeDeferredEventLoopByte());
    try testing.expect(launch.consumeDeferredEventLoopDispatch());
    try testing.expectEqual(@as(?u8, null), launch.takeDeferredEventLoopByte());

    // A late tagged CPR still lands before cursor_reply_deadline_ms.
    var got: ?Position = null;
    for (answer_row_3) |byte| {
        switch (launch.feedEventLoop(byte, 1_600)) {
            .position => |pos| got = pos,
            .pending => {},
            .forward, .late_response => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqual(Position{ .row = 3, .col = 1 }, got.?);
    try testing.expect(!launch.waiting());
}

test "event-loop launch cursor listener stops at fence or deadline and defers partial candidate bytes" {
    var fenced: LaunchCursor = .{};
    fenced.noteAsked(2_000);
    try testing.expect(fenced.feedEventLoop(0x1b, 2_010) == .pending);
    try testing.expect(fenced.noteFenceInEventLoop());
    try testing.expectEqual(Miss.fence_first, fenced.takeMissToTrace().?);
    try testing.expectEqual(@as(?Miss, null), fenced.takeMissToTrace());
    try testing.expectEqual(@as(?u8, 0x1b), fenced.takeDeferredEventLoopByte());
    try testing.expect(fenced.consumeDeferredEventLoopDispatch());

    var timed_out: LaunchCursor = .{};
    timed_out.noteAsked(3_000);
    try testing.expect(timed_out.feedEventLoop(0x1b, 3_990) == .pending);
    try testing.expectEqual(Miss.no_answer, timed_out.pollEventLoop(3_000 + cursor_reply_deadline_ms).?);
    try testing.expect(!timed_out.waiting());
    try testing.expectEqual(@as(?u8, 0x1b), timed_out.takeDeferredEventLoopByte());
    try testing.expect(timed_out.consumeDeferredEventLoopDispatch());
}

test "split launch cursor reply straddling launch drain and event loop completes without flushing first half" {
    var launch: LaunchCursor = .{};
    launch.noteAsked(1_000);
    // First half of the tagged CPR arrives during finishLaunchViewport's non-blocking drain.
    feedAll(&launch, "\x1b[6;1R");
    try testing.expect(launch.waiting());

    // Event loop pass 1 runs 9 ms later: must NOT flush the pending first half.
    try testing.expectEqual(@as(?Miss, null), launch.pollEventLoop(1_009));
    try testing.expectEqual(@as(?u8, null), launch.takeDeferredEventLoopByte());

    // Second half arrives 20 ms later in the event loop and completes the launch cursor position.
    var got: ?Position = null;
    for ("\x1b[6;2R") |byte| {
        switch (launch.feedEventLoop(byte, 1_029)) {
            .position => |pos| got = pos,
            .pending => {},
            .forward, .late_response => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqual(Position{ .row = 6, .col = 1 }, got.?);
    try testing.expect(!launch.waiting());
}

test "split launch cursor reply across reads with 120 ms gaps stays held without leaking" {
    for ([_]usize{ 2, 3, 4, 5 }) |chunk_size| {
        var launch: LaunchCursor = .{};
        launch.noteAsked(1_000);
        const wire = "\x1b[6;1R\x1b[6;2R";
        var now: i64 = 1_010;
        var pos: ?Position = null;
        var offset: usize = 0;
        while (offset < wire.len) : (offset += chunk_size) {
            const end = @min(wire.len, offset + chunk_size);
            for (wire[offset..end]) |byte| {
                switch (launch.feedEventLoop(byte, now)) {
                    .pending => {},
                    .position => |p| pos = p,
                    .forward, .late_response => return error.TestUnexpectedResult,
                }
            }
            if (end < wire.len) {
                now += 120;
                try testing.expectEqual(@as(?Miss, null), launch.pollEventLoop(now));
                try testing.expectEqual(@as(?u8, null), launch.takeDeferredEventLoopByte());
            }
        }
        try testing.expectEqual(Position{ .row = 6, .col = 1 }, pos.?);
        try testing.expect(!launch.waiting());
    }
}
