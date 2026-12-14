//! The dirty floor of a transcript notebook: the first entry a write changed
//! since its tool-group projection was last kept. A write lowers it (`note`),
//! and a preparation that keeps a projection raises it back.

const std = @import("std");

/// No write since the projection was kept.
pub const clean: usize = std.math.maxInt(usize);

pub const Floors = struct {
    projection: usize = clean,

    /// A write changed the entry at `index`, or the entries from it on.
    pub fn note(self: *Floors, index: usize) void {
        self.projection = @min(self.projection, index);
    }

    /// Takes the notes of `other`, such as a mutation shadow's, as its own.
    pub fn merge(self: *Floors, other: Floors) void {
        self.note(other.projection);
    }
};

/// What a preparation knows when it picks where to project from.
pub const Reuse = struct {
    /// The notebook's floor, or the lower of a shadow's and its source's.
    floor: usize,
    /// The leading entries the kept projection holds actions for.
    covered: usize,
    /// The entries now.
    count: usize,
    /// The first entry of the running turn's newest step.
    boundary: usize,
    /// The entry this preparation focuses, and the one the kept projection
    /// was built with; a focus changes how its own tool group projects.
    focus: ?usize = null,
    kept_focus: ?usize = null,
};

/// The entry to project again from: the first one a write changed, the end
/// of what is kept, or the running step's first entry, whichever comes
/// first. Null when the kept projection holds every entry, no write came
/// since, and the focus is the same: it is reused whole. The caller widens
/// the entry to the start of its tool group.
pub fn rebuildFrom(reuse: Reuse) ?usize {
    var floor = reuse.floor;
    if (!std.meta.eql(reuse.focus, reuse.kept_focus)) {
        if (reuse.focus) |index| floor = @min(floor, index);
        if (reuse.kept_focus) |index| floor = @min(floor, index);
    }
    if (floor == clean and reuse.covered == reuse.count) return null;
    const first = @min(floor, reuse.covered, reuse.boundary);
    return @min(first, reuse.count -| 1);
}

test "a note lowers the floor and never raises it" {
    var floors: Floors = .{};
    floors.note(7);
    floors.note(9);
    try std.testing.expectEqual(@as(usize, 7), floors.projection);
    var shadow: Floors = .{};
    shadow.note(3);
    floors.merge(shadow);
    try std.testing.expectEqual(@as(usize, 3), floors.projection);
}

test "a preparation projects again from the first change, the end of what is kept, or the running step" {
    // Nothing changed: the kept projection is reused whole.
    try std.testing.expectEqual(@as(?usize, null), rebuildFrom(.{ .floor = clean, .covered = 10, .count = 10, .boundary = 6 }));
    // A write in the running step: from the step's first entry.
    try std.testing.expectEqual(@as(?usize, 6), rebuildFrom(.{ .floor = 8, .covered = 10, .count = 10, .boundary = 6 }));
    // A write in an older step: from that entry.
    try std.testing.expectEqual(@as(?usize, 2), rebuildFrom(.{ .floor = 2, .covered = 10, .count = 10, .boundary = 6 }));
    // New entries the projection does not hold yet.
    try std.testing.expectEqual(@as(?usize, 6), rebuildFrom(.{ .floor = 10, .covered = 10, .count = 12, .boundary = 6 }));
    // Kept for another width or allocator: everything.
    try std.testing.expectEqual(@as(?usize, 0), rebuildFrom(.{ .floor = clean, .covered = 0, .count = 12, .boundary = 6 }));
    // The last entries removed: at most the last entry left.
    try std.testing.expectEqual(@as(?usize, 4), rebuildFrom(.{ .floor = 5, .covered = 5, .count = 5, .boundary = 5 }));
}

test "a new focus projects again from the old and the new focused entry" {
    try std.testing.expectEqual(@as(?usize, null), rebuildFrom(.{ .floor = clean, .covered = 10, .count = 10, .boundary = 6, .focus = 8, .kept_focus = 8 }));
    try std.testing.expectEqual(@as(?usize, 6), rebuildFrom(.{ .floor = clean, .covered = 10, .count = 10, .boundary = 6, .focus = 8 }));
    try std.testing.expectEqual(@as(?usize, 3), rebuildFrom(.{ .floor = clean, .covered = 10, .count = 10, .boundary = 6, .focus = 8, .kept_focus = 3 }));
    try std.testing.expectEqual(@as(?usize, 1), rebuildFrom(.{ .floor = clean, .covered = 10, .count = 10, .boundary = 6, .focus = 1 }));
}
