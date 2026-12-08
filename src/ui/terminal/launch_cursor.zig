//! The terminal's answer to fx's launch cursor query, which puts fx's first
//! row right below the shell's text. fx asks right after raw mode, before
//! theme detection and the session load, and reads the answer right before
//! the first frame (`app_lifecycle.finishLaunchViewport`), so the terminal
//! answers while fx does that work. fx waits until
//! `cursor_reply_deadline_ms` after the query; only a terminal that has not
//! answered by then leaves fx to place its first row without the answer.
//!
//! The query asks twice, at columns 1 and 2 (`cursor_probe.queryBytes`), so
//! a key that looks like one answer is never taken for it. Every byte read
//! before the answer that is not part of it, a key or the answer to another
//! query, is held in order, and the input loop reads it before any later
//! byte (`input.Runtime.takeDeferredTerminalInputByte`). The caller passes
//! the time, so this module reads no clock and does no I/O.

const std = @import("std");
const cursor_probe = @import("cursor_probe.zig");

pub const Position = cursor_probe.Position;

/// How long fx waits for the answer, counted from the query.
pub const cursor_reply_deadline_ms: i64 = 1000;

/// The most bytes held while fx waits. A full hold ends the wait, and the
/// bytes after it stay queued in the terminal, in order.
const held_capacity = 4096;
/// The most bytes one byte fed to the parser can release.
const max_release = @typeInfo(@FieldType(cursor_probe.ForwardBytes, "storage")).array.len;
/// The most bytes another launch reader hands over (`feedBytes`). Theme
/// detection, the one that does, reads at most 192.
pub const max_handed_bytes = 256;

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

    /// The query went out at `now_ms`; the wait ends
    /// `cursor_reply_deadline_ms` later.
    pub fn noteAsked(self: *LaunchCursor, now_ms: i64) void {
        // A parser that has not begun can always begin.
        self.probe.begin(.ansi_tagged, std.math.add(i64, now_ms, cursor_reply_deadline_ms) catch std.math.maxInt(i64)) catch unreachable;
        self.asked = true;
    }

    /// The host has no rows of its own above fx, such as a JavaScript host's
    /// fresh terminal, so fx starts at the top without asking.
    pub fn noteFreshSurface(self: *LaunchCursor) void {
        self.position = .{ .row = 1, .col = 1 };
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
        if (!self.waiting()) return self.hold(&.{byte});
        switch (self.probe.feed(byte)) {
            .pending => {},
            .forward => |bytes| self.hold(bytes.slice()),
            .position => |position| self.position = position,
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

    /// Stops waiting without the answer. Bytes that might have begun it are
    /// held, in order.
    pub fn giveUp(self: *LaunchCursor, miss: Miss) void {
        if (self.position != null or self.miss != null) return;
        self.miss = miss;
        if (!self.asked) return;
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

    /// The next held byte, for the input loop.
    pub fn takeHeldByte(self: *LaunchCursor) ?u8 {
        if (self.held_taken == self.held_len) return null;
        const byte = self.held[self.held_taken];
        self.held_taken += 1;
        return byte;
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

fn feedAll(launch: *LaunchCursor, bytes: []const u8) void {
    for (bytes) |byte| launch.feed(byte);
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

test "a fresh surface starts at the top without asking" {
    var launch: LaunchCursor = .{};
    launch.noteFreshSurface();
    try testing.expectEqual(Position{ .row = 1, .col = 1 }, launch.position.?);
    try testing.expect(!launch.waiting());
}
