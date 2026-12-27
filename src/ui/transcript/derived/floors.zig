//! The dirty floors of a transcript notebook since its tool-group projection
//! was last kept. A write lowers them (`note`, `noteRows`), and a preparation
//! that keeps a projection raises them back.
//!
//! The projection's actions read each entry's class, status, and tool detail,
//! but never a command output entry's bytes or a command output block: the
//! compact projection hides every command output entry, never breaks or ends a
//! group at one, and reads a command's output through its tool detail
//! (`tool_group_projection.zig` `fillProjection`). So a write to a command
//! output block, to a command output entry's bytes, or of a command output
//! entry appended at the end changes only the overrides that show those rows:
//! it lowers the row floor alone. Every other write lowers both
//! (`tests/tla/incremental_transcript/IncrementalTranscript.tla` design "c").

const std = @import("std");

/// No write since the projection was kept.
pub const clean: usize = std.math.maxInt(usize);

pub const Floors = struct {
    /// The first entry whose shown bytes a write may have changed.
    rows: usize = clean,
    /// The first entry whose change may change the projection's actions.
    actions: usize = clean,

    /// A write changed the entry at `index`, or the entries from it on, in a
    /// way that may change the projection's actions.
    pub fn note(self: *Floors, index: usize) void {
        self.rows = @min(self.rows, index);
        self.actions = @min(self.actions, index);
    }

    /// A write changed only what the overrides show from the entry at `index`
    /// on: a command output block, a command output entry's bytes, or a
    /// command output entry appended at the end.
    pub fn noteRows(self: *Floors, index: usize) void {
        self.rows = @min(self.rows, index);
    }

    /// Takes the notes of `other`, such as a mutation shadow's, as its own.
    pub fn merge(self: *Floors, other: Floors) void {
        self.rows = @min(self.rows, other.rows);
        self.actions = @min(self.actions, other.actions);
    }

    /// The first entry any write changed.
    pub fn lowest(self: Floors) usize {
        return @min(self.rows, self.actions);
    }
};

/// The index of the first queued tool call, and the live rows the open group may use.
pub const Queued = struct { first: usize, rows: u16 };

/// What a preparation knows when it picks where to project from.
pub const Reuse = struct {
    /// The notebook's floors, or the lower of a shadow's and its source's.
    floors: Floors,
    /// The leading entries the kept projection holds actions for.
    covered: usize,
    /// The entries now.
    count: usize,
    /// The kept actions, which can exceed `count` after a shorter list.
    kept: usize,
    /// The first entry of the running turn's newest step.
    boundary: usize,
    /// The entry this preparation focuses, and the one the kept projection
    /// was built with; a focus changes how its own tool group projects.
    focus: ?usize = null,
    kept_focus: ?usize = null,
    /// The queued calls now and in the kept projection. Only an open group
    /// with a queued call reads the live rows.
    queued: ?Queued,
    kept_queued: ?Queued,
    /// Whether every entry past `covered` is a command output entry.
    appended_output_only: bool = false,
};

pub const Plan = union(enum) {
    /// The kept projection holds every entry as it is.
    reuse,
    /// The kept actions hold; refresh the overrides from this entry on and
    /// hide the command output entries past what is kept.
    overrides_from: usize,
    /// Project again from this entry. The caller widens it to the start of
    /// its tool group.
    rebuild_from: usize,
};

/// What a preparation does with the kept projection. With no write that can
/// change an action, it keeps the actions and refreshes only the overrides
/// from the row floor. Otherwise it projects again from the first entry a
/// write changed, the end of what is kept, or the running step's first
/// entry, whichever comes first.
pub fn plan(reuse: Reuse) Plan {
    var actions = reuse.floors.actions;
    if (!std.meta.eql(reuse.focus, reuse.kept_focus)) {
        if (reuse.focus) |index| actions = @min(actions, index);
        if (reuse.kept_focus) |index| actions = @min(actions, index);
    }
    if (!std.meta.eql(reuse.queued, reuse.kept_queued)) {
        if (reuse.queued) |queued| actions = @min(actions, queued.first);
        if (reuse.kept_queued) |queued| actions = @min(actions, queued.first);
    }
    const rows = reuse.floors.rows;
    if (actions == clean and rows == clean and reuse.covered == reuse.count and reuse.kept <= reuse.count) return .reuse;
    if (actions == clean and reuse.covered > 0 and reuse.covered <= reuse.count and reuse.kept <= reuse.count and reuse.appended_output_only) {
        return .{ .overrides_from = @min(rows, reuse.covered) };
    }
    const first = @min(actions, rows, reuse.covered, reuse.boundary);
    return .{ .rebuild_from = @min(first, reuse.count -| 1) };
}

fn rebuilt(index: usize) Plan {
    return .{ .rebuild_from = index };
}

