//! What fx's shadow proves about the terminal's screen when a frame starts:
//! how many rows, from the transcript area's top down, hold the flow's rows
//! after the ledger, cell for cell (`tests/tla/screen_proof/ScreenProof.tla`
//! Trust). fx keeps nothing about the screen between frames; each frame asks
//! the shadow again. A row in the run holds the same cells as the flow's row,
//! so a scroll that pushes it writes the right row to scrollback, and a row
//! the shadow cannot prove only costs a repaint.

const std = @import("std");
const builtin = @import("builtin");
const vt = @import("../../core/terminal/engine.zig");
const frame_surface = @import("../render_engine/frame_surface.zig");

const Allocator = std.mem.Allocator;

/// The flow's rows from the ledger row on, as the append writes them.
pub const Expected = struct {
    /// The append's own bytes for the rows, from the first row's first
    /// column, with the presentation state the flow has there.
    wire: []const u8,
    /// How many flow rows `wire` holds. No row past them is in the run, also
    /// when the screen's next row is as blank as a row past the flow.
    rows: u16,
    /// How the frame shows the cells fx owns; the rows are compared as the
    /// frame shows them.
    presentation: frame_surface.FramePresentation = .styled,
};

/// A bug a test plants in the run, so that it can show its laws catch it
/// (`src/ui/resize_tests.zig`).
pub const TestPlant = enum {
    none,
    /// A run one row longer than the shadow shows.
    one_row_too_many,
    /// Every row trusted, without a look at the shadow: trust by identity.
    every_row,
};

pub var test_plant: if (builtin.is_test) TestPlant else void = if (builtin.is_test) .none else {};

/// The run: the rows of `shadow` from `area_top` down that hold the rows of
/// `expected`, in order. It stops at `stale_from`, the first row where the
/// shadow is known not to follow the terminal (a repaint owed for a shadow
/// that failed to feed, or for an external clear; `ScreenProof.tla`
/// ShadowDiverges). `area_top` is 1-based.
pub fn run(alloc: Allocator, shadow: *const vt.Grid, expected: Expected, area_top: u16, stale_from: u16) !u16 {
    if (expected.rows == 0 or area_top == 0 or area_top > shadow.rows or stale_from <= area_top) return 0;
    const limit = @min(@min(expected.rows, shadow.rows - area_top + 1), stale_from - area_top);
    if (builtin.is_test and test_plant == .every_row) return limit;
    var grid = try expectedGrid(alloc, shadow.cols, expected);
    defer grid.deinit();
    var rows: u16 = 0;
    while (rows < limit and vt.Grid.rowsMatchAt(grid, rows + 1, shadow.*, area_top + rows)) rows += 1;
    if (builtin.is_test and test_plant == .one_row_too_many) return @min(rows + 1, limit);
    return rows;
}

/// What a recovering frame knows when it decides whether its screen follows
/// its progress, so that it may scroll from there.
pub const ProgressFacts = struct {
    /// Rows behind the live view are owed: no scroll from the progress
    /// writes them.
    owes_rows_behind_view: bool,
    /// The run the shadow proves from the progress, at the area's top.
    proven_run: u16,
    /// The rows the frame would scroll from the progress.
    planned_rows: u32,
    /// The flow has a row at the progress.
    rows_after_progress: bool,
    /// An append from the end of the run writes the rows after it before
    /// the scroll pushes them.
    append_writes_unproven_rows: bool,
    /// The committed transcript area's rows.
    area_rows: u16,
    /// Every area row under the run shows no character.
    unwritten_under_run: bool,
};

/// A bug a test plants in `screenFollowsProgress`.
pub const TestPlantFollows = enum {
    none,
    /// Without an append, a run one row short of the planned rows is enough.
    planned_short_one,
    /// A recovery that scrolls from its progress plans one row more than
    /// the flow has after it (`TranscriptRuntime`'s recovering plan).
    scroll_past_flow,
};

pub var test_plant_follows: if (builtin.is_test) TestPlantFollows else void = if (builtin.is_test) .none else {};

