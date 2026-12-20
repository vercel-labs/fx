const std = @import("std");
const builtin = @import("builtin");

pub const Event = enum {
    toggle,
    left,
    right,
};

pub const Depth = enum {
    inline_mode,
    full,

    pub fn transition(self: Depth, event: Event) Depth {
        return switch (event) {
            .toggle => if (self == .inline_mode) .full else .inline_mode,
            .left, .right => if (self.active()) .full else .inline_mode,
        };
    }

    pub fn active(self: Depth) bool {
        return self != .inline_mode;
    }
};

const ScrollDirection = enum {
    up,
    down,
};

pub const CommandLineBookmark = struct {
    owner_entry_id: u32,
    record_ordinal: u32,
};

pub const ItemRow = struct {
    entry_id: u32,
    row: u32,
    command_line: ?CommandLineBookmark = null,
};

pub const Snapshot = struct {
    depth: Depth,
    scroll_rows: u32,
    follow_tail: bool,
    anchor_entry_id: ?u32,
    anchor_pending: bool,
    bookmark_entry_id: ?u32,
    bookmark_command_line: ?CommandLineBookmark,
    bookmark_intra_row: u32,
    bookmark_at_end: bool,
    bookmark_pending: bool,
    projection_cols: ?u16,
};

const OffsetSelection = struct {
    state: State,
    offset: u32,
};

