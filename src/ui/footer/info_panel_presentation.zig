//! A read-only panel in the footer, such as `/status` and `/permissions`
//! open: a title, then one line per row with its label and value. A list's
//! entries follow its labeled row as bullets under the value. A value too
//! long for its column continues on the next lines, under the value, so
//! nothing is cut off; when the lines do not all fit, ↑↓ scrolls them.

const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const info_panel = @import("../../core/input/info_panel.zig");
const menu_header = @import("menu_header.zig");
const picker_presentation = @import("picker_presentation.zig");
const render_input = @import("render_input.zig");
const row_text = @import("row_text.zig");
const ui_render = @import("../render.zig");

const Allocator = std.mem.Allocator;
const Projection = render_input.InfoPanelProjection;
const Row = info_panel.Row;

const indent: usize = 2;
const column_gap: usize = 4;
/// The narrowest value column a terminal gets before the gap shrinks.
const min_value_width: usize = 24;
/// The title and the blank row under it.
const header_rows: u16 = 2;
/// What starts a list entry, and the indent of its wrapped lines.
const bullet = "• ";
const bullet_width: usize = 2;

/// Rows the panel asks for: its header and every line. A panel with no
/// columns draws nothing (`composeRow`), so it needs no rows.
pub fn desiredRowCount(projection: Projection, width: u16) u16 {
    if (width == 0) return 0;
    return std.math.cast(u16, header_rows + lineCount(projection.rows, width)) orelse std.math.maxInt(u16);
}

/// Rows the footer gives the panel in a terminal of `terminal_rows`. Like the
/// inline pickers, the panel leaves the end of the transcript in view and
/// scrolls instead. A panel that covered the turn in progress would hide it,
/// and output written while the panel was open could lose the rows it covered.
pub fn footerRows(projection: Projection, width: u16, terminal_rows: u16) u16 {
    return picker_presentation.inlinePickerRowBudgetCapped(terminal_rows, 0, 0, desiredRowCount(projection, width));
}

/// Lines that fit in the `visible_rows` the footer gives the panel.
pub fn visibleLineCount(visible_rows: u16) usize {
    return visible_rows -| headerRowsFor(visible_rows);
}

/// Whether the panel's lines do not all fit in its footer rows, so ↑↓
/// scrolls them.
pub fn overflows(projection: Projection, width: u16, terminal_rows: u16) bool {
    return lineCount(projection.rows, width) > visibleLineCount(footerRows(projection, width, terminal_rows));
}

/// The panel's lines at `width`, each row's value wrapped under its column.
/// A panel with no columns draws no line, so it has none to scroll.
pub fn lineCount(rows: []const Row, width: u16) usize {
    if (width == 0) return 0;
    const value_width = valueWidth(rows, width);
    var count: usize = 0;
    for (rows) |row| count += wrappedLineCount(row.value, textWidth(row, value_width));
    return count;
}

pub fn composeRow(
    alloc: Allocator,
    projection: Projection,
    row_index: u16,
    visible_rows: u16,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width == 0 or row_index >= visible_rows) return row;
    const header = headerRowsFor(visible_rows);
    if (row_index < header) {
        if (row_index == 0) return menu_header.compose(alloc, .{ .title = projection.title }, width);
        return row;
    }

    const total = lineCount(projection.rows, width);
    const visible = visibleLineCount(visible_rows);
    const start = @min(projection.scroll, total -| visible);
    const wanted = start + (row_index - header);
    const value_col = valueColumn(projection.rows, width);
    const value_width = valueWidth(projection.rows, width);

    var line: usize = 0;
    for (projection.rows) |panel_row| {
        const text_width = textWidth(panel_row, value_width);
        var rest = panel_row.value;
        var first = true;
        while (first or rest.len > 0) : (first = false) {
            const cut = nextBreak(rest, text_width);
            if (line == wanted) {
                const lead = if (!panel_row.item) "" else if (first) bullet else "  ";
                try composeLine(alloc, &row, if (first) panel_row.label else "", lead, rest[0..cut.end], value_col, width);
                return row;
            }
            rest = rest[cut.next..];
            line += 1;
        }
    }
    return row;
}

fn composeLine(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    label: []const u8,
    lead: []const u8,
    value: []const u8,
    value_col: usize,
    width: u16,
) !void {
    const total_width: usize = width;
    try row.appendSlice(alloc, ui_render.system_notice_label_style);
    try row_text.appendClipped(alloc, row, "  ", width);
    try row_text.appendSingleLineEllipsized(alloc, row, label, value_col -| indent -| 1);
    try row.appendSlice(alloc, ui_render.reset_style);
    const used = display_width.visibleWidthIgnoringAnsi(row.items);
    if (used >= total_width or value_col >= total_width) return;
    try row.appendNTimes(alloc, ' ', value_col -| used);
    try row.appendSlice(alloc, ui_render.dim_style);
    const room = total_width - value_col;
    try row_text.appendSingleLineEllipsized(alloc, row, lead, room);
    try row_text.appendSingleLineEllipsized(alloc, row, value, room -| display_width.visibleWidth(lead));
    try row.appendSlice(alloc, ui_render.reset_style);
}

