//! The check a sign-in's save passes under its store's lock, right before it
//! writes, so a cancel and the write are ordered by one lock
//! (`tests/tla/gemini_auth/GoogleSignInCancel.tla` CancelStaysCancel).

const std = @import("std");

pub const SaveGate = struct {
    context: ?*anyopaque,
    enter_fn: *const fn (?*anyopaque) bool,
    /// The sign-in attempt's cancel flag, for the save's own waits, such as
    /// its lock wait. Borrowed from the attempt, which outlives the save.
    cancel_flag: *const std.atomic.Value(bool),

    /// Whether the save may write. After true, a cancel is too late and the
    /// write's result stands; after false, the save writes nothing and
    /// returns `error.Cancelled`.
    pub fn enter(self: SaveGate) bool {
        return self.enter_fn(self.context);
    }
};

const never_cancelled = std.atomic.Value(bool).init(false);

fn alwaysEnter(_: ?*anyopaque) bool {
    return true;
}

/// The gate of a save that no sign-in can cancel, such as a refresh.
pub const open: SaveGate = .{ .context = null, .enter_fn = alwaysEnter, .cancel_flag = &never_cancelled };

test "the open gate always lets the save write and never reports a cancel" {
    try std.testing.expect(open.enter());
    try std.testing.expect(!open.cancel_flag.load(.seq_cst));
}