pub const State = struct {
    depth: Depth = .inline_mode,
    scroll_rows: u32 = 0,
    follow_tail: bool = true,
    anchor_entry_id: ?u32 = null,
    anchor_pending: bool = false,
    bookmark_entry_id: ?u32 = null,
    bookmark_command_line: ?CommandLineBookmark = null,
    bookmark_intra_row: u32 = 0,
    /// The pending bookmark lands with its entry's end at the bottom of the
    /// view rather than its start at the top.
    bookmark_at_end: bool = false,
    bookmark_pending: bool = false,
    projection_cols: ?u16 = null,

    pub fn with_depth(self: State, requested: Depth) State {
        if (self.depth == requested) return self;

        var next = self;
        next = switch (requested) {
            .inline_mode => next.closed(),
            .full => next.open_full(),
        };
        return next;
    }

    pub fn closed(self: State) State {
        var next = self.reset_viewport().clear_anchor();
        next.depth = .inline_mode;
        return next;
    }

    pub fn clear_anchor(self: State) State {
        var next = self;
        next.anchor_entry_id = null;
        next.anchor_pending = false;
        next.bookmark_entry_id = null;
        next.bookmark_command_line = null;
        next.bookmark_intra_row = 0;
        next.bookmark_at_end = false;
        next.bookmark_pending = false;
        next.projection_cols = null;
        return next;
    }

    pub fn capture_anchor(self: State, entry_id: ?u32) State {
        var next = self;
        next.anchor_entry_id = entry_id;
        next.anchor_pending = entry_id != null;
        return next;
    }

    pub fn retarget_anchor(self: State, entry_id: u32) State {
        var next = self;
        next.anchor_entry_id = entry_id;
        return next;
    }

    pub fn select_page_boundary(self: State, entry_id: u32) State {
        var next = self;
        next.scroll_rows = 0;
        next.follow_tail = false;
        next.anchor_pending = false;
        next.bookmark_entry_id = entry_id;
        next.bookmark_command_line = null;
        next.bookmark_intra_row = 0;
        next.bookmark_at_end = false;
        next.bookmark_pending = true;
        return next;
    }

    /// Like `select_page_boundary`, but the entry's end lands at the bottom
    /// of the view: a page up then shows what was just above the page before,
    /// also for an entry the page does not draw, such as a trimmed command
    /// row that stands for the end of its command's output.
    pub fn select_page_end(self: State, entry_id: u32) State {
        var next = self.select_page_boundary(entry_id);
        next.bookmark_at_end = true;
        return next;
    }

    pub fn prepare_projection(self: State, cols: u16) State {
        var next = self;
        if (next.projection_cols) |previous_cols| {
            if (previous_cols != cols) next = next.queue_bookmark();
        }
        next.projection_cols = cols;
        return next;
    }

    pub fn defer_full_open(self: State) State {
        var next = self;
        next.bookmark_pending = !next.follow_tail;
        next.bookmark_entry_id = null;
        next.bookmark_command_line = null;
        next.bookmark_intra_row = 0;
        next.bookmark_at_end = false;
        next.depth = .inline_mode;
        return next;
    }

    /// End: the view goes back to the last row and follows the tail, even
    /// over a reading position a resize or a page move left to restore.
    pub fn select_tail(self: State) State {
        var next = self;
        next.follow_tail = true;
        next.anchor_pending = false;
        next.bookmark_pending = false;
        return next;
    }

    pub fn scroll(self: State, direction: ScrollDirection, rows: u32) State {
        var next = self;
        next.follow_tail = false;
        next.bookmark_pending = false;
        next.bookmark_at_end = false;
        switch (direction) {
            .up => next.scroll_rows -|= rows,
            .down => next.scroll_rows +|= rows,
        }
        return next;
    }

    /// Pins the reading position to the entry it shows on the page that
    /// `item_rows` measured, so the next selection keeps that entry in view.
    /// `scroll_rows` counts rows of that page; a rebuilt page whose earlier
    /// entries changed height would show other content at the same offset.
    pub fn pin_reading_position(self: State, item_rows: []const ItemRow) State {
        if (self.follow_tail or self.bookmark_pending or self.anchor_pending) return self;
        const idx = last_item_index_at_or_before(item_rows, self.scroll_rows) orelse return self;
        const item = item_rows[idx];
        // Synthetic full-detail records share the never-issued id 0 and cannot
        // be found again; only those records precede them, so the offset holds.
        if (item.entry_id == 0) return self;
        var next = self;
        next.bookmark_entry_id = item.entry_id;
        next.bookmark_command_line = item.command_line;
        next.bookmark_intra_row = self.scroll_rows - item.row;
        next.bookmark_at_end = false;
        next.bookmark_pending = true;
        return next;
    }

    pub fn select_visual_offset(
        self: State,
        total_rows: u32,
        visible_rows: u16,
        item_rows: []const ItemRow,
    ) OffsetSelection {
        var next = self;
        const max_offset = total_rows -| visible_rows;
        const offset = if (next.bookmark_pending) blk: {
            next.bookmark_pending = false;
            next.follow_tail = false;
            if (next.bookmark_at_end) {
                next.bookmark_at_end = false;
                const item_index = resolve_bookmark_index(
                    item_rows,
                    next.bookmark_entry_id,
                ) orelse break :blk @min(next.scroll_rows, max_offset);
                const entry_end = entry_end_row(item_rows, item_index) orelse total_rows;
                break :blk @min(entry_end -| visible_rows, max_offset);
            }
            const item_row = resolve_command_line_row(
                item_rows,
                next.bookmark_command_line,
            ) orelse resolve_bookmark_row(
                item_rows,
                next.bookmark_entry_id,
            ) orelse break :blk @min(next.scroll_rows, max_offset);
            const item_end = next_bookmark_item_row(item_rows, item_row) orelse
                total_rows;
            const max_intra_row = item_end -| item_row -| 1;
            break :blk @min(
                item_row +| @min(next.bookmark_intra_row, max_intra_row),
                max_offset,
            );
        } else if (pending_anchor_row(next, item_rows)) |anchor_row| blk: {
            next.anchor_pending = false;
            next.follow_tail = false;
            break :blk @min(anchor_row, max_offset);
        } else if (next.follow_tail)
            max_offset
        else
            @min(next.scroll_rows, max_offset);

        next.scroll_rows = offset;
        next.follow_tail = offset == max_offset;
        next = next.refresh_bookmark(item_rows, offset);
        return .{ .state = next, .offset = offset };
    }

    pub fn snapshot(self: State) Snapshot {
        return .{
            .depth = self.depth,
            .scroll_rows = self.scroll_rows,
            .follow_tail = self.follow_tail,
            .anchor_entry_id = self.anchor_entry_id,
            .anchor_pending = self.anchor_pending,
            .bookmark_entry_id = self.bookmark_entry_id,
            .bookmark_command_line = self.bookmark_command_line,
            .bookmark_intra_row = self.bookmark_intra_row,
            .bookmark_at_end = self.bookmark_at_end,
            .bookmark_pending = self.bookmark_pending,
            .projection_cols = self.projection_cols,
        };
    }

    pub fn from_snapshot(saved: Snapshot) State {
        return .{
            .depth = saved.depth,
            .scroll_rows = saved.scroll_rows,
            .follow_tail = saved.follow_tail,
            .anchor_entry_id = saved.anchor_entry_id,
            .anchor_pending = saved.anchor_pending,
            .bookmark_entry_id = saved.bookmark_entry_id,
            .bookmark_command_line = saved.bookmark_command_line,
            .bookmark_intra_row = saved.bookmark_intra_row,
            .bookmark_at_end = saved.bookmark_at_end,
            .bookmark_pending = saved.bookmark_pending,
            .projection_cols = saved.projection_cols,
        };
    }

    fn open_full(self: State) State {
        var next = if (self.bookmark_pending) self else self.reset_viewport();
        next.depth = .full;
        // The identity remains available for retention retargeting, but a
        // normal open starts at the tail instead of consuming the old anchor.
        next.anchor_pending = false;
        return next;
    }

    fn reset_viewport(self: State) State {
        var next = self;
        next.scroll_rows = 0;
        next.follow_tail = true;
        return next;
    }

    fn queue_bookmark(self: State) State {
        var next = self;
        next.bookmark_pending = !next.follow_tail and (next.bookmark_entry_id != null or next.bookmark_command_line != null);
        return next;
    }

    fn refresh_bookmark(
        self: State,
        item_rows: []const ItemRow,
        offset: u32,
    ) State {
        var selected: ?ItemRow = null;
        if (last_item_index_at_or_before(item_rows, offset)) |start_idx| {
            var idx = start_idx + 1;
            while (idx > 0) {
                idx -= 1;
                if (item_rows[idx].entry_id != 0) {
                    selected = item_rows[idx];
                    break;
                }
            }
        }
        const item = selected orelse if (item_rows.len > 0)
            item_rows[0]
        else
            return self;
        var next = self;
        next.bookmark_entry_id = item.entry_id;
        next.bookmark_command_line = item.command_line;
        next.bookmark_intra_row = offset -| item.row;
        next.bookmark_at_end = false;
        return next;
    }
};