/// The title and its blank row while they leave room for a line; just the
/// title when only a little does; none in a footer of one row.
fn headerRowsFor(visible_rows: u16) u16 {
    if (visible_rows > header_rows + 1) return header_rows;
    return @intFromBool(visible_rows > 1);
}

fn valueColumn(rows: []const Row, width: u16) usize {
    var longest: usize = 0;
    for (rows) |row| longest = @max(longest, display_width.visibleWidth(row.label));
    const total_width: usize = width;
    const roomy = indent + longest + column_gap;
    if (roomy + min_value_width <= total_width) return roomy;
    return @min(indent + longest + 2, total_width);
}

fn valueWidth(rows: []const Row, width: u16) usize {
    return @max(@as(usize, width) -| valueColumn(rows, width), 1);
}

/// The columns `row`'s text may take on each of its lines: the value's,
/// less a list entry's bullet.
fn textWidth(row: Row, value_width: usize) usize {
    return if (row.item) @max(value_width -| bullet_width, 1) else value_width;
}

fn wrappedLineCount(value: []const u8, text_width: usize) usize {
    var rest = value;
    var count: usize = 0;
    while (true) {
        count += 1;
        const cut = nextBreak(rest, text_width);
        rest = rest[cut.next..];
        if (rest.len == 0) return count;
    }
}

const Break = struct {
    /// The end of this line.
    end: usize,
    /// Where the next line starts.
    next: usize,
};

/// Where the first line of `text` ends when it may take `width` columns: at
/// the last space that fits, or after the last `/`, so a path breaks between
/// its folders, or else where the columns run out. A line broken at a space
/// ends at its last word, before the whole run of spaces, and the next line
/// starts after that run, at the value column. A line always takes at least
/// one character, and a line of only spaces keeps them. A line broken at a
/// space never fills its columns, so a full line is always one broken inside
/// a word.
fn nextBreak(text: []const u8, width: usize) Break {
    if (display_width.visibleWidth(text) <= width) return .{ .end = text.len, .next = text.len };
    var col: usize = 0;
    var index: usize = 0;
    var last_space: ?usize = null;
    var last_slash: ?usize = null;
    while (index < text.len) {
        const len = display_width.decodeNextRune(text, index).len;
        const rune_width = display_width.visibleWidth(text[index .. index + len]);
        if (col + rune_width > width) break;
        if (text[index] == ' ') last_space = index;
        if (text[index] == '/') last_slash = index + 1;
        col += rune_width;
        index += len;
    }
    if (index == 0) {
        const len = display_width.decodeNextRune(text, 0).len;
        return .{ .end = len, .next = skipSpaces(text, len) };
    }
    if (last_space) |space| {
        if (space > 0) {
            const run_start = spaceRunStart(text, space);
            return .{
                .end = if (run_start > 0) run_start else space,
                .next = skipSpaces(text, space + 1),
            };
        }
    }
    if (last_slash) |slash| return .{ .end = slash, .next = skipSpaces(text, slash) };
    return .{ .end = index, .next = skipSpaces(text, index) };
}

/// The first space of the run of spaces that ends at `space`.
fn spaceRunStart(text: []const u8, space: usize) usize {
    var run_start = space;
    while (run_start > 0 and text[run_start - 1] == ' ') run_start -= 1;
    return run_start;
}

fn skipSpaces(text: []const u8, index: usize) usize {
    var after = index;
    while (after < text.len and text[after] == ' ') after += 1;
    return after;
}