/// Whether the screen follows the recovery's progress, so that a scroll from
/// there pushes only rows the shadow proves, then rows an append writes
/// first (`tests/tla/screen_proof/ScreenProof.tla` FrameOps). Without an
/// append the scroll pushes the rows on screen as they are, so it needs every
/// one of them proven. With one, the run need only show that the screen is
/// at the progress: it fills the planned rows or the area, or every area row
/// under it is still blank, as a write of no byte leaves it. One blank or
/// repeated row that equals the progress's row over another view's rows does
/// neither, and trusting it would frame without end.
pub fn screenFollowsProgress(facts: ProgressFacts) bool {
    if (facts.owes_rows_behind_view) return false;
    const plant = if (builtin.is_test) test_plant_follows else TestPlantFollows.none;
    const needed: u32 = if (!facts.append_writes_unproven_rows)
        if (plant == .planned_short_one) facts.planned_rows -| 1 else facts.planned_rows
    else if (facts.unwritten_under_run and facts.proven_run > 0)
        facts.proven_run
    else
        @min(facts.planned_rows, facts.area_rows);
    return facts.proven_run >= @max(needed, @intFromBool(facts.rows_after_progress));
}

test "a screen follows the progress with an append once its run fills the area or the rows under it are unwritten" {
    const base: ProgressFacts = .{
        .owes_rows_behind_view = false,
        .proven_run = 1,
        .planned_rows = 2,
        .rows_after_progress = true,
        .append_writes_unproven_rows = true,
        .area_rows = 4,
        .unwritten_under_run = true,
    };
    // A write of no byte left the progress's row and blank rows under it.
    try std.testing.expect(screenFollowsProgress(base));
    // Another view's row under the one proven row.
    var other_view = base;
    other_view.unwritten_under_run = false;
    try std.testing.expect(!screenFollowsProgress(other_view));
    // The run fills the planned rows.
    var filled = other_view;
    filled.proven_run = 2;
    try std.testing.expect(screenFollowsProgress(filled));
    // More rows planned than the area holds: the run fills the area.
    var oversized = other_view;
    oversized.planned_rows = 9;
    oversized.proven_run = 4;
    try std.testing.expect(screenFollowsProgress(oversized));
    oversized.proven_run = 3;
    try std.testing.expect(!screenFollowsProgress(oversized));
    // No row proven at the progress.
    var none = base;
    none.proven_run = 0;
    try std.testing.expect(!screenFollowsProgress(none));
    // Rows behind the live view are owed.
    var owed = filled;
    owed.owes_rows_behind_view = true;
    try std.testing.expect(!screenFollowsProgress(owed));
}

test "a screen follows the progress without an append only when every planned row is proven" {
    const facts: ProgressFacts = .{
        .owes_rows_behind_view = false,
        .proven_run = 4,
        .planned_rows = 5,
        .rows_after_progress = true,
        .append_writes_unproven_rows = false,
        .area_rows = 4,
        .unwritten_under_run = true,
    };
    // One row short of the planned rows, even with blank rows under the run.
    try std.testing.expect(!screenFollowsProgress(facts));
    var all = facts;
    all.proven_run = 5;
    try std.testing.expect(screenFollowsProgress(all));
}

/// The rows of `expected` as a terminal `cols` wide shows them, from its
/// first row.
pub fn expectedGrid(alloc: Allocator, cols: u16, expected: Expected) !vt.Grid {
    // The flow rows and one row under them, so the line feed after the
    // last row does not scroll the grid.
    const grid_rows = std.math.add(u16, expected.rows, 1) catch return error.ScreenProofTooManyRows;
    var grid = try vt.Grid.init(alloc, cols, grid_rows);
    errdefer grid.deinit();
    // The append turns autowrap on before its document, so a line longer
    // than the width wraps here as it did on the terminal.
    grid.autowrap = true;
    // A string control, marks or a link past the engine's limits are left
    // out, as the terminal and fx's own transcript grids leave them out, so
    // a row that holds one is compared, not refused.
    grid.over_limit = .drop;
    try grid.feed(expected.wire);
    for (grid.cells) |*cell| cell.style = frame_surface.presentedStyle(expected.presentation, cell.style);
    return grid;
}

test "the expected grid leaves out marks past the engine's limit, as the terminal does" {
    const alloc = std.testing.allocator;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(alloc);
    try wire.append(alloc, 'a');
    for (0..40) |_| try wire.appendSlice(alloc, "\u{0301}");
    try wire.append(alloc, 'b');
    var grid = try expectedGrid(alloc, 10, .{ .wire = wire.items, .rows = 1 });
    defer grid.deinit();
    try std.testing.expectEqual(@as(u21, 'a'), grid.cellAt(1, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'b'), grid.cellAt(1, 2).?.codepoint);
}

const no_stale_row = std.math.maxInt(u16);