/// Where the entry of `item_rows[index]` ends: the row of the next item of
/// another entry, which is the entry's own row when it draws no rows, or
/// null when no entry follows it on the page.
fn entry_end_row(item_rows: []const ItemRow, index: usize) ?u32 {
    const entry_id = item_rows[index].entry_id;
    for (item_rows[index + 1 ..]) |item| {
        if (item.entry_id != entry_id) return item.row;
    }
    return null;
}

fn last_item_index_at_or_before(item_rows: []const ItemRow, row: u32) ?usize {
    if (item_rows.len == 0 or item_rows[0].row > row) return null;
    var lo: usize = 0;
    var hi: usize = item_rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (item_rows[mid].row <= row) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo - 1;
}

fn resolve_command_line_row(
    item_rows: []const ItemRow,
    command_line: ?CommandLineBookmark,
) ?u32 {
    const target = command_line orelse return null;
    var preceding: ?ItemRow = null;
    for (item_rows) |item| {
        const candidate = item.command_line orelse continue;
        if (candidate.owner_entry_id != target.owner_entry_id) continue;
        if (candidate.record_ordinal == target.record_ordinal) return item.row;
        if (candidate.record_ordinal < target.record_ordinal) {
            if (preceding == null or candidate.record_ordinal > preceding.?.command_line.?.record_ordinal) {
                preceding = item;
            }
        }
    }
    return if (preceding) |item| item.row else null;
}

/// Resolves the anchor only while it is pending: a settled anchor keeps its id,
/// and scanning every row for it on each scroll frame would be wasted work.
fn pending_anchor_row(state: State, item_rows: []const ItemRow) ?u32 {
    if (!state.anchor_pending) return null;
    return resolve_bookmark_row(item_rows, state.anchor_entry_id);
}

/// Counts row lookups in test builds only, so a test can show that a frame with
/// a settled anchor does no lookup. It is atomic because the UI thread and the
/// full transcript worker both select offsets.
var resolve_bookmark_row_calls_in_test: if (builtin.is_test) std.atomic.Value(usize) else void =
    if (builtin.is_test) .init(0) else {};