test "a panel value cut at a run of spaces ends at its last word and starts its next line after the run" {
    const Case = struct { text: []const u8, width: usize, first: []const u8, rest: []const u8 };
    const cases = [_]Case{
        // The run crosses the cut.
        .{ .text = "aaaa  bbbb", .width = 5, .first = "aaaa", .rest = "bbbb" },
        // The run fits, and the next word does not.
        .{ .text = "aaaa   bbbb", .width = 6, .first = "aaaa", .rest = "bbbb" },
        // A word fills the line, and a run follows it.
        .{ .text = "aaaaa  bbbb", .width = 5, .first = "aaaaa", .rest = "bbbb" },
        // A run at the end leaves no line of only spaces.
        .{ .text = "aaaa   ", .width = 5, .first = "aaaa", .rest = "" },
        // A line of only spaces keeps them.
        .{ .text = "   bbbbbbbb", .width = 5, .first = "  ", .rest = "bbbbbbbb" },
        // A path still breaks after its last `/`, and a run after it does not
        // start the next line.
        .{ .text = "/tmp/aaaa/bbbb", .width = 10, .first = "/tmp/aaaa/", .rest = "bbbb" },
        .{ .text = "/tmp/aaaa/  bbbb", .width = 10, .first = "/tmp/aaaa/", .rest = "bbbb" },
        // A character wider than the line still takes it alone, and a run
        // after it does not start the next line.
        .{ .text = "\u{754c}  bb", .width = 1, .first = "\u{754c}", .rest = "bb" },
    };
    for (cases) |case| {
        const cut = nextBreak(case.text, case.width);
        try std.testing.expectEqualStrings(case.first, case.text[0..cut.end]);
        try std.testing.expectEqualStrings(case.rest, case.text[cut.next..]);
    }
}

test "a panel value with runs of spaces draws no blank line and no shifted line" {
    const Case = struct { value: []const u8, width: usize, lines: []const []const u8 };
    const cases = [_]Case{
        .{ .value = "aaaa  bbbb  cccc  dddd  eeee", .width = 11, .lines = &.{ "aaaa  bbbb", "cccc  dddd", "eeee" } },
        .{ .value = "aaaa   bbbb   cccc   dddd", .width = 5, .lines = &.{ "aaaa", "bbbb", "cccc", "dddd" } },
        .{ .value = "aaaa   bbbb   cccc   dddd", .width = 12, .lines = &.{ "aaaa   bbbb", "cccc   dddd" } },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.lines.len, wrappedLineCount(case.value, case.width));
        var rest = case.value;
        for (case.lines) |want| {
            const cut = nextBreak(rest, case.width);
            try std.testing.expectEqualStrings(want, rest[0..cut.end]);
            rest = rest[cut.next..];
        }
        try std.testing.expectEqualStrings("", rest);
    }
}

test "info panel titles use the shared menu header without changing body styles" {
    const alloc = std.testing.allocator;
    const rows = [_]Row{.{ .label = "Mode", .value = "auto" }};
    for ([_]info_panel.Kind{ .permissions, .status }) |kind| {
        const projection: Projection = .{ .active = true, .title = kind.title(), .rows = &rows };
        var title = try composeRow(alloc, projection, 0, 4, 80);
        defer title.deinit(alloc);
        var expected = try menu_header.compose(alloc, .{ .title = kind.title() }, 80);
        defer expected.deinit(alloc);
        try std.testing.expectEqualStrings(expected.items, title.items);

        var body = try composeRow(alloc, projection, 2, 4, 80);
        defer body.deinit(alloc);
        try std.testing.expect(std.mem.startsWith(u8, body.items, ui_render.system_notice_label_style));
    }
}

test "a panel with no columns needs no rows" {
    const rows = [_]Row{ .{ .label = "Model", .value = "anthropic/claude" }, .{ .label = "Folder", .value = "/Users/example/work" } };
    const projection: Projection = .{ .active = true, .title = "Status", .rows = &rows };
    try std.testing.expect(desiredRowCount(projection, 40) > 0);
    try std.testing.expectEqual(@as(u16, 0), desiredRowCount(projection, 0));
    try std.testing.expectEqual(@as(u16, 0), footerRows(projection, 0, 40));
}

test "a panel with no columns has no lines, so it never overflows or scrolls" {
    // At 0 columns the panel's line count is 0 too, so no panel overflows its
    // 0 visible lines, and ↑↓ never scrolls through lines that no row draws.
    const short = [_]Row{.{ .label = "Mode", .value = "auto" }};
    const long = [_]Row{
        .{ .label = "Model", .value = "anthropic/claude" },
        .{ .label = "Folder", .value = "/Users/example/work" },
        .{ .label = "Rules", .value = "every rule of the workspace", .item = true },
    };
    for ([_][]const Row{ &short, &long }) |rows| {
        const projection: Projection = .{ .active = true, .title = "Status", .rows = rows };
        try std.testing.expect(!overflows(projection, 40, 40));
        try std.testing.expectEqual(@as(usize, 0), lineCount(rows, 0));
        try std.testing.expect(!overflows(projection, 0, 40));
        // The scroll's last start, as `info_panel.State.scrollBy` takes it, is
        // the first line.
        try std.testing.expectEqual(@as(usize, 0), lineCount(rows, 0) -| @max(visibleLineCount(footerRows(projection, 0, 40)), 1));
    }
}
