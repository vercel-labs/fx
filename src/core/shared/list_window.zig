const std = @import("std");

pub const default_max_picker_rows: u16 = 6;

pub const Window = struct {
    start: usize,
    end: usize,
};

pub fn centered(count: usize, selected: usize, max_rows: u16) Window {
    if (count == 0 or max_rows == 0) return .{ .start = 0, .end = 0 };
    const rows: usize = max_rows;
    if (count <= rows) return .{ .start = 0, .end = count };

    var start = if (selected >= rows / 2) selected - rows / 2 else 0;
    if (start + rows > count) start = count - rows;
    return .{ .start = start, .end = start + rows };
}

pub fn edgeFromSelection(count: usize, selected: usize, max_rows: u16) Window {
    if (count == 0 or max_rows == 0) return .{ .start = 0, .end = 0 };
    const rows: usize = max_rows;
    if (count <= rows) return .{ .start = 0, .end = count };

    const start = if (selected >= rows) selected - rows + 1 else 0;
    return .{ .start = start, .end = @min(start + rows, count) };
}

pub fn edgeFromStart(count: usize, start: usize, max_rows: u16) Window {
    if (count == 0 or max_rows == 0) return .{ .start = 0, .end = 0 };
    const rows: usize = max_rows;
    if (count <= rows) return .{ .start = 0, .end = count };

    const clamped_start = @min(start, count - rows);
    return .{ .start = clamped_start, .end = clamped_start + rows };
}

/// Moves a picker selection by `delta`, wrapping at both ends, and scrolls the
/// window to keep it visible.
pub fn advanceSelection(index: *usize, window_start: *usize, count: usize, delta: i32) void {
    advanceSelectionWithin(index, window_start, count, delta, default_max_picker_rows);
}

/// `advanceSelection` for a picker that shows up to `max_rows` rows. The move
/// starts from the window those rows draw, which differs from `window_start`
/// when it was set for more rows, so the list does not jump on the first move.
pub fn advanceSelectionWithin(index: *usize, window_start: *usize, count: usize, delta: i32, max_rows: u16) void {
    if (count == 0) return;
    window_start.* = updateEdgeStart(window_start.*, count, index.* % count, max_rows);
    const current: i32 = @intCast(index.* % count);
    var next = current + delta;
    if (next < 0) next = @as(i32, @intCast(count)) - 1;
    if (next >= @as(i32, @intCast(count))) next = 0;
    index.* = @intCast(next);
    window_start.* = updateEdgeStart(window_start.*, count, index.*, max_rows);
}

/// Rows left for items when a list of `count` gets `rows` and, if it
/// overflows, gives one of them to a "↓ N more" row.
pub fn visibleRowsWithMore(count: usize, rows: u16) u16 {
    if (count > rows and rows > 1) return rows - 1;
    return @intCast(@min(count, rows));
}

pub fn updateEdgeStart(current_start: usize, count: usize, selected: usize, max_rows: u16) usize {
    if (count == 0 or max_rows == 0) return 0;
    const rows: usize = max_rows;
    if (count <= rows) return 0;

    const clamped_selected = @min(selected, count - 1);
    var start = @min(current_start, count - rows);
    if (clamped_selected < start) {
        start = clamped_selected;
    } else if (clamped_selected >= start + rows) {
        start = clamped_selected - rows + 1;
    }
    return start;
}

test "selection scrolls only past the picker's own row count" {
    var index: usize = 0;
    var start: usize = 0;
    const rows: u16 = 10;
    for (0..9) |_| advanceSelectionWithin(&index, &start, 30, 1, rows);
    try std.testing.expectEqual(@as(usize, 9), index);
    try std.testing.expectEqual(@as(usize, 0), start);
    advanceSelectionWithin(&index, &start, 30, 1, rows);
    try std.testing.expectEqual(@as(usize, 10), index);
    try std.testing.expectEqual(@as(usize, 1), start);
    // Other pickers keep six rows.
    index = 0;
    start = 0;
    for (0..6) |_| advanceSelection(&index, &start, 30, 1);
    try std.testing.expectEqual(@as(usize, 1), start);
}

test "a window set for six rows moves from the three rows a short terminal draws" {
    // Opened on the fifth item with six rows: the window starts at 0, and
    // three rows draw it from 2.
    var index: usize = 4;
    var start = updateEdgeStart(0, 10, index, 6);
    try std.testing.expectEqual(@as(usize, 0), start);
    try std.testing.expectEqual(@as(usize, 2), updateEdgeStart(start, 10, index, 3));
    // Up keeps the selection inside the drawn window, so it stays.
    advanceSelectionWithin(&index, &start, 10, -1, 3);
    try std.testing.expectEqual(@as(usize, 3), index);
    try std.testing.expectEqual(@as(usize, 2), start);
}

test "edge window start lets selection move back up before reverse scrolling" {
    const rows: u16 = 6;

    var start = updateEdgeStart(0, 11, 5, rows);
    try std.testing.expectEqual(@as(usize, 0), start);
    try std.testing.expectEqual(@as(usize, 5), 5 - start);

    start = updateEdgeStart(start, 11, 6, rows);
    try std.testing.expectEqual(@as(usize, 1), start);
    try std.testing.expectEqual(@as(usize, 5), 6 - start);

    start = updateEdgeStart(start, 11, 5, rows);
    try std.testing.expectEqual(@as(usize, 1), start);
    try std.testing.expectEqual(@as(usize, 4), 5 - start);
}

test "a list that overflows gives one row to its more row" {
    try std.testing.expectEqual(@as(u16, 5), visibleRowsWithMore(40, 6));
    try std.testing.expectEqual(@as(u16, 6), visibleRowsWithMore(6, 6));
    try std.testing.expectEqual(@as(u16, 3), visibleRowsWithMore(3, 6));
    try std.testing.expectEqual(@as(u16, 1), visibleRowsWithMore(40, 1));
}