fn resolve_bookmark_row(item_rows: []const ItemRow, entry_id: ?u32) ?u32 {
    const index = resolve_bookmark_index(item_rows, entry_id) orelse return null;
    return item_rows[index].row;
}

/// The index of the first item of the entry `entry_id`, else of the nearest
/// entry before it on the page, else after it.
fn resolve_bookmark_index(item_rows: []const ItemRow, entry_id: ?u32) ?usize {
    if (builtin.is_test) _ = resolve_bookmark_row_calls_in_test.fetchAdd(1, .monotonic);
    const target = entry_id orelse return null;
    var preceding: ?usize = null;
    var following: ?usize = null;
    for (item_rows, 0..) |item, index| {
        if (item.entry_id == target) return index;
        if (item.entry_id < target) {
            if (preceding == null or item.entry_id > item_rows[preceding.?].entry_id) {
                preceding = index;
            }
        } else if (following == null or item.entry_id < item_rows[following.?].entry_id) {
            following = index;
        }
    }
    return preceding orelse following;
}

fn next_bookmark_item_row(item_rows: []const ItemRow, current_row: u32) ?u32 {
    var lo: usize = 0;
    var hi: usize = item_rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (item_rows[mid].row <= current_row) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return if (lo < item_rows.len) item_rows[lo].row else null;
}

test "transcript presentation depth preserves viewer transitions" {
    try std.testing.expect(std.meta.stringToEnum(Depth, "review") == null);
    const Case = struct {
        from: Depth,
        input: Event,
        expected: Depth,
    };
    const cases = [_]Case{
        .{ .from = .inline_mode, .input = .toggle, .expected = .full },
        .{ .from = .full, .input = .toggle, .expected = .inline_mode },
        .{ .from = .inline_mode, .input = .left, .expected = .inline_mode },
        .{ .from = .full, .input = .left, .expected = .full },
        .{ .from = .inline_mode, .input = .right, .expected = .inline_mode },
        .{ .from = .full, .input = .right, .expected = .full },
    };

    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected,
            case.from.transition(case.input),
        );
    }
}

test "transcript presentation scroll saturates and leaves follow tail" {
    const initial = State{ .scroll_rows = 1 };
    const at_start = initial.scroll(.up, 3);
    try std.testing.expectEqual(@as(u32, 0), at_start.scroll_rows);
    try std.testing.expect(!at_start.follow_tail);

    const near_end = State{ .scroll_rows = std.math.maxInt(u32) - 1 };
    const at_end = near_end.scroll(.down, 3);
    try std.testing.expectEqual(std.math.maxInt(u32), at_end.scroll_rows);
}

test "transcript presentation select_tail goes to the last row over a pending bookmark or anchor" {
    const item_rows = [_]ItemRow{
        .{ .entry_id = 10, .row = 0 },
        .{ .entry_id = 30, .row = 8 },
    };
    const pending = [_]State{
        .{ .scroll_rows = 3, .follow_tail = false, .bookmark_entry_id = 10, .bookmark_pending = true },
        .{ .scroll_rows = 3, .follow_tail = false, .anchor_entry_id = 10, .anchor_pending = true },
        .{ .scroll_rows = 3, .follow_tail = false },
    };
    for (pending) |state| {
        const selected = state.select_tail().select_visual_offset(40, 10, &item_rows);
        try std.testing.expectEqual(@as(u32, 30), selected.offset);
        try std.testing.expect(selected.state.follow_tail);
    }
}

test "transcript presentation deferred full open retains its exact offset" {
    const deferred = (State{
        .depth = .full,
        .scroll_rows = 47,
        .follow_tail = false,
        .bookmark_entry_id = 2,
        .bookmark_intra_row = 7,
    }).defer_full_open();
    try std.testing.expectEqual(Depth.inline_mode, deferred.depth);
    try std.testing.expect(deferred.bookmark_pending);
    try std.testing.expectEqual(@as(?u32, null), deferred.bookmark_entry_id);

    const reopened = deferred.with_depth(.full).select_visual_offset(
        100,
        10,
        &.{},
    );
    try std.testing.expectEqual(@as(u32, 47), reopened.offset);
    try std.testing.expect(!reopened.state.follow_tail);
}