test "a note lowers both floors, a row note only the row floor, and neither raises one" {
    var floors: Floors = .{};
    floors.note(7);
    floors.note(9);
    try std.testing.expectEqual(@as(usize, 7), floors.actions);
    floors.noteRows(5);
    try std.testing.expectEqual(@as(usize, 5), floors.rows);
    try std.testing.expectEqual(@as(usize, 7), floors.actions);
    var shadow: Floors = .{};
    shadow.note(3);
    floors.merge(shadow);
    try std.testing.expectEqual(@as(usize, 3), floors.actions);
    try std.testing.expectEqual(@as(usize, 3), floors.lowest());
}

test "a preparation projects again from the first change, the end of what is kept, or the running step" {
    const all_noted = struct {
        fn at(index: usize) Floors {
            return .{ .rows = index, .actions = index };
        }
    };
    // Nothing changed: the kept projection is reused whole.
    try std.testing.expectEqual(Plan.reuse, plan(.{ .floors = .{}, .covered = 10, .count = 10, .kept = 10, .boundary = 6, .queued = null, .kept_queued = null }));
    // A write in the running step: from the step's first entry.
    try std.testing.expectEqual(rebuilt(6), plan(.{ .floors = all_noted.at(8), .covered = 10, .count = 10, .kept = 10, .boundary = 6, .queued = null, .kept_queued = null }));
    // A write in an older step: from that entry.
    try std.testing.expectEqual(rebuilt(2), plan(.{ .floors = all_noted.at(2), .covered = 10, .count = 10, .kept = 10, .boundary = 6, .queued = null, .kept_queued = null }));
    // New entries the projection does not hold yet.
    try std.testing.expectEqual(rebuilt(6), plan(.{ .floors = all_noted.at(10), .covered = 10, .count = 12, .kept = 10, .boundary = 6, .queued = null, .kept_queued = null }));
    // Kept for another width or allocator: everything.
    try std.testing.expectEqual(rebuilt(0), plan(.{ .floors = .{}, .covered = 0, .count = 12, .kept = 0, .boundary = 6, .queued = null, .kept_queued = null }));
    // The last entries removed: at most the last entry left.
    try std.testing.expectEqual(rebuilt(4), plan(.{ .floors = all_noted.at(5), .covered = 5, .count = 5, .kept = 5, .boundary = 5, .queued = null, .kept_queued = null }));
}

test "a write that changes only command output refreshes the overrides from its row and projects nothing" {
    // An output chunk in the running step: from its row, not the step's start.
    try std.testing.expectEqual(Plan{ .overrides_from = 8 }, plan(.{ .floors = .{ .rows = 8 }, .covered = 10, .count = 10, .kept = 10, .boundary = 6, .appended_output_only = true, .queued = null, .kept_queued = null }));
    // Output lines appended past what is kept.
    try std.testing.expectEqual(Plan{ .overrides_from = 9 }, plan(.{ .floors = .{ .rows = 9 }, .covered = 10, .count = 12, .kept = 10, .boundary = 6, .appended_output_only = true, .queued = null, .kept_queued = null }));
    // Appended entries that are not all command output project again.
    try std.testing.expectEqual(rebuilt(6), plan(.{ .floors = .{ .rows = 10 }, .covered = 10, .count = 12, .kept = 10, .boundary = 6, .queued = null, .kept_queued = null }));
    // A write that can change an action projects again, from the lower floor.
    try std.testing.expectEqual(rebuilt(3), plan(.{ .floors = .{ .rows = 3, .actions = 8 }, .covered = 10, .count = 10, .kept = 10, .boundary = 6, .appended_output_only = true, .queued = null, .kept_queued = null }));
    // A memo kept for another width or allocator projects everything.
    try std.testing.expectEqual(rebuilt(0), plan(.{ .floors = .{ .rows = 8 }, .covered = 0, .count = 10, .kept = 0, .boundary = 6, .appended_output_only = true, .queued = null, .kept_queued = null }));
}

test "a new focus projects again from the old and the new focused entry" {
    try std.testing.expectEqual(Plan.reuse, plan(.{ .floors = .{}, .covered = 10, .count = 10, .kept = 10, .boundary = 6, .focus = 8, .kept_focus = 8, .queued = null, .kept_queued = null }));
    try std.testing.expectEqual(rebuilt(6), plan(.{ .floors = .{}, .covered = 10, .count = 10, .kept = 10, .boundary = 6, .focus = 8, .queued = null, .kept_queued = null }));
    try std.testing.expectEqual(rebuilt(3), plan(.{ .floors = .{}, .covered = 10, .count = 10, .kept = 10, .boundary = 6, .focus = 8, .kept_focus = 3, .queued = null, .kept_queued = null }));
    try std.testing.expectEqual(rebuilt(1), plan(.{ .floors = .{ .rows = 9 }, .covered = 10, .count = 10, .kept = 10, .boundary = 6, .focus = 1, .appended_output_only = true, .queued = null, .kept_queued = null }));
}