fn testShadow(cols: u16, rows: u16, bytes: []const u8) !vt.Grid {
    var grid = try vt.Grid.init(std.testing.allocator, cols, rows);
    errdefer grid.deinit();
    try grid.feed(bytes);
    return grid;
}

test "the run holds every row the shadow shows as the flow's rows" {
    var shadow = try testShadow(10, 5, "\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hthree\x1b[5;1H> draft");
    defer shadow.deinit();
    const expected: Expected = .{ .wire = "one\r\ntwo\r\nthree\r\n", .rows = 3 };
    try std.testing.expectEqual(@as(u16, 3), try run(std.testing.allocator, &shadow, expected, 1, no_stale_row));
}

test "the run stops at the first row whose cells differ, by text or by style" {
    var text = try testShadow(10, 4, "\x1b[1;1Hone\x1b[2;1Htwx\x1b[3;1Hthree");
    defer text.deinit();
    const expected: Expected = .{ .wire = "one\r\ntwo\r\nthree\r\n", .rows = 3 };
    try std.testing.expectEqual(@as(u16, 1), try run(std.testing.allocator, &text, expected, 1, no_stale_row));

    var style = try testShadow(10, 4, "\x1b[1;1Hone\x1b[2;1H\x1b[1mtwo\x1b[0m\x1b[3;1Hthree");
    defer style.deinit();
    try std.testing.expectEqual(@as(u16, 1), try run(std.testing.allocator, &style, expected, 1, no_stale_row));
}

test "the run counts no row past the flow, even a blank one" {
    var shadow = try testShadow(10, 5, "\x1b[1;1Hone");
    defer shadow.deinit();
    const expected: Expected = .{ .wire = "one\r\n", .rows = 1 };
    try std.testing.expectEqual(@as(u16, 1), try run(std.testing.allocator, &shadow, expected, 1, no_stale_row));
    const none: Expected = .{ .wire = "", .rows = 0 };
    try std.testing.expectEqual(@as(u16, 0), try run(std.testing.allocator, &shadow, none, 1, no_stale_row));
}

test "the run starts at the area's top row and ends at the screen's last row" {
    var shadow = try testShadow(10, 4, "\x1b[1;1H$ shell\x1b[2;1Hone\x1b[3;1Htwo\x1b[4;1Hthree");
    defer shadow.deinit();
    const expected: Expected = .{ .wire = "one\r\ntwo\r\nthree\r\nfour\r\n", .rows = 4 };
    try std.testing.expectEqual(@as(u16, 3), try run(std.testing.allocator, &shadow, expected, 2, no_stale_row));
    try std.testing.expectEqual(@as(u16, 0), try run(std.testing.allocator, &shadow, expected, 5, no_stale_row));
}

test "a line wider than the screen matches the rows the terminal wrapped it to" {
    // The shadow got the rows by cursor moves; the append writes the line
    // whole and the terminal wraps it.
    var shadow = try testShadow(8, 4, "\x1b[1;1Habcdefgh\x1b[2;1Hij\x1b[3;1Hnext");
    defer shadow.deinit();
    shadow.autowrap = false;
    const expected: Expected = .{ .wire = "abcdefghij\r\nnext\r\n", .rows = 3 };
    try std.testing.expectEqual(@as(u16, 3), try run(std.testing.allocator, &shadow, expected, 1, no_stale_row));
}

test "wide characters and colors that span rows match cell for cell" {
    var shadow = try testShadow(12, 3, "\x1b[1;1H\x1b[38;5;81m\xe7\x95\x8c\xe7\x95\x8c blue\x1b[2;1Hstill\x1b[0m plain");
    defer shadow.deinit();
    const expected: Expected = .{ .wire = "\x1b[38;5;81m\xe7\x95\x8c\xe7\x95\x8c blue\r\nstill\x1b[0m plain\r\n", .rows = 2 };
    try std.testing.expectEqual(@as(u16, 2), try run(std.testing.allocator, &shadow, expected, 1, no_stale_row));
}

test "no row is in the run from the first row the shadow does not follow" {
    var shadow = try testShadow(10, 5, "\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hthree");
    defer shadow.deinit();
    const expected: Expected = .{ .wire = "one\r\ntwo\r\nthree\r\n", .rows = 3 };
    try std.testing.expectEqual(@as(u16, 1), try run(std.testing.allocator, &shadow, expected, 1, 2));
    try std.testing.expectEqual(@as(u16, 0), try run(std.testing.allocator, &shadow, expected, 1, 1));
}