test "transcript presentation clamps bookmarks and selects retained neighbor" {
    const item_rows = [_]ItemRow{
        .{ .entry_id = 10, .row = 1 },
        .{ .entry_id = 30, .row = 8 },
    };
    const clamped = (State{
        .scroll_rows = 4,
        .follow_tail = false,
        .bookmark_entry_id = 10,
        .bookmark_intra_row = 99,
        .bookmark_pending = true,
    }).select_visual_offset(14, 4, &item_rows);
    try std.testing.expectEqual(@as(u32, 7), clamped.offset);

    const neighbor = (State{
        .scroll_rows = 4,
        .follow_tail = false,
        .bookmark_entry_id = 20,
        .bookmark_pending = true,
    }).select_visual_offset(14, 4, &item_rows);
    try std.testing.expectEqual(@as(u32, 1), neighbor.offset);
    try std.testing.expectEqual(@as(?u32, 10), neighbor.state.bookmark_entry_id);

    const following = (State{
        .scroll_rows = 4,
        .follow_tail = false,
        .bookmark_entry_id = 5,
        .bookmark_intra_row = 1,
        .bookmark_pending = true,
    }).select_visual_offset(14, 4, &item_rows);
    try std.testing.expectEqual(@as(u32, 2), following.offset);
    try std.testing.expectEqual(@as(?u32, 10), following.state.bookmark_entry_id);
}

test "transcript presentation pins the reading position to its entry for a rebuilt page" {
    const outgoing = [_]ItemRow{
        .{ .entry_id = 1, .row = 0 },
        .{ .entry_id = 2, .row = 2 },
        .{ .entry_id = 3, .row = 5 },
    };
    // Entry 2 grew by four rows on the rebuilt page.
    const rebuilt = [_]ItemRow{
        .{ .entry_id = 1, .row = 0 },
        .{ .entry_id = 2, .row = 2 },
        .{ .entry_id = 3, .row = 9 },
    };
    // Row 6 is one row into entry 3 on the outgoing page.
    const reading = State{ .depth = .full, .scroll_rows = 6, .follow_tail = false };
    try std.testing.expectEqual(@as(u32, 6), reading.select_visual_offset(20, 4, &rebuilt).offset);
    try std.testing.expectEqual(
        @as(u32, 10),
        reading.pin_reading_position(&outgoing).select_visual_offset(20, 4, &rebuilt).offset,
    );

    const following_tail = State{ .depth = .full };
    try std.testing.expectEqualDeep(following_tail, following_tail.pin_reading_position(&outgoing));
    const queued = State{
        .depth = .full,
        .follow_tail = false,
        .bookmark_entry_id = 2,
        .bookmark_pending = true,
    };
    try std.testing.expectEqualDeep(queued, queued.pin_reading_position(&outgoing));
    const anchored = State{
        .depth = .full,
        .follow_tail = false,
        .anchor_entry_id = 3,
        .anchor_pending = true,
    };
    try std.testing.expectEqualDeep(anchored, anchored.pin_reading_position(&outgoing));
    try std.testing.expectEqualDeep(reading, reading.pin_reading_position(&.{}));

    // A position inside the synthetic full-detail records after the welcome
    // banner keeps its offset instead of snapping back to the banner.
    const with_records = [_]ItemRow{
        .{ .entry_id = 1, .row = 0 },
        .{ .entry_id = 0, .row = 2 },
        .{ .entry_id = 0, .row = 4 },
        .{ .entry_id = 5, .row = 6 },
    };
    const in_records = State{ .depth = .full, .scroll_rows = 5, .follow_tail = false };
    const kept = in_records.pin_reading_position(&with_records);
    try std.testing.expectEqualDeep(in_records, kept);
    try std.testing.expectEqual(@as(u32, 5), kept.select_visual_offset(20, 4, &with_records).offset);
}

