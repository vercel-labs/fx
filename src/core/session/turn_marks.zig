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
/// a cancel or an end touched lately, which is a few at most. Tests read it.
pub const capacity = 16;

pub const TurnMarks = struct {
    requests: Ring = .{},
    finals: Ring = .{},

    /// Asks for turn `turn`'s cancel mark, and wakes the cancel marker that
    /// writes it. Async-signal-safe: atomic stores and one write(2).
    pub fn request(self: *TurnMarks, turn: u64) void {
        self.requests.add(turn, &self.finals);
        cancel_marker.wake();
    }

    /// Whether turn `turn`'s cancel mark was asked for.
    pub fn requested(self: *const TurnMarks, turn: u64) bool {
        return self.requests.has(turn);
    }

    /// Turn `turn` can never resume: its end, its mark, or the close of its
    /// log turn is synced.
    pub fn noteFinal(self: *TurnMarks, turn: u64) void {
        self.finals.add(turn, null);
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

/// Up to `capacity` turns, 0 for an empty slot. A slot is claimed and freed
/// with compare-and-swap, so an `add` and a `remove` that race never erase
/// each other's turn, and no call takes a lock.
const Ring = struct {
    slots: [capacity]atomic_value.Value(u64) = @splat(atomic_value.Value(u64).init(0)),
    next: std.atomic.Value(usize) = .init(0),

    /// Puts `turn` in an empty slot, else in one whose turn `spent` holds,
    /// else in the oldest slot, whose turn drops out. `requests` passes the
    /// finals as `spent`: a final turn's request is done, so a turn that
    /// may still need its mark gives way only when every slot holds one.
    /// The session keeps its own copy of a request it has seen
    /// (`Session.open_mark_asked`), so such a drop loses only a request for
    /// a turn that has written nothing yet.
    fn add(self: *Ring, turn: u64, spent: ?*const Ring) void {
        if (turn == 0 or self.has(turn)) return;
        const start = self.next.fetchAdd(1, .monotonic);
        for (0..2) |pass| {
            for (0..capacity) |step| {
                const slot = &self.slots[(start + step) % capacity];
                const old = slot.load(.acquire);
                const free = if (pass == 0) old == 0 else if (spent) |done| done.has(old) else false;
                if (free and slot.cmpxchgStrong(old, turn, .acq_rel, .acquire) == null) return;
            }
        }
        self.slots[start % capacity].store(turn, .release);
    }

    fn remove(self: *Ring, turn: u64) void {
        if (turn == 0) return;
        for (&self.slots) |*slot| _ = slot.cmpxchgStrong(turn, 0, .acq_rel, .acquire);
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

test "a full list of requests gives a final turn's slot first, and drops a live request only when every slot holds one" {
    var marks: TurnMarks = .{};
    defer cancel_marker.resetForTest();
    for (1..capacity + 1) |turn| marks.request(turn);
    // Turn 3 is final: its request is done, and the next request takes its slot.
    marks.noteFinal(3);
    marks.request(100);
    try std.testing.expect(marks.requested(100));
    try std.testing.expect(!marks.requested(3));
    for (1..capacity + 1) |turn| if (turn != 3) try std.testing.expect(marks.requested(turn));
    // With no final turn left in it, one live request drops out.
    marks.request(101);
    try std.testing.expect(marks.requested(101));
    var kept: usize = 0;
    for (1..capacity + 1) |turn| if (marks.requested(turn)) {
        kept += 1;
    };
    try std.testing.expectEqual(@as(usize, capacity - 2), kept);
}

test "a remove frees only the slot that still holds its turn" {
    var marks: TurnMarks = .{};
    marks.noteFinal(5);
    marks.noteFinal(6);
    marks.clearFinal(5);
    try std.testing.expect(!marks.isFinal(5));
    try std.testing.expect(marks.isFinal(6));
    // A turn added after the remove takes the freed slot and stays.
    marks.noteFinal(7);
    marks.clearFinal(5);
    try std.testing.expect(marks.isFinal(7) and marks.isFinal(6));
}
