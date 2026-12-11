//! The turns whose cancel their session's log must keep, and the turns that
//! no launch can resume, each by its host turn id (D108,
//! `tests/tla/turn_cancel/TurnCancel.tla`).
//!
//! The host owns one per agent and gives it to each session the agent
//! writes (`Session.watchTurns`), so it outlives every one of them. The
//! worker asks for a turn's mark in the same locked step that cancels the
//! turn or keeps its stop (`request`); the session writes the mark only into
//! that turn's own log turn, and reports a turn final once its end, its mark,
//! or the close of its log turn is synced (`noteFinal`); the screen says
//! "Cancelled" for a turn only once it is final (`isFinal`).
//!
//! Every call takes no lock and allocates nothing, so `fx ask`'s signal
//! handler may call `request`. A host turn id names one turn only, and fx
//! never uses one again, so an entry never speaks for another turn.

const std = @import("std");
const atomic_value = @import("../mcp/atomic_value.zig");
const cancel_marker = @import("cancel_marker.zig");

/// Whether a turn whose open log turn another turn's write closed is final,
/// so its "Cancelling…" line says "Cancelled". No launch resumes such a
/// turn, so the design says yes (`tests/tla/turn_cancel/design/DESIGN.md`
/// Q2, waiting for Pranit). The session reads it as it closes the log turn,
/// and the screen as a later turn begins.
pub const closed_by_another_turn_is_final = true;

/// How many turns each list holds. A list holds the turns of one agent that
/// a cancel or an end touched lately, which is a few at most.
const capacity = 16;

pub const TurnMarks = struct {
    requests: Ring = .{},
    finals: Ring = .{},

    /// Asks for turn `turn`'s cancel mark, and wakes the cancel marker that
    /// writes it. Async-signal-safe: atomic stores and one write(2).
    pub fn request(self: *TurnMarks, turn: u64) void {
        self.requests.add(turn);
        cancel_marker.wake();
    }

    /// Whether turn `turn`'s cancel mark was asked for.
    pub fn requested(self: *const TurnMarks, turn: u64) bool {
        return self.requests.has(turn);
    }

    /// Turn `turn` can never resume: its end, its mark, or the close of its
    /// log turn is synced.
    pub fn noteFinal(self: *TurnMarks, turn: u64) void {
        self.finals.add(turn);
    }

    pub fn isFinal(self: *const TurnMarks, turn: u64) bool {
        return self.finals.has(turn);
    }

    /// Turn `turn` opened a log turn again without its mark, as after
    /// another turn's write closed its last one: a launch may resume it now.
    pub fn clearFinal(self: *TurnMarks, turn: u64) void {
        self.finals.remove(turn);
    }
};

/// The last `capacity` turns added, oldest first out. 0 is no turn.
const Ring = struct {
    slots: [capacity]atomic_value.Value(u64) = @splat(atomic_value.Value(u64).init(0)),
    next: std.atomic.Value(usize) = .init(0),

    fn add(self: *Ring, turn: u64) void {
        if (turn == 0 or self.has(turn)) return;
        const index = self.next.fetchAdd(1, .monotonic) % capacity;
        self.slots[index].store(turn, .release);
    }

    fn remove(self: *Ring, turn: u64) void {
        if (turn == 0) return;
        for (&self.slots) |*slot| {
            if (slot.load(.acquire) == turn) slot.store(0, .release);
        }
    }

    fn has(self: *const Ring, turn: u64) bool {
        if (turn == 0) return false;
        for (&self.slots) |*slot| {
            if (slot.load(.acquire) == turn) return true;
        }
        return false;
    }
};

test "a mark asked for one turn speaks for that turn only, and 0 is no turn" {
    var marks: TurnMarks = .{};
    defer cancel_marker.resetForTest();
    marks.request(7);
    try std.testing.expect(marks.requested(7));
    try std.testing.expect(!marks.requested(8));
    marks.request(0);
    try std.testing.expect(!marks.requested(0));
    try std.testing.expect(!marks.isFinal(7));
    marks.noteFinal(7);
    try std.testing.expect(marks.isFinal(7));
    try std.testing.expect(!marks.isFinal(8));
    marks.clearFinal(7);
    try std.testing.expect(!marks.isFinal(7));
}

test "a list keeps the last turns it was given, and a turn given twice takes one place" {
    var marks: TurnMarks = .{};
    for (1..capacity + 1) |turn| marks.noteFinal(turn);
    marks.noteFinal(capacity);
    try std.testing.expect(marks.isFinal(1));
    marks.noteFinal(capacity + 1);
    try std.testing.expect(!marks.isFinal(1));
    try std.testing.expect(marks.isFinal(2));
    try std.testing.expect(marks.isFinal(capacity + 1));
}