test "transcript presentation moves to a pending anchor once and then keeps the scroll offset" {
    const item_rows = [_]ItemRow{
        .{ .entry_id = 1, .row = 0 },
        .{ .entry_id = 2, .row = 6 },
        .{ .entry_id = 3, .row = 12 },
    };
    const pending = State{
        .depth = .full,
        .scroll_rows = 1,
        .follow_tail = false,
        .anchor_entry_id = 2,
        .anchor_pending = true,
    };
    const first = pending.select_visual_offset(40, 4, &item_rows);
    try std.testing.expectEqual(@as(u32, 6), first.offset);
    try std.testing.expect(!first.state.anchor_pending);
    try std.testing.expectEqual(@as(?u32, 2), first.state.anchor_entry_id);

    // The settled anchor keeps its id, but a later frame follows the scroll offset.
    const scrolled = first.state.scroll(.up, 3);
    const later = scrolled.select_visual_offset(40, 4, &item_rows);
    try std.testing.expectEqual(@as(u32, 3), later.offset);

    // A pending anchor that is not on the page leaves the scroll offset alone.
    const missing = State{
        .depth = .full,
        .scroll_rows = 2,
        .follow_tail = false,
        .anchor_entry_id = 9,
        .anchor_pending = true,
    };
    const still_missing = missing.select_visual_offset(40, 4, &[_]ItemRow{});
    try std.testing.expectEqual(@as(u32, 2), still_missing.offset);
    try std.testing.expect(still_missing.state.anchor_pending);

    // A pending anchor without an entry id also leaves the scroll offset alone.
    const no_id = State{
        .depth = .full,
        .scroll_rows = 2,
        .follow_tail = false,
        .anchor_entry_id = null,
        .anchor_pending = true,
    };
    const no_id_selected = no_id.select_visual_offset(40, 4, &item_rows);
    try std.testing.expectEqual(@as(u32, 2), no_id_selected.offset);
    try std.testing.expect(no_id_selected.state.anchor_pending);

    // A pending bookmark wins over a pending anchor, and the anchor stays pending.
    const both = State{
        .depth = .full,
        .scroll_rows = 0,
        .follow_tail = false,
        .anchor_entry_id = 2,
        .anchor_pending = true,
        .bookmark_entry_id = 3,
        .bookmark_pending = true,
    };
    resolve_bookmark_row_calls_in_test.store(0, .monotonic);
    const both_selected = both.select_visual_offset(40, 4, &item_rows);
    try std.testing.expectEqual(@as(usize, 1), resolve_bookmark_row_calls_in_test.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 12), both_selected.offset);
    try std.testing.expect(both_selected.state.anchor_pending);
    try std.testing.expect(!both_selected.state.bookmark_pending);

    // An anchor below the last full screen clamps to it and follows the tail.
    const near_end = State{
        .depth = .full,
        .scroll_rows = 0,
        .follow_tail = false,
        .anchor_entry_id = 3,
        .anchor_pending = true,
    };
    const clamped = near_end.select_visual_offset(14, 4, &item_rows);
    try std.testing.expectEqual(@as(u32, 10), clamped.offset);
    try std.testing.expect(!clamped.state.anchor_pending);
    try std.testing.expect(clamped.state.follow_tail);
}

test "transcript presentation looks up no anchor row on frames after the anchor settles" {
    var item_rows: [4096]ItemRow = undefined;
    for (&item_rows, 0..) |*item, index| item.* = .{ .entry_id = @intCast(index + 1), .row = @intCast(index * 2) };

    const pending = State{
        .depth = .full,
        .scroll_rows = 0,
        .follow_tail = false,
        .anchor_entry_id = 4096,
        .anchor_pending = true,
    };
    resolve_bookmark_row_calls_in_test.store(0, .monotonic);
    const first = pending.select_visual_offset(8192, 40, &item_rows);
    try std.testing.expectEqual(@as(usize, 1), resolve_bookmark_row_calls_in_test.load(.monotonic));
    try std.testing.expect(!first.state.anchor_pending);

    resolve_bookmark_row_calls_in_test.store(0, .monotonic);
    var state = first.state;
    for (0..8) |_| {
        state = state.scroll(.up, 3).select_visual_offset(8192, 40, &item_rows).state;
    }
    try std.testing.expectEqual(@as(usize, 0), resolve_bookmark_row_calls_in_test.load(.monotonic));
}

test "transcript presentation selects offsets on two threads at once" {
    // The UI thread and the full transcript worker both select offsets.
    const item_rows = [_]ItemRow{
        .{ .entry_id = 1, .row = 0 },
        .{ .entry_id = 2, .row = 10 },
        .{ .entry_id = 3, .row = 20 },
    };
    const pending = State{
        .depth = .full,
        .scroll_rows = 0,
        .follow_tail = false,
        .anchor_entry_id = 2,
        .anchor_pending = true,
    };
    const rounds = 20_000;
    const Worker = struct {
        fn run(state: State, rows: []const ItemRow, offset_out: *u32) void {
            for (0..rounds) |_| offset_out.* = state.select_visual_offset(40, 4, rows).offset;
        }
    };
    resolve_bookmark_row_calls_in_test.store(0, .monotonic);
    var thread_offset: u32 = 0;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ pending, &item_rows, &thread_offset });
    var own_offset: u32 = 0;
    Worker.run(pending, &item_rows, &own_offset);
    thread.join();
    try std.testing.expectEqual(@as(u32, 10), own_offset);
    try std.testing.expectEqual(@as(u32, 10), thread_offset);
    try std.testing.expectEqual(@as(usize, 2 * rounds), resolve_bookmark_row_calls_in_test.load(.monotonic));
}

test "transcript presentation snapshot round trips all state" {
    const state = State{
        .depth = .full,
        .scroll_rows = 7,
        .follow_tail = false,
        .anchor_entry_id = 11,
        .anchor_pending = true,
        .bookmark_entry_id = 12,
        .bookmark_command_line = .{ .owner_entry_id = 7, .record_ordinal = 20 },
        .bookmark_intra_row = 2,
        .bookmark_pending = true,
        .projection_cols = 40,
    };
    try std.testing.expectEqualDeep(state, State.from_snapshot(state.snapshot()));
}

test "transcript presentation pins reading position to a command output line across consolidation" {
    const outgoing = [_]ItemRow{
        .{ .entry_id = 7, .row = 18 },
        .{ .entry_id = 8, .row = 28, .command_line = .{ .owner_entry_id = 7, .record_ordinal = 0 } },
        .{ .entry_id = 28, .row = 48, .command_line = .{ .owner_entry_id = 7, .record_ordinal = 20 } },
        .{ .entry_id = 29, .row = 49, .command_line = .{ .owner_entry_id = 7, .record_ordinal = 21 } },
    };
    // Consolidated block has a 1-row shorter header and no live entry 28.
    const rebuilt = [_]ItemRow{
        .{ .entry_id = 7, .row = 18 },
        .{ .entry_id = 7, .row = 27, .command_line = .{ .owner_entry_id = 7, .record_ordinal = 0 } },
        .{ .entry_id = 7, .row = 47, .command_line = .{ .owner_entry_id = 7, .record_ordinal = 20 } },
        .{ .entry_id = 7, .row = 48, .command_line = .{ .owner_entry_id = 7, .record_ordinal = 21 } },
    };
    const reading = State{ .depth = .full, .scroll_rows = 48, .follow_tail = false };
    const selected = reading.pin_reading_position(&outgoing).select_visual_offset(187, 30, &rebuilt);
    try std.testing.expectEqual(@as(u32, 47), selected.offset);
    try std.testing.expect(!selected.state.follow_tail);
    try std.testing.expectEqual(
        @as(?CommandLineBookmark, .{ .owner_entry_id = 7, .record_ordinal = 20 }),
        selected.state.bookmark_command_line,
    );
}

test "transcript presentation page end lands an entry's end at the bottom of the view" {
    // A note (rows 0-1), a command (rows 2-401) whose trimmed row 50 the
    // page does not draw, and a note after it (rows 402-404).
    const item_rows = [_]ItemRow{
        .{ .entry_id = 40, .row = 0 },
        .{ .entry_id = 41, .row = 2 },
        .{ .entry_id = 41, .row = 3, .command_line = .{ .owner_entry_id = 41, .record_ordinal = 1 } },
        .{ .entry_id = 60, .row = 402 },
    };
    const full = State{ .depth = .full };
    const trimmed = full.select_page_end(50).select_visual_offset(405, 30, &item_rows);
    try std.testing.expectEqual(@as(u32, 402 - 30), trimmed.offset);
    try std.testing.expect(!trimmed.state.bookmark_at_end);
    try std.testing.expect(!trimmed.state.bookmark_pending);
    try std.testing.expectEqual(@as(u32, 405 - 30), full.select_page_end(60).select_visual_offset(405, 30, &item_rows).offset);
    try std.testing.expectEqual(@as(u32, 0), full.select_page_end(40).select_visual_offset(405, 30, &item_rows).offset);
    // A page boundary lands an entry's start at the top instead.
    try std.testing.expectEqual(@as(u32, 2), full.select_page_boundary(50).select_visual_offset(405, 30, &item_rows).offset);
}

test "transcript presentation page end ends at an entry that draws no rows" {
    // Entry 41 draws nothing, so the command after it starts on its row.
    const item_rows = [_]ItemRow{
        .{ .entry_id = 40, .row = 0 },
        .{ .entry_id = 41, .row = 40 },
        .{ .entry_id = 42, .row = 40 },
        .{ .entry_id = 42, .row = 41, .command_line = .{ .owner_entry_id = 42, .record_ordinal = 1 } },
        .{ .entry_id = 60, .row = 402 },
    };
    const full = State{ .depth = .full };
    try std.testing.expectEqual(@as(u32, 40 - 30), full.select_page_end(41).select_visual_offset(405, 30, &item_rows).offset);
    try std.testing.expectEqual(@as(u32, 402 - 30), full.select_page_end(42).select_visual_offset(405, 30, &item_rows).offset);
}

test "transcript presentation scroll drops a page end that a resize would land on later" {
    const item_rows = [_]ItemRow{
        .{ .entry_id = 40, .row = 0 },
        .{ .entry_id = 41, .row = 2 },
        .{ .entry_id = 60, .row = 402 },
    };
    const opened = (State{ .depth = .full }).prepare_projection(80);
    // The person scrolls before the page lands, then the terminal resizes.
    const scrolled = opened.select_page_end(41).scroll(.down, 3);
    try std.testing.expect(!scrolled.bookmark_at_end);
    const resized = scrolled.prepare_projection(100);
    try std.testing.expect(resized.bookmark_pending);
    try std.testing.expectEqual(@as(u32, 2), resized.select_visual_offset(405, 30, &item_rows).offset);
}

test "transcript presentation resolve_command_line_row falls back to preceding ordinal or entry bookmark" {
    const preceding_rows = [_]ItemRow{
        .{ .entry_id = 7, .row = 18 },
        .{ .entry_id = 7, .row = 36, .command_line = .{ .owner_entry_id = 7, .record_ordinal = 18 } },
        .{ .entry_id = 7, .row = 43, .command_line = .{ .owner_entry_id = 7, .record_ordinal = 25 } },
    };
    const preceding_state = State{
        .depth = .full,
        .bookmark_entry_id = 28,
        .bookmark_command_line = .{ .owner_entry_id = 7, .record_ordinal = 20 },
        .bookmark_pending = true,
        .follow_tail = false,
    };
    const from_preceding = preceding_state.select_visual_offset(100, 12, &preceding_rows);
    try std.testing.expectEqual(@as(u32, 36), from_preceding.offset);

    const missing_rows = [_]ItemRow{
        .{ .entry_id = 7, .row = 18 },
        .{ .entry_id = 7, .row = 30, .command_line = .{ .owner_entry_id = 7, .record_ordinal = 25 } },
        .{ .entry_id = 9, .row = 45, .command_line = .{ .owner_entry_id = 9, .record_ordinal = 20 } },
        .{ .entry_id = 28, .row = 60 },
    };
    const from_entry_fallback = preceding_state.select_visual_offset(100, 12, &missing_rows);
    try std.testing.expectEqual(@as(u32, 60), from_entry_fallback.offset);
}

test "transcript presentation bookmark skips synthetic id-0 full-detail records" {
    const item_rows = [_]ItemRow{
        .{ .entry_id = 0, .row = 1 },
        .{ .entry_id = 0, .row = 4 },
        .{ .entry_id = 10, .row = 8 },
    };
    const selected = (State{}).select_visual_offset(14, 4, &item_rows);
    try std.testing.expectEqual(@as(?u32, 10), selected.state.bookmark_entry_id);

    const records_only = [_]ItemRow{.{ .entry_id = 0, .row = 1 }};
    const degenerate = (State{}).select_visual_offset(8, 4, &records_only);
    try std.testing.expectEqual(@as(?u32, 0), degenerate.state.bookmark_entry_id);
}
