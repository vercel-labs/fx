const std = @import("std");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const types = @import("../../core/shared/types.zig");
const ui_render = @import("../render.zig");
const render_engine = @import("../render_engine.zig");
const question_freeform_layout = @import("question_freeform_layout.zig");
const unicode_classes = @import("../../core/shared/unicode_classes.zig");

const markdown_document = render_engine.markdown_document;
const question_resolution = render_engine.question_resolution;
const link_rows = render_engine.link_rows;
const markdownStyles = question_resolution.markdownStyles;
const WrappedTextLine = question_resolution.WrappedTextLine;
const nextWrappedTextLine = question_resolution.nextWrappedTextLine;
const writeWithoutLeadingMarks = question_resolution.writeWithoutLeadingMarks;

const Allocator = std.mem.Allocator;

/// Rows the footer spends around the question panel: the gap above it, both
/// dividers, and the hint row. One more row stays with the transcript.
const panel_chrome_rows: u16 = 5;

/// Fewest panel rows a short terminal still gets: one question row, a gap,
/// and the selected option between two scroll markers.
const min_panel_rows: u16 = 5;

/// Most rows the question panel may take in a terminal of `terminal_rows`, so
/// its dividers and hint row stay on screen.
pub fn questionPanelRowBudget(terminal_rows: u16, banner_rows: u16) u16 {
    return @max(terminal_rows -| panel_chrome_rows -| banner_rows, min_panel_rows);
}

pub fn questionPanelRowsForLayout(
    alloc: Allocator,
    projection: question_prompt.Projection,
    cols: u16,
    max_rows: u16,
) !u16 {
    const entry = projection.current_entry orelse return 1;
    const question = try composeQuestionRows(alloc, entry, cols);
    defer alloc.free(question);
    var options = try OptionRows.init(alloc, entry, cols);
    defer options.deinit(alloc);
    return @min(questionPanelRowCount(rowCount(question), options.total), @max(max_rows, 1));
}

/// The panel as plain drawing input: a heading, numbered options, the
/// selected one, and the asker named on the right of the hint row. Other
/// drawers construct this instead of the question prompt's own projection, so
/// they need no import of the prompt module.
pub const Panel = struct {
    heading: []const u8,
    options: []const PanelOption = &.{},
    choice_index: usize = 0,
    asker: []const u8 = "",
};

pub const PanelOption = question_prompt.OwnedQuestionOption;

pub fn panelProjection(panel: Panel) question_prompt.Projection {
    return .{
        .current_entry = .{
            .question = panel.heading,
            .question_markdown = false,
            .options = panel.options,
            .choice_index = panel.choice_index,
            .freeform_buffer = "",
            .freeform_cursor = 0,
        },
        .current_index = 0,
        .entry_count = 1,
        .asker = panel.asker,
    };
}

/// The panel rows for `panel`, as newline-terminated rows. The caller owns
/// the returned slice.
pub fn composePanelText(
    alloc: Allocator,
    panel: Panel,
    cols: u16,
    max_rows: u16,
) ![]u8 {
    return composeQuestionPanelText(alloc, panelProjection(panel), cols, max_rows);
}

/// The rows the panel needs for `panel`, never more than `max_rows`.
pub fn panelRowsForLayout(
    alloc: Allocator,
    panel: Panel,
    cols: u16,
    max_rows: u16,
) !u16 {
    return questionPanelRowsForLayout(alloc, panelProjection(panel), cols, max_rows);
}

/// Rows of the whole panel: the question, a blank row, the options, and a
/// blank row.
fn questionPanelRowCount(question_rows: usize, option_rows: usize) u16 {
    return @intCast(@min(2 +| question_rows +| option_rows, std.math.maxInt(u16)));
}

/// Every option's rows as they are drawn, each ended by a line break.
const OptionRows = struct {
    text: []u8,
    /// The first row of each option.
    starts: []usize,
    total: usize,

    fn init(alloc: Allocator, entry: question_prompt.EntryProjection, row_budget: usize) !OptionRows {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const starts = try alloc.alloc(usize, entry.options.len);
        errdefer alloc.free(starts);

        var counted: usize = 0;
        var total: usize = 0;
        for (entry.options, starts, 0..) |opt, *start, index| {
            start.* = total;
            try writeQuestionPanelOptionLine(alloc, &out.writer, entry, opt, index, row_budget);
            total += std.mem.countScalar(u8, out.written()[counted..], '\n');
            counted = out.written().len;
        }
        return .{ .text = try out.toOwnedSlice(), .starts = starts, .total = total };
    }

    fn deinit(self: *OptionRows, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.starts);
    }
};

pub fn nextPanelLine(text: []const u8, start: *usize) []const u8 {
    if (start.* >= text.len) return "";
    var line_end = start.*;
    while (line_end < text.len and text[line_end] != '\n') : (line_end += 1) {}
    const line = text[start.*..line_end];
    start.* = if (line_end < text.len) line_end + 1 else text.len;
    return line;
}

/// Composes the panel as newline-terminated rows. A panel taller than
/// `max_rows` shows a window of its options that follows the selection.
/// The caller owns the returned slice.
pub fn composeQuestionPanelText(
    alloc: Allocator,
    projection: question_prompt.Projection,
    cols: u16,
    max_rows: u16,
) ![]u8 {
    const row_budget: usize = cols;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    const entry = projection.current_entry orelse {
        try out.writer.writeByte('\n');
        return out.toOwnedSlice();
    };

    const question = try composeQuestionRows(alloc, entry, cols);
    defer alloc.free(question);
    const question_rows = rowCount(question);
    var options = try OptionRows.init(alloc, entry, row_budget);
    defer options.deinit(alloc);

    if (questionPanelRowCount(question_rows, options.total) > max_rows) {
        try writeWindowedQuestionPanel(alloc, &out.writer, entry, question, options, row_budget, max_rows);
        return withoutMarksBeforeText(alloc, out.written());
    }

    // The question is its own header; batch progress lives in the hint row.
    try writeQuestionRows(&out.writer, question, question_rows, row_budget);
    try out.writer.writeByte('\n');
    try out.writer.writeAll(options.text);
    try out.writer.writeByte('\n');

    return withoutMarksBeforeText(alloc, out.written());
}

/// `rows` with each row's zero-width marks before its first character left
/// out: on the blanks before it, such as the indent, a mark has no character
/// of the row's own to mark, as in a cut row (`writeRowWithEllipsis`). The
/// caller owns the result.
fn withoutMarksBeforeText(alloc: Allocator, rows: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var lines = std.mem.splitScalar(u8, rows, '\n');
    var first = true;
    while (lines.next()) |row| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        try writeWithoutLeadingMarks(&out.writer, row);
    }
    return out.toOwnedSlice();
}

/// Rows in text that `composeQuestionRows` returned.
fn rowCount(rows: []const u8) usize {
    return std.mem.countScalar(u8, rows, '\n') + 1;
}

/// The question as finished rows no wider than `cols`, joined by line
/// breaks; there is always one row. Plain text, and a Markdown question of
/// one line, is the panel's heading: bold, wrapped under a two-column indent.
/// A Markdown question of several lines shows as the transcript shows a
/// reply, so its lists, code, and tables keep their shape. The caller owns
/// the returned slice.
fn composeQuestionRows(
    alloc: Allocator,
    entry: question_prompt.EntryProjection,
    cols: u16,
) ![]u8 {
    if (entry.question_markdown) {
        const rendered = try markdown_document.renderRows(alloc, entry.question, cols, markdownStyles());
        if (rendered.len > 0 and std.mem.findScalar(u8, entry.question, '\n') != null) return rendered;
        defer alloc.free(rendered);
        if (rendered.len > 0) return composeHeadingRows(alloc, rendered);
        // Markdown that draws nothing, such as a footnote nothing refers
        // to, shows as it was written.
    }
    return composePlainQuestionRows(alloc, entry.question, cols);
}

fn composePlainQuestionRows(alloc: Allocator, question: []const u8, cols: u16) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const content_width = questionTextWidth(cols);
    var start: usize = 0;
    var first = true;
    while (first or start < question.len) {
        const line = if (question.len == 0)
            WrappedTextLine{ .content_start = 0, .content_end = 0, .next_start = 0 }
        else
            nextWrappedTextLine(question, start, content_width);
        if (!first) try out.writer.writeByte('\n');
        try out.writer.writeAll("  ");
        try out.writer.writeAll(ui_render.bold_style);
        try out.writer.writeAll(question[line.content_start..line.content_end]);
        try out.writer.writeAll(ui_render.reset_style);
        if (question.len == 0) break;
        first = false;
        start = line.next_start;
    }
    return out.toOwnedSlice();
}

/// Makes rendered Markdown rows bold from end to end.
fn composeHeadingRows(alloc: Allocator, rendered: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var rows = std.mem.splitScalar(u8, rendered, '\n');
    var first = true;
    while (rows.next()) |row| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        try writeRowOnBaseStyle(&out.writer, row, ui_render.bold_style, .bold);
    }
    return out.toOwnedSlice();
}

/// What a base style sets, and so which sequences take it away.
const BaseStyle = enum {
    bold,
    foreground,

    fn endParameter(self: BaseStyle) []const u8 {
        return switch (self) {
            .bold => "22",
            .foreground => "39",
        };
    }
};

/// Writes a rendered Markdown row on top of `base`, then resets. The
/// Markdown's own styles stay, and `base` comes back after each sequence
/// that ends it, so plain text between styled words keeps the base style.
fn writeRowOnBaseStyle(
    writer: *std.Io.Writer,
    row: []const u8,
    base: []const u8,
    kind: BaseStyle,
) !void {
    try writer.writeAll(base);
    var index: usize = 0;
    while (index < row.len) {
        if (row[index] != 0x1b) {
            const next = std.mem.findScalarPos(u8, row, index, 0x1b) orelse row.len;
            try writer.writeAll(row[index..next]);
            index = next;
            continue;
        }
        const end = display_width.ansiSequenceEnd(row, index);
        try writer.writeAll(row[index..end]);
        if (sgrEnds(row[index..end], kind)) try writer.writeAll(base);
        index = end;
    }
    try writer.writeAll(ui_render.reset_style);
}

/// True when the escape sequence is an SGR that turns off what `kind` sets:
/// a reset, or the parameter that ends it.
fn sgrEnds(sequence: []const u8, kind: BaseStyle) bool {
    return shared_theme.sgrHasParam(sequence, "") or
        shared_theme.sgrHasParam(sequence, "0") or
        shared_theme.sgrHasParam(sequence, kind.endParameter());
}

/// Writes the first `shown` rows of `question`, each ended by a line break.
/// When rows are left out, the last row written ends with an ellipsis.
fn writeQuestionRows(
    writer: *std.Io.Writer,
    question: []const u8,
    shown: usize,
    row_budget: usize,
) !void {
    const truncated = shown < rowCount(question);
    var rows = std.mem.splitScalar(u8, question, '\n');
    var written: usize = 0;
    while (written < shown) : (written += 1) {
        const row = rows.next() orelse break;
        if (truncated and written + 1 == shown) {
            try writeRowWithEllipsis(writer, row, row_budget);
        } else {
            try writer.writeAll(row);
        }
        try writer.writeByte('\n');
    }
}

const link_close = render_engine.transcript_blocks.link_close;

/// Writes `row` cut to leave one column for an ellipsis, in the style the
/// row has at the cut. Spaces before the cut are dropped.
fn writeRowWithEllipsis(writer: *std.Io.Writer, row: []const u8, row_budget: usize) !void {
    const width = row_budget -| 1;
    var visible: usize = 0;
    var cut: usize = 0;
    var text_end: usize = 0;
    // The sequences after the row's last character, when the whole row fits,
    // and the marks among them, which are left out (`writeSequences`).
    var tail: []const u8 = "";
    while (cut < row.len) {
        // Sequences go with the unit after them, and so does a mark that
        // follows them, such as a combining accent at a link's start. When
        // that unit does not fit, they stay out with it: an undrawn link
        // opens nothing, and its style does not reach the ellipsis.
        var unit_start = cut;
        while (unit_start < row.len) {
            if (row[unit_start] == 0x1b) {
                unit_start = display_width.ansiSequenceEnd(row, unit_start);
                continue;
            }
            // Only after a sequence: a mark right after a drawn character
            // belongs to it.
            const marks_end = if (unit_start > cut) display_width.zeroWidthMarksEnd(row, unit_start) else unit_start;
            if (marks_end == unit_start) break;
            unit_start = marks_end;
        }
        if (unit_start == row.len) {
            tail = row[cut..];
            cut = unit_start;
            break;
        }
        const unit = display_width.displayUnitAt(row, unit_start);
        if (unit.byte_len == 0 or visible + unit.cell_width > width) break;
        visible += unit.cell_width;
        cut = unit_start + unit.byte_len;
        // A zero-width mark before any text has no character of its own to
        // mark, so it makes no text: the row is blank, or it would accent
        // its indent. Nor does one after a blank that the cut drops: it
        // would bring the blank back before the ellipsis.
        const blank = question_resolution.blankLength(row[unit_start..]) > 0;
        if (!blank and (unit.cell_width > 0 or (text_end > 0 and text_end == unit_start))) text_end = cut;
    }

    // Spaces before the cut are dropped, and with them the sequences that go
    // with them. The row leaves out a close that closes nothing and an
    // opener after its last cell (`link_rows.writeRowText`).
    const drawn = row[0..text_end];
    var held: ?[]const u8 = null;
    // On a blank row the ellipsis stands at the question's indent.
    if (text_end == 0) try writer.writeAll("  ") else try link_rows.writeRowText(writer, drawn, &held);
    try writeSequences(writer, tail, &held);
    // A link that the written text leaves open would take in the marker, so
    // it closes first, as the transcript's cuts do.
    if (held != null) try writer.writeAll(link_close);
    try writer.writeAll("…");
    try writer.writeAll(ui_render.reset_style);
}

/// Writes the escape sequences of `text`, which comes after the row's last
/// character. A mark among them follows no drawn character, and would join
/// the last one written, and a link that opens there holds no cell, so both
/// stay out, as does a close while the row holds no link (`held`, which
/// follows the closes written).
fn writeSequences(writer: *std.Io.Writer, text: []const u8, held: *?[]const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            const sequence = text[i..end];
            i = end;
            if (link_rows.linkSequence(sequence)) |effect| switch (effect) {
                .open => continue,
                .close => {
                    if (held.* == null) continue;
                    held.* = null;
                },
            };
            try writer.writeAll(sequence);
        } else {
            i += @max(display_width.displayUnitAt(text, i).byte_len, 1);
        }
    }
}

test "a question row cut before its ellipsis closes only a link it holds, at every width" {
    const alloc = std.testing.allocator;
    for (link_rows.test_texts) |case| {
        // A question row is one line.
        if (std.mem.findAny(u8, case.text, "\r\n") != null) continue;
        for (1..33) |budget| {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try writeRowWithEllipsis(&out.writer, case.text, budget);
            errdefer std.debug.print("{d} columns: text {any}\nrow: {any}\n", .{ budget, case.text, out.written() });
            try link_rows.expectRowsLinkTheirOwnText(out.written());
        }
    }
}

/// Draws the cursor cell of a typed answer. The windowed panel finds the
/// cursor row by it.
const reverse_style = "\x1b[7m";

const OptionWindow = struct {
    /// First visible option row.
    top: usize,
    /// Option rows shown, not counting the scroll markers.
    len: usize,
};

/// Picks the option rows to show when `total` rows must fit in `rows`. The
/// window stays at the top while the focused rows `focus_start..focus_end` fit
/// there; otherwise the focus sits at its bottom. `option_starts` holds each
/// option's first row, so the window opens on a whole option when it can.
fn solveOptionWindow(
    total: usize,
    rows: usize,
    focus_start: usize,
    focus_end: usize,
    option_starts: []const usize,
) OptionWindow {
    std.debug.assert(total > rows and rows >= 3);
    // One row goes to each scroll marker the window needs.
    if (focus_end <= rows - 1) return .{ .top = 0, .len = rows - 1 };

    var top = focus_end - (rows - 2);
    if (top > focus_start) {
        top = focus_start;
    } else for (option_starts) |start| {
        if (start < top) continue;
        if (start <= focus_start) top = start;
        break;
    }
    if (top + rows - 1 >= total) return .{ .top = total - (rows - 1), .len = rows - 1 };
    return .{ .top = top, .len = if (top == 0) rows - 1 else rows - 2 };
}

fn writeWindowedQuestionPanel(
    alloc: Allocator,
    writer: *std.Io.Writer,
    entry: question_prompt.EntryProjection,
    question: []const u8,
    options: OptionRows,
    row_budget: usize,
    max_rows: usize,
) !void {
    const option_starts = options.starts;
    const total = options.total;
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    try lines.ensureTotalCapacity(alloc, total);
    var line_start: usize = 0;
    while (line_start < options.text.len) {
        lines.appendAssumeCapacity(nextPanelLine(options.text, &line_start));
    }

    // The options keep at least three rows, the selected one between two
    // scroll markers; the question takes what is left, and the gap under it
    // stays only when a row is spare.
    const question_lines = rowCount(question);
    const min_body: usize = @min(total, 3);
    const question_shown = @min(question_lines, @max(max_rows -| (min_body + 1), 1));
    const gap: usize = @intFromBool(max_rows -| question_shown > min_body);
    const body_rows = max_rows -| question_shown -| gap;

    try writeQuestionRows(writer, question, question_shown, row_budget);
    if (gap > 0) try writer.writeByte('\n');

    if (total <= body_rows or body_rows < 3) {
        for (lines.items[0..@min(total, body_rows)]) |line| {
            try writer.writeAll(line);
            try writer.writeByte('\n');
        }
        return;
    }

    const selected = @min(entry.choice_index, entry.options.len - 1);
    var focus_start = option_starts[selected];
    var focus_end = if (selected + 1 < option_starts.len) option_starts[selected + 1] else total;
    if (entry.options[selected].is_freeform_slot) {
        // A long draft keeps its cursor row in view.
        for (lines.items[focus_start..focus_end], focus_start..) |line, row| {
            if (std.mem.find(u8, line, reverse_style) == null) continue;
            focus_start = row;
            focus_end = row + 1;
            break;
        }
    }

    const window = solveOptionWindow(total, body_rows, focus_start, focus_end, option_starts);
    const window_end = window.top + window.len;
    // Each marker counts the options whose first row, the one with the
    // label, is outside the window.
    var above: usize = 0;
    var below: usize = 0;
    for (option_starts) |start| {
        above += @intFromBool(start < window.top);
        below += @intFromBool(start >= window_end);
    }
    if (window.top > 0) try writeScrollMarker(writer, "↑", above, row_budget);
    for (lines.items[window.top..window_end]) |line| {
        try writer.writeAll(line);
        try writer.writeByte('\n');
    }
    if (window_end < total) try writeScrollMarker(writer, "↓", below, row_budget);
}

/// A dim row that stands for the option rows scrolled out of the window.
/// `count` is 0 when only the rest of a visible option is hidden. On a row
/// too narrow for `    ↓ 2 more`, it takes the first shorter form that fits:
/// without the indent, then `↓ 2`, then the arrow alone.
fn writeScrollMarker(writer: *std.Io.Writer, arrow: []const u8, count: usize, row_budget: usize) !void {
    var words_buf: [32]u8 = undefined;
    var count_buf: [32]u8 = undefined;
    const words = if (count > 0)
        try std.mem.print(&words_buf, "{s} {d} more", .{ arrow, count })
    else
        try std.mem.print(&words_buf, "{s} more", .{arrow});
    const counted = if (count > 0) try std.mem.print(&count_buf, "{s} {d}", .{ arrow, count }) else arrow;
    const indent = question_freeform_layout.option_row_indent;
    const words_width = display_width.visibleWidth(words);
    try writer.writeAll(ui_render.dim_style);
    if (display_width.visibleWidth(indent) + words_width <= row_budget) {
        try writer.writeAll(indent);
        try writer.writeAll(words);
    } else if (words_width <= row_budget) {
        try writer.writeAll(words);
    } else if (display_width.visibleWidth(counted) <= row_budget) {
        try writer.writeAll(counted);
    } else {
        try writer.writeAll(arrow);
    }
    try writer.writeAll(ui_render.reset_style);
    try writer.writeByte('\n');
}

fn questionTextWidth(row_budget: usize) usize {
    return @max(row_budget -| 2, 1);
}

fn writeQuestionPanelOptionLine(
    alloc: Allocator,
    writer: *std.Io.Writer,
    entry: question_prompt.EntryProjection,
    opt: question_prompt.OwnedQuestionOption,
    index: usize,
    row_budget: usize,
) !void {
    const selected = index == entry.choice_index;
    // No caret: selection reads purely from the white-vs-gray contrast.
    const option_style = if (selected) ui_render.selected_completion_style else ui_render.dim_style;

    var ordinal_buf: [16]u8 = undefined;
    const ordinal = std.mem.print(&ordinal_buf, "{d}) ", .{index + 1}) catch "";
    const prefix_width = question_freeform_layout.optionPrefixWidth(index);

    if (selected and opt.is_freeform_slot) {
        try writeSelectedFreeformOptionLines(writer, entry, ordinal, prefix_width, row_budget);
        return;
    }

    const label = questionOptionLabel(entry, opt);
    const typed_answer = opt.is_freeform_slot and entry.freeform_buffer.len > 0;
    const description = opt.description orelse "";
    const has_description = description.len > 0;
    const description_col = if (has_description) questionDescriptionColumn(row_budget) else 0;
    const widths = questionOptionLabelWidths(index, row_budget, has_description);

    // The description sits in its own column beside the label, or under the
    // label when the terminal is too narrow for two columns.
    const description_width = @max(row_budget -| (if (description_col > 0) description_col else prefix_width), 1);
    const description_rows = if (has_description)
        try composeDescriptionRows(alloc, description, entry.question_markdown, description_width)
    else
        "";
    defer if (has_description) alloc.free(description_rows);
    var descriptions = std.mem.splitScalar(u8, description_rows, '\n');
    var description_row: ?[]const u8 = if (has_description) descriptions.next() else null;

    if (description_col > 0) {
        const description_indent = description_col - 1;
        var label_start: usize = 0;
        var row_index: usize = 0;
        while (row_index == 0 or label_start < label.len or description_row != null) : (row_index += 1) {
            const label_available = row_index == 0 or label_start < label.len;
            const label_line = if (!label_available or label.len == 0)
                WrappedTextLine{ .content_start = label_start, .content_end = label_start, .next_start = label_start }
            else
                nextWrappedTextLine(label, label_start, if (row_index == 0) widths.first else widths.continuation);

            if (row_index == 0) {
                try writer.writeAll(option_style);
                try writer.writeAll(question_freeform_layout.option_row_indent);
                try writer.writeAll(ordinal);
            } else {
                try writer.splatByteAll(' ', prefix_width);
                try writer.writeAll(option_style);
            }
            if (label_available) try writeOptionLabelLine(alloc, writer, label[label_line.content_start..label_line.content_end], typed_answer);
            try writer.writeAll(ui_render.reset_style);

            if (description_row) |row| {
                const visible = prefix_width + if (label_available)
                    display_width.visibleWidth(label[label_line.content_start..label_line.content_end])
                else
                    0;
                if (visible < description_indent) {
                    try writer.splatByteAll(' ', description_indent - visible);
                } else {
                    try writer.writeByte(' ');
                }
                try writeWithoutLeadingMarks(writer, row);
                description_row = descriptions.next();
            }
            try writer.writeByte('\n');

            if (label_available) label_start = label_line.next_start;
        }
        return;
    }

    var start: usize = 0;
    var first = true;
    while (first or start < label.len) {
        const line = if (label.len == 0)
            WrappedTextLine{ .content_start = 0, .content_end = 0, .next_start = 0 }
        else
            nextWrappedTextLine(label, start, if (first) widths.first else widths.continuation);

        if (first) {
            try writer.writeAll(option_style);
            try writer.writeAll(question_freeform_layout.option_row_indent);
            try writer.writeAll(ordinal);
        } else {
            try writer.splatByteAll(' ', prefix_width);
            try writer.writeAll(option_style);
        }
        try writeOptionLabelLine(alloc, writer, label[line.content_start..line.content_end], typed_answer);
        try writer.writeAll(ui_render.reset_style);
        try writer.writeByte('\n');
        if (label.len == 0) break;
        first = false;
        start = line.next_start;
    }

    while (description_row) |row| : (description_row = descriptions.next()) {
        try writer.splatByteAll(' ', prefix_width);
        try writeWithoutLeadingMarks(writer, row);
        try writer.writeByte('\n');
    }
}

/// A description as finished rows no wider than `width`, joined by line
/// breaks, in the dim style; there is always one row. Markdown shows as the
/// transcript shows it, without blank rows, so an option's rows stay
/// together; plain text wraps at word boundaries. The caller owns the
/// returned slice.
fn composeDescriptionRows(
    alloc: Allocator,
    description: []const u8,
    markdown: bool,
    width: usize,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    // Rendered rows start after the transcript's gutter, which the
    // description's own indent takes the place of.
    const gutter: usize = 2;
    const render_cols = std.math.cast(u16, width + gutter);
    if (markdown and render_cols != null and markdown_document.gutterWidth(render_cols.?) == gutter) {
        const rendered = try markdown_document.renderRows(alloc, description, render_cols.?, markdownStyles());
        defer alloc.free(rendered);
        var rows = std.mem.splitScalar(u8, rendered, '\n');
        while (rows.next()) |row| {
            if (markdown_document.isBlankRow(row)) continue;
            if (out.written().len > 0) try out.writer.writeByte('\n');
            const text = if (std.mem.startsWith(u8, row, "  ")) row[gutter..] else row;
            try writeRowOnBaseStyle(&out.writer, text, ui_render.dim_style, .foreground);
        }
        if (out.written().len > 0) return out.toOwnedSlice();
        // Markdown that draws nothing shows as it was written.
    }

    var start: usize = 0;
    while (start < description.len) {
        const line = nextWrappedTextLine(description, start, width);
        if (start > 0) try out.writer.writeByte('\n');
        try out.writer.writeAll(ui_render.dim_style);
        try out.writer.writeAll(description[line.content_start..line.content_end]);
        try out.writer.writeAll(ui_render.reset_style);
        start = line.next_start;
    }
    return out.toOwnedSlice();
}

/// Writes one wrapped line of an option's label. A typed answer is the
/// person's own text, so it is drawn without control codepoints; the line
/// break that ends the line is not part of it.
fn writeOptionLabelLine(
    alloc: Allocator,
    writer: *std.Io.Writer,
    line: []const u8,
    typed_answer: bool,
) !void {
    if (!typed_answer) return writeWithoutLeadingMarks(writer, line);
    const drawn = try text_utils.dupeWithoutControls(alloc, line);
    defer alloc.free(drawn);
    try writeWithoutLeadingMarks(writer, drawn);
}

fn questionOptionLabel(
    entry: question_prompt.EntryProjection,
    opt: question_prompt.OwnedQuestionOption,
) []const u8 {
    if (!opt.is_freeform_slot) return opt.label;
    return if (entry.freeform_buffer.len == 0)
        opt.label
    else
        entry.freeform_buffer;
}

const QuestionOptionLabelWidths = struct {
    first: usize,
    continuation: usize,
};

fn questionOptionLabelWidths(
    index: usize,
    row_budget: usize,
    has_description: bool,
) QuestionOptionLabelWidths {
    const prefix_width = question_freeform_layout.optionPrefixWidth(index);
    const description_col = if (has_description) questionDescriptionColumn(row_budget) else 0;
    const label_end = if (description_col > prefix_width + 2) description_col - 2 else row_budget;
    const first = @max(label_end -| prefix_width, 1);
    return .{
        .first = first,
        .continuation = if (description_col > 0)
            first
        else
            @max(row_budget -| prefix_width, 1),
    };
}

/// The cursor's reverse cell in a line that ends at `end`: the unit at the
/// cursor, and any unit with no width, such as a pasted control drawn as
/// nothing, up to and with the next one that has width, so the cursor shows
/// on the cell it stands before. It reads each unit once.
const CursorCell = struct { end: usize, cell_width: usize };

fn cursorCell(buffer: []const u8, cursor: usize, end: usize) CursorCell {
    const line = buffer[0..end];
    var cell_end = cursor;
    while (cell_end < end) {
        const unit = display_width.displayUnitAt(line, cell_end);
        cell_end = @min(cell_end + @max(unit.byte_len, 1), end);
        if (unit.cell_width > 0) return .{ .end = cell_end, .cell_width = unit.cell_width };
    }
    return .{ .end = cell_end, .cell_width = 0 };
}

fn writeFreeformCursorContinuationRow(writer: *std.Io.Writer, prefix_width: usize) !void {
    try writer.splatByteAll(' ', prefix_width);
    try writer.writeAll(reverse_style);
    try writer.writeByte(' ');
    try writer.writeAll(ui_render.reset_style);
    try writer.writeByte('\n');
}

fn writeSelectedFreeformOptionLines(
    writer: *std.Io.Writer,
    entry: question_prompt.EntryProjection,
    ordinal: []const u8,
    prefix_width: usize,
    row_budget: usize,
) !void {
    const reverse = reverse_style;
    const buffer = entry.freeform_buffer;
    const cursor = question_freeform_layout.normalizedCursor(buffer, entry.freeform_cursor);
    const content_width = question_freeform_layout.contentWidth(entry.choice_index, row_budget);

    if (buffer.len == 0) {
        try writer.writeAll(ui_render.selected_completion_style);
        try writer.writeAll(question_freeform_layout.option_row_indent);
        try writer.writeAll(ordinal);
        try writer.writeAll(ui_render.reset_style);
        try writer.writeAll(reverse);
        try writer.writeByte(' ');
        try writer.writeAll(ui_render.reset_style);
        try writer.writeByte('\n');
        return;
    }

    var start: usize = 0;
    var first = true;
    var last_width: usize = 0;
    var trailing_hard_break = false;
    while (start < buffer.len) {
        const line = question_freeform_layout.nextLine(buffer, start, content_width);
        const end = line.content_end;
        last_width = display_width.visibleWidth(buffer[start..end]);
        trailing_hard_break = line.hard_break and line.next_start == buffer.len;

        if (first) {
            try writer.writeAll(ui_render.selected_completion_style);
            try writer.writeAll(question_freeform_layout.option_row_indent);
            try writer.writeAll(ordinal);
        } else {
            try writer.splatByteAll(' ', prefix_width);
            try writer.writeAll(ui_render.selected_completion_style);
        }

        var overflow_cursor_row = false;
        if (cursor >= start and cursor < end) {
            try text_utils.writeWithoutControls(writer, buffer[start..cursor]);
            const cell = cursorCell(buffer, cursor, end);
            const cursor_end = cell.end;
            if (cell.cell_width == 0 and last_width >= content_width) {
                try text_utils.writeWithoutControls(writer, buffer[cursor..cursor_end]);
                overflow_cursor_row = true;
            } else {
                try writer.writeAll(ui_render.reset_style);
                try writer.writeAll(reverse);
                if (cell.cell_width > content_width) {
                    try writer.writeByte(' ');
                } else {
                    try text_utils.writeWithoutControls(writer, buffer[cursor..cursor_end]);
                    if (cell.cell_width == 0) {
                        try writer.writeByte(' ');
                    }
                }
                try writer.writeAll(ui_render.reset_style);
            }
            if (cursor_end < end) {
                try writer.writeAll(ui_render.selected_completion_style);
                try text_utils.writeWithoutControls(writer, buffer[cursor_end..end]);
            }
        } else {
            try text_utils.writeWithoutControls(writer, buffer[start..end]);
        }

        if (cursor == end and line.hard_break) {
            if (last_width < content_width) {
                try writer.writeAll(ui_render.reset_style);
                try writer.writeAll(reverse);
                try writer.writeByte(' ');
            } else {
                overflow_cursor_row = true;
            }
        } else if (line.next_start == buffer.len and !line.hard_break and cursor == buffer.len and last_width < content_width) {
            try writer.writeAll(ui_render.reset_style);
            try writer.writeAll(reverse);
            try writer.writeByte(' ');
        }
        try writer.writeAll(ui_render.reset_style);
        try writer.writeByte('\n');

        if (overflow_cursor_row) {
            try writeFreeformCursorContinuationRow(writer, prefix_width);
        }

        first = false;
        start = line.next_start;
    }

    if (trailing_hard_break) {
        if (cursor == buffer.len) {
            try writeFreeformCursorContinuationRow(writer, prefix_width);
        } else {
            try writer.splatByteAll(' ', prefix_width);
            try writer.writeByte('\n');
        }
    } else if (cursor == buffer.len and last_width >= content_width) {
        try writeFreeformCursorContinuationRow(writer, prefix_width);
    }
}

fn questionDescriptionColumn(row_budget: usize) usize {
    if (row_budget >= 72) return 38;
    if (row_budget >= 52) return 30;
    return 0;
}

/// Terminal block rendered after an entire question batch resolves.
/// All answered → each entry's question wraps under its batch ordinal with
/// the muted answer hanging beneath. Cancelled → single `▪ Cancelled\n`.
pub fn composeQuestionResolutions(
    alloc: Allocator,
    prompt: *const question_prompt.QuestionPrompt,
    cancelled: bool,
    cols: u16,
) ![]u8 {
    if (cancelled) {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeCancelledResolution(&out.writer);
        return out.toOwnedSlice();
    }

    const answers = try resolvedAnswers(alloc, prompt);
    defer alloc.free(answers);
    return composeResolvedQuestionAnswers(alloc, answers, cols);
}

/// Each question of `prompt` with its answer. The strings are borrowed from
/// `prompt`; the caller owns and frees the slice.
pub fn resolvedAnswers(
    alloc: Allocator,
    prompt: *const question_prompt.QuestionPrompt,
) ![]types.QuestionAnswer {
    const answers = try alloc.alloc(types.QuestionAnswer, prompt.entries.items.len);
    for (prompt.entries.items, answers) |entry, *answer| {
        answer.* = .{ .question = entry.question, .answer = entry.answer orelse "" };
    }
    return answers;
}

/// Terminal block rendered after a completed question batch resolves.
const composeResolvedQuestionAnswers = question_resolution.compose;

fn writeCancelledResolution(writer: *std.Io.Writer) !void {
    try writeCancelResolution(writer, "Cancelled");
}

fn writeCancelResolution(writer: *std.Io.Writer, label: []const u8) !void {
    try writer.writeAll(ui_render.red_style);
    try writer.writeAll("▪");
    try writer.writeAll(ui_render.reset_style);
    try writer.writeByte(' ');
    try writer.writeAll(label);
    try writer.writeByte('\n');
}

/// A cancelled question's resolution line with `label`: "Cancelling…" while
/// the turn's cancel mark is not synced, then "Cancelled" (D108). The caller
/// owns the result.
pub fn composeCancelResolution(alloc: std.mem.Allocator, label: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try writeCancelResolution(&out.writer, label);
    return out.toOwnedSlice();
}

const unbounded_rows = std.math.maxInt(u16);

test "a question panel row draws no mark on the blanks before its text" {
    // A row whose text starts with a zero-width mark, such as a question
    // that starts with one or a row that a wrap starts after a space, draws
    // no mark on its indent, which has no character of the row's own to mark.
    const alloc = std.testing.allocator;
    const vt_emulator = @import("../../core/terminal/engine.zig");
    const options = [_]types.QuestionOption{
        .{ .label = "\u{0301}Yes", .description = "\u{0301}go ahead" },
        .{ .label = "No" },
    };
    for ([_][]const u8{ "\u{0301}Pick one", "Pick one of these \u{0301}words to go on with" }) |question| for ([_]bool{ false, true }) |markdown| {
        var prompt = question_prompt.QuestionPrompt{};
        defer prompt.deinit(alloc);
        const entries = [_]types.QuestionBatchEntry{.{ .question = question, .markdown = markdown, .options = &options }};
        try prompt.syncFrom(alloc, &entries);
        var cols: u16 = 10;
        while (cols <= 40) : (cols += 1) {
            const text = try composeQuestionPanelText(alloc, prompt.projection().?, cols, unbounded_rows);
            defer alloc.free(text);
            var rows = std.mem.splitScalar(u8, text, '\n');
            while (rows.next()) |row| {
                errdefer std.debug.print("markdown {} cols {d}: {s}\n", .{ markdown, cols, row });
                var grid = try vt_emulator.Grid.init(alloc, cols, 1);
                defer grid.deinit();
                try grid.feed(row);
                var col: u16 = 1;
                while (col <= cols) : (col += 1) {
                    const cell = grid.cellAt(1, col).?;
                    if (cell.codepoint != ' ' and cell.codepoint != 0) break;
                    try std.testing.expectEqual(@as(u32, 0), cell.combining_suffix_id);
                }
            }
        }
    };
}

test "a question panel draws no mark on a blank before an option label or its description" {
    // An option label after its ordinal and a description after its padding
    // start past the row's first character, so the panel leaves out their
    // marks too, which would join the blank before them. The windowed panel,
    // for a short footer, too.
    const alloc = std.testing.allocator;
    const vt_emulator = @import("../../core/terminal/engine.zig");
    // Labels that start with a space, a no-break space, or an ideographic
    // space and then a mark.
    const options = [_]types.QuestionOption{
        .{ .label = "\u{0301}Yes", .description = "\u{0301}go ahead" },
        .{ .label = "\u{0301}No" },
        .{ .label = "Later" },
        .{ .label = " \u{0301}Maybe", .description = " \u{0301}not now" },
        .{ .label = "\u{00A0}\u{0301}Sure", .description = "\u{3000}\u{0301}fine" },
        // The other Unicode spaces.
        .{ .label = "\u{202F}\u{0301}Narrow", .description = "\u{2003}\u{0301}em" },
        .{ .label = "\u{205F}\u{0301}Math", .description = "\u{1680}\u{0301}ogham" },
    };
    for ([_][]const u8{ "\u{0301}Pick one", "Pick one", " \u{0301}Pick one" }) |question| for ([_]bool{ false, true }) |markdown| for ([_]u16{ unbounded_rows, 4 }) |max_rows| {
        var prompt = question_prompt.QuestionPrompt{};
        defer prompt.deinit(alloc);
        const entries = [_]types.QuestionBatchEntry{.{ .question = question, .markdown = markdown, .options = &options }};
        try prompt.syncFrom(alloc, &entries);
        var cols: u16 = 10;
        while (cols <= 80) : (cols += 1) {
            const text = try composeQuestionPanelText(alloc, prompt.projection().?, cols, max_rows);
            defer alloc.free(text);
            if (max_rows == unbounded_rows and cols == 80) {
                try std.testing.expect(std.mem.find(u8, text, "Yes") != null);
                try std.testing.expect(std.mem.find(u8, text, "go ahead") != null);
            }
            var rows = std.mem.splitScalar(u8, text, '\n');
            while (rows.next()) |row| {
                errdefer std.debug.print("markdown {} rows {d} cols {d}: {s}\n", .{ markdown, max_rows, cols, row });
                var grid = try vt_emulator.Grid.init(alloc, cols, 1);
                defer grid.deinit();
                try grid.feed(row);
                var col: u16 = 1;
                while (col <= cols) : (col += 1) {
                    const cell = grid.cellAt(1, col).?;
                    const blank = cell.codepoint == ' ' or cell.codepoint == 0 or (cell.codepoint >= 0x80 and unicode_classes.isWhitespace(cell.codepoint));
                    if (blank) try std.testing.expectEqual(@as(u32, 0), cell.combining_suffix_id);
                }
            }
        }
    };
}

/// The column of the first cell of `row` that draws `codepoint`, at `cols`
/// columns, or null when none does.
fn columnOfForTest(alloc: Allocator, row: []const u8, cols: u16, codepoint: u21) !?u16 {
    const vt_emulator = @import("../../core/terminal/engine.zig");
    var grid = try vt_emulator.Grid.init(alloc, cols, 1);
    defer grid.deinit();
    try grid.feed(row);
    var col: u16 = 1;
    while (col <= cols) : (col += 1) {
        if (grid.cellAt(1, col).?.codepoint == codepoint) return col;
    }
    return null;
}

test "each question panel wrap starts a row past the marks that a break left alone" {
    const alloc = std.testing.allocator;
    const bold = ui_render.bold_style;
    const dim = ui_render.dim_style;
    const reset = ui_render.reset_style;
    // The question's rows, 10 columns wide at 12.
    try std.testing.expectEqual(@as(usize, 10), questionTextWidth(12));
    const question = try composePlainQuestionRows(alloc, "aaaaaaaaaa \u{0301} bbbbbbbbbb", 12);
    defer alloc.free(question);
    try std.testing.expectEqualStrings("  " ++ bold ++ "aaaaaaaaaa" ++ reset ++ "\n  " ++ bold ++ "bbbbbbbbbb" ++ reset, question);
    // A description's rows.
    const description = try composeDescriptionRows(alloc, "aaaaaaaaaa \u{0301} bbbbbbbbbb", false, 10);
    defer alloc.free(description);
    const description_want = try std.mem.concat(alloc, u8, &.{ dim, "aaaaaaaaaa", reset, "\n", dim, "bbbbbbbbbb", reset });
    defer alloc.free(description_want);
    try std.testing.expectEqualStrings(description_want, description);

    // An option's label, alone and beside a description column: the row
    // after the break hangs under the label's first column.
    const gap = " \u{0301} ";
    for ([_]u16{ 20, 60 }) |cols| {
        const has_description = questionDescriptionColumn(cols) > 0;
        try std.testing.expectEqual(cols == 60, has_description);
        const widths = questionOptionLabelWidths(0, cols, has_description);
        const label = try alloc.alloc(u8, widths.first + gap.len + widths.continuation);
        defer alloc.free(label);
        @memset(label[0..widths.first], 'x');
        @memcpy(label[widths.first..][0..gap.len], gap);
        @memset(label[widths.first + gap.len ..], 'z');
        const options = [_]types.QuestionOption{
            .{ .label = label, .description = if (has_description) "gggg" else null },
            .{ .label = "No" },
        };
        var prompt = question_prompt.QuestionPrompt{};
        defer prompt.deinit(alloc);
        const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick", .options = &options }};
        try prompt.syncFrom(alloc, &entries);
        var rows = try OptionRows.init(alloc, prompt.projection().?.current_entry.?, cols);
        defer rows.deinit(alloc);
        errdefer std.debug.print("cols {d}: {f}\n", .{ cols, std.zig.fmtString(rows.text) });
        // The first option's rows.
        try std.testing.expectEqual(@as(usize, 2), rows.starts[1]);
        var start: usize = 0;
        const first_row = nextPanelLine(rows.text, &start);
        const second_row = nextPanelLine(rows.text, &start);
        const first_column = try columnOfForTest(alloc, first_row, cols, 'x');
        try std.testing.expect(first_column != null);
        try std.testing.expectEqual(first_column, try columnOfForTest(alloc, second_row, cols, 'z'));
    }
}

test "a question row leaves out raw zero-width controls before its text and keeps everything after it" {
    // The row filter's own cases.
    const alloc = std.testing.allocator;
    const Case = struct { rows: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .rows = "\t\x07 \u{0301}a\u{0301}bc", .want = " a\u{0301}bc" },
        .{ .rows = "\u{0301}\u{0302}", .want = "" },
        .{ .rows = "  \x1b[1m\u{0301}x\x1b[0m\n\u{0301} y", .want = "  \x1b[1mx\x1b[0m\n y" },
    }) |case| {
        const got = try withoutMarksBeforeText(alloc, case.rows);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
}

test "question footer composes prompt inside decision panel" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Yes", .description = "go ahead" },
        .{ .label = "No", .description = null },
        .{ .label = "Maybe", .description = "decide later" },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 80, unbounded_rows);
    defer std.testing.allocator.free(text);

    const question_hint = "Use numbers, Up/Down, or tab to choose, enter to confirm, esc to cancel";
    try std.testing.expect(std.mem.find(u8, text, "Should we proceed?") != null);
    try std.testing.expect(std.mem.find(u8, text, "Yes") != null);
    try std.testing.expect(std.mem.find(u8, text, "go ahead") != null);
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next();
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(lines.next().?) == 0);
    try std.testing.expect(std.mem.find(u8, text, question_hint) == null);
}

test "long question text wraps into measured continuation rows" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Run tests", .description = null },
        .{ .label = "Skip tests", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{
            .question = "Which verification steps should run before this branch is pushed?",
            .options = &options,
        },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const width: u16 = 42;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "Which verification steps should run") != null);
    try expectVisibleIndentBefore(text, "before this branch is pushed?", 2);
    try std.testing.expect(std.mem.find(u8, text, "Which verification steps should run…") == null);
    try expectQuestionPanelRowsMatch(&prompt, width);
}

test "question footer clips composed rows to solved footer band" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Inspect repository state", .description = "Look around the workspace and report back" },
        .{ .label = "Run unit tests", .description = "Execute zig build test" },
        .{ .label = "Build binary", .description = "Execute zig build" },
        .{ .label = "Review branch", .description = "Check the local diff" },
        .{ .label = "Ship branch", .description = "Push and open a PR" },
        .{ .label = "Something else", .description = "Use freeform input" },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "What should happen first?", .options = &options },
        .{ .question = "What should happen second?", .options = &options },
        .{ .question = "What should happen third?", .options = &options },
        .{ .question = "What should happen fourth?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 80, unbounded_rows);
    defer std.testing.allocator.free(text);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 80);
    }
}

test "compose question panel renders only the current paginated entry" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "One", .description = null },
        .{ .label = "Two", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Q0?", .options = &options },
        .{ .question = "Q1?", .options = &options },
        .{ .question = "Q2?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    _ = try prompt.apply(std.testing.allocator, .submit);
    try std.testing.expectEqual(@as(u8, 1), prompt.current_index);

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 60, unbounded_rows);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "Question 2 of 3") == null);
    try std.testing.expect(std.mem.find(u8, text, "Input needed") == null);
    try std.testing.expect(std.mem.find(u8, text, "Q0?") == null);
    try std.testing.expect(std.mem.find(u8, text, "Q1?") != null);
    try std.testing.expect(std.mem.find(u8, text, "Q2?") == null);
    // No caret: the selected option is the one carrying the white style.
    try std.testing.expect(std.mem.find(u8, text, "❯") == null);
    try std.testing.expect(std.mem.find(u8, text, "[✓]") == null);
    var sel_buf: [64]u8 = undefined;
    const selected_one = try std.mem.print(&sel_buf, "{s}    1) One", .{ui_render.selected_completion_style});
    try std.testing.expect(std.mem.find(u8, text, selected_one) != null);
    var unsel_buf: [64]u8 = undefined;
    const unselected_two = try std.mem.print(&unsel_buf, "{s}    2) Two", .{ui_render.dim_style});
    try std.testing.expect(std.mem.find(u8, text, unselected_two) != null);
}

const tall_test_description =
    "The relay follows each session and passes its events on, so every pane keeps updating while the app is closed.";

fn syncTallTestQuestion(prompt: *question_prompt.QuestionPrompt, question: []const u8) !void {
    const options = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = tall_test_description },
        .{ .label = "Bravo", .description = tall_test_description },
        .{ .label = "Charlie", .description = tall_test_description },
        .{ .label = "Delta", .description = tall_test_description },
        .{ .label = "Echo", .description = tall_test_description },
        .{ .label = "Foxtrot", .description = tall_test_description },
    };
    const entries = [_]types.QuestionBatchEntry{.{ .question = question, .options = &options }};
    try prompt.syncFrom(std.testing.allocator, &entries);
}

fn expectPanelRows(text: []const u8, width: u16, rows: u16) !void {
    var line_start: usize = 0;
    var serialized: u16 = 0;
    while (line_start < text.len) : (serialized += 1) {
        const line = nextPanelLine(text, &line_start);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
    }
    try std.testing.expectEqual(rows, serialized);
}

test "tall question panel fits its row budget and follows the selection" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncTallTestQuestion(&prompt, "Who should relay events?");

    const labels = [_][]const u8{ "1) Alpha", "2) Bravo", "3) Charlie", "4) Delta", "5) Echo", "6) Foxtrot", "7) " };
    for ([_]u16{ 40, 60, 90 }) |width| {
        for ([_]u16{ 5, 6, 9, 14 }) |max_rows| {
            for (labels, 0..) |label, index| {
                const projection = prompt.projection().?;
                try std.testing.expectEqual(index, projection.current_entry.?.choice_index);
                const text = try composeQuestionPanelText(std.testing.allocator, projection, width, max_rows);
                defer std.testing.allocator.free(text);

                try std.testing.expectEqual(max_rows, try questionPanelRowsForLayout(std.testing.allocator, projection, width, max_rows));
                try expectPanelRows(text, width, max_rows);
                try std.testing.expect(std.mem.find(u8, text, "Who should relay events?") != null);
                try std.testing.expect(std.mem.find(u8, text, label) != null);
                // A marker stands in for every option the window leaves out.
                const has_above = std.mem.find(u8, text, "↑ ") != null;
                const has_below = std.mem.find(u8, text, "↓ ") != null;
                try std.testing.expect(has_above or std.mem.find(u8, text, labels[0]) != null);
                try std.testing.expect(has_below or std.mem.find(u8, text, labels[labels.len - 1]) != null);
                if (index == 0) try std.testing.expect(!has_above);
                if (index + 1 == labels.len) try std.testing.expect(!has_below);
                prompt.moveChoice(1);
            }
        }
    }
}

test "tall question panel counts the options outside its window" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncTallTestQuestion(&prompt, "Who should relay events?");
    prompt.moveChoice(3);

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 90, 9);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "↑ 3 more") != null);
    try std.testing.expect(std.mem.find(u8, text, "4) Delta") != null);
    try std.testing.expect(std.mem.find(u8, text, "5) Echo") != null);
    try std.testing.expect(std.mem.find(u8, text, "↓ 2 more") != null);
    try std.testing.expect(std.mem.find(u8, text, "3) Charlie") == null);
    try std.testing.expect(std.mem.find(u8, text, "6) Foxtrot") == null);
}

test "a tall question panel's scroll markers fit a narrow terminal" {
    // A marker such as `    ↓ 2 more` is 12 columns wide, so a windowed
    // panel under 12 columns cuts it to keep each row inside the terminal.
    const alloc = std.testing.allocator;
    const Case = struct { question: []const u8, labels: []const []const u8 };
    for ([_]Case{
        .{ .question = "Pick one", .labels = &.{"Yes"} },
        .{ .question = "Pick one", .labels = &.{ "Yes", "No" } },
        .{ .question = "Which file should I keep?", .labels = &.{ "Yes", "No", "Maybe", "Later" } },
    }) |case| {
        var options: [4]types.QuestionOption = undefined;
        for (case.labels, 0..) |label, index| options[index] = .{ .label = label };
        var prompt = question_prompt.QuestionPrompt{};
        defer prompt.deinit(alloc);
        const entries = [_]types.QuestionBatchEntry{.{ .question = case.question, .options = options[0..case.labels.len] }};
        try prompt.syncFrom(alloc, &entries);
        var markers: usize = 0;
        // Under 8 columns an option row is wider than the panel too, its
        // indent and ordinal alone, so the check starts at 8.
        var cols: u16 = 8;
        while (cols <= 20) : (cols += 1) {
            const text = try composeQuestionPanelText(alloc, prompt.projection().?, cols, 4);
            defer alloc.free(text);
            var line_start: usize = 0;
            while (line_start < text.len) {
                const line = nextPanelLine(text, &line_start);
                errdefer std.debug.print("{s} at {d} columns: {s}\n", .{ case.question, cols, line });
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
                if (std.mem.find(u8, line, "↓") != null) markers += 1;
            }
        }
        // The marker still shows, cut to fit.
        try std.testing.expect(markers > 0);
    }
}

test "tall question panel shortens a long question before it hides the options" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncTallTestQuestion(
        &prompt,
        "Who should relay events to the chat panes when the app is closed and the user comes back later to a long thread that has many unread events?",
    );

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 40, 6);
    defer std.testing.allocator.free(text);
    try expectPanelRows(text, 40, 6);
    try std.testing.expect(std.mem.find(u8, text, "Who should relay events") != null);
    try std.testing.expect(std.mem.find(u8, text, "…") != null);
    try std.testing.expect(std.mem.find(u8, text, "unread events?") == null);
    try std.testing.expect(std.mem.find(u8, text, "1) Alpha") != null);
}

test "tall question panel keeps the cursor row of a long typed answer in view" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncTallTestQuestion(&prompt, "Who should relay events?");
    prompt.moveChoice(-1);
    for (0..12) |_| {
        for ("typed answer row ") |byte| _ = try prompt.apply(std.testing.allocator, .{ .insert_ascii = byte });
    }
    for ("FINISHED") |byte| _ = try prompt.apply(std.testing.allocator, .{ .insert_ascii = byte });

    const projection = prompt.projection().?;
    const text = try composeQuestionPanelText(std.testing.allocator, projection, 40, 6);
    defer std.testing.allocator.free(text);
    try expectPanelRows(text, 40, 6);
    try std.testing.expect(std.mem.find(u8, text, "FINISHED") != null);
    try std.testing.expect(std.mem.find(u8, text, reverse_style) != null);

    for (0..12 * 17 + 8) |_| _ = try prompt.apply(std.testing.allocator, .{ .edit_freeform = .cursor_left });
    const home = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 40, 6);
    defer std.testing.allocator.free(home);
    try expectPanelRows(home, 40, 6);
    try std.testing.expect(std.mem.find(u8, home, "7) ") != null);
    try std.testing.expect(std.mem.find(u8, home, reverse_style) != null);
    try std.testing.expect(std.mem.find(u8, home, "FINISHED") == null);
}

test "question panel row budget leaves the footer chrome on screen" {
    try std.testing.expectEqual(@as(u16, 35), questionPanelRowBudget(40, 0));
    try std.testing.expectEqual(@as(u16, 9), questionPanelRowBudget(14, 0));
    try std.testing.expectEqual(@as(u16, 7), questionPanelRowBudget(14, 2));
    try std.testing.expectEqual(min_panel_rows, questionPanelRowBudget(6, 0));
    try std.testing.expectEqual(min_panel_rows, questionPanelRowBudget(0, 0));
}

const markdown_test_question =
    "The migration can run in **two** ways:\n" ++
    "\n" ++
    "- `online`: no downtime, about two hours of slow writes\n" ++
    "- `offline`: ten minutes of downtime\n" ++
    "\n" ++
    "```sh\n" ++
    "fx migrate --mode online\n" ++
    "```\n" ++
    "\n" ++
    "Which one do you want?";

fn syncMarkdownTestQuestion(prompt: *question_prompt.QuestionPrompt, question: []const u8) !void {
    const options = [_]types.QuestionOption{
        .{ .label = "Online", .description = "No downtime." },
        .{ .label = "Offline", .description = "Ten minutes of downtime." },
    };
    const entries = [_]types.QuestionBatchEntry{.{ .question = question, .markdown = true, .options = &options }};
    try prompt.syncFrom(std.testing.allocator, &entries);
}

test "markdown question of several lines shows as the transcript shows a reply" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncMarkdownTestQuestion(&prompt, markdown_test_question);

    for ([_]u16{ 24, 44, 72, 120 }) |width| {
        const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
        defer std.testing.allocator.free(text);

        var line_start: usize = 0;
        var serialized: u16 = 0;
        while (line_start < text.len) : (serialized += 1) {
            const line = nextPanelLine(text, &line_start);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
        }
        try std.testing.expectEqual(
            serialized,
            try questionPanelRowsForLayout(std.testing.allocator, prompt.projection().?, width, unbounded_rows),
        );

        // The first line is body text, not a bold heading, and its emphasis shows.
        try std.testing.expect(std.mem.startsWith(u8, text, "  The migration can run"));
        try std.testing.expect(std.mem.find(u8, text, "\x1b[1mtwo\x1b[22m") != null);
        inline for (.{ "• ", "online", "offline", "fx", "migrate", "─ sh ─" }) |shown| {
            try std.testing.expect(std.mem.find(u8, text, shown) != null);
        }
        inline for (.{ "**", "`", "\n- " }) |syntax| {
            try std.testing.expect(std.mem.find(u8, text, syntax) == null);
        }

        // The options follow the question after one blank row.
        const question_end = std.mem.find(u8, text, "want?").?;
        const first_option = std.mem.find(u8, text, "1) Online").?;
        try std.testing.expect(question_end < first_option);
        try std.testing.expectEqual(@as(usize, 2), std.mem.countScalar(u8, text[question_end..first_option], '\n'));
    }
}

test "markdown question of one line stays the bold heading with its inline styles" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncMarkdownTestQuestion(
        &prompt,
        "Should the build use `pnpm` or **npm** for the workspace install step in every package?",
    );

    const width: u16 = 40;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
    defer std.testing.allocator.free(text);
    try expectQuestionPanelRowsMatch(&prompt, width);

    var line_start: usize = 0;
    var question_rows: usize = 0;
    while (line_start < text.len) {
        const line = nextPanelLine(text, &line_start);
        if (line.len == 0) break;
        question_rows += 1;
        try std.testing.expect(std.mem.startsWith(u8, line, ui_render.bold_style ++ "  "));
        try std.testing.expect(std.mem.endsWith(u8, line, ui_render.reset_style));
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
    }
    try std.testing.expect(question_rows >= 3);
    try std.testing.expect(std.mem.find(u8, text, "pnpm") != null);
    try std.testing.expect(std.mem.find(u8, text, "`") == null);
    try std.testing.expect(std.mem.find(u8, text, "**") == null);
    // Bold comes back after the emphasis closes it.
    try std.testing.expect(std.mem.find(u8, text, "npm\x1b[22m" ++ ui_render.bold_style) != null);
}

test "plain question text is never read as markdown" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    const options = [_]types.QuestionOption{
        .{ .label = "Accept", .description = null },
        .{ .label = "Decline", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Server asks for **token** in `field_name`", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 80, unbounded_rows);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(
        u8,
        text,
        "  " ++ ui_render.bold_style ++ "Server asks for **token** in `field_name`" ++ ui_render.reset_style ++ "\n",
    ));
}

test "markdown question that draws nothing shows as it was written" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncMarkdownTestQuestion(&prompt, "[^note]: unused");

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 60, unbounded_rows);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "  " ++ ui_render.bold_style ++ "[^note]: unused" ++ ui_render.reset_style ++ "\n"));
    try expectQuestionPanelRowsMatch(&prompt, 60);
}

test "tall markdown question gives up rows before the options do" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncMarkdownTestQuestion(&prompt, markdown_test_question);
    prompt.moveChoice(1);

    const width: u16 = 60;
    const full = try questionPanelRowsForLayout(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
    for ([_]u16{ 5, 8, 12 }) |max_rows| {
        try std.testing.expect(full > max_rows);
        const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, max_rows);
        defer std.testing.allocator.free(text);
        try expectPanelRows(text, width, max_rows);
        try std.testing.expectEqual(max_rows, try questionPanelRowsForLayout(std.testing.allocator, prompt.projection().?, width, max_rows));

        try std.testing.expect(std.mem.startsWith(u8, text, "  The migration can run"));
        try std.testing.expect(std.mem.find(u8, text, "…") != null);
        try std.testing.expect(std.mem.find(u8, text, "Which one do you want?") == null);
        try std.testing.expect(std.mem.find(u8, text, "2) Offline") != null);
    }
}

test "a cut question row closes its link and keeps its indent" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeRowWithEllipsis(&out.writer, "  See \x1b]8;id=fx-1;https://fx.sh\x1b\\\x1b[4mthe long docs page\x1b[24m\x1b]8;;\x1b\\", 12);
    try std.testing.expectEqualStrings(
        "  See \x1b]8;id=fx-1;https://fx.sh\x1b\\\x1b[4mthe l" ++ link_close ++ "…" ++ ui_render.reset_style,
        out.written(),
    );

    // A link that closed before the cut gets no second close.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  See \x1b]8;;https://fx.sh\x1b\\docs\x1b]8;;\x1b\\ and the rest of it", 14);
    try std.testing.expectEqualStrings("  See \x1b]8;;https://fx.sh\x1b\\docs\x1b]8;;\x1b\\ an…" ++ ui_render.reset_style, out.written());

    // A link that opens after the cut draws nothing, so it needs no close.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  plain words first \x1b]8;;https://fx.sh\x1b\\link\x1b]8;;\x1b\\", 12);
    try std.testing.expectEqualStrings("  plain wor…" ++ ui_render.reset_style, out.written());

    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  short   ", 40);
    try std.testing.expectEqualStrings("  short…" ++ ui_render.reset_style, out.written());

    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "", 40);
    try std.testing.expectEqualStrings("  …" ++ ui_render.reset_style, out.written());

    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "    ", 40);
    try std.testing.expectEqualStrings("  …" ++ ui_render.reset_style, out.written());
}

test "a cut question row with only a mark before its cut is blank" {
    // A zero-width mark does not count as the row's text, so the row never
    // draws it alone before the ellipsis, or on its indent.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]struct { row: []const u8, budget: usize }{
        .{ .row = "\u{0301}\u{6f22}", .budget = 2 },
        .{ .row = "  \u{0301}\u{6f22}", .budget = 3 },
        .{ .row = "  \x1b[1m\u{0301}\u{6f22}", .budget = 3 },
    }) |case| {
        out.clearRetainingCapacity();
        try writeRowWithEllipsis(&out.writer, case.row, case.budget);
        try std.testing.expectEqualStrings("  …" ++ ui_render.reset_style, out.written());
    }
    // A mark after drawn text stays with it.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  a\u{0301}\u{6f22}", 4);
    try std.testing.expectEqualStrings("  a\u{0301}…" ++ ui_render.reset_style, out.written());
}

test "a cut question row drops the blank before its cut with the mark after it" {
    // A mark after a blank the cut drops does not count as text, so the
    // blank never comes back before the ellipsis with the mark on it.
    // A no-break space and an ideographic space are blanks too.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]struct { row: []const u8, budget: usize }{
        .{ .row = "  hello \u{0301}world", .budget = 9 },
        .{ .row = "  hello\u{00A0}\u{0301}world", .budget = 9 },
        .{ .row = "  hello\u{3000}\u{0301}world", .budget = 10 },
        .{ .row = "  hello\u{3000}world", .budget = 10 },
    }) |case| {
        out.clearRetainingCapacity();
        try writeRowWithEllipsis(&out.writer, case.row, case.budget);
        try std.testing.expectEqualStrings("  hello…" ++ ui_render.reset_style, out.written());
    }
    // A mark right after drawn text still stays with it.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  hello\u{0301} world", 9);
    try std.testing.expectEqualStrings("  hello\u{0301}…" ++ ui_render.reset_style, out.written());
}

test "a cut question row writes no sequence of the text it leaves out" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    // The cut falls right at a link: its opener and style go with it, so
    // the ellipsis is plain and no empty link opens and closes.
    try writeRowWithEllipsis(&out.writer, "  plain words\x1b]8;;https://fx.sh\x1b\\\x1b[4m\x1b[38;5;75mX\x1b[39m\x1b[24m\x1b]8;;\x1b\\", 14);
    try std.testing.expectEqualStrings("  plain words…" ++ ui_render.reset_style, out.written());

    // A wide character that does not fit leaves out its style too.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  abc\x1b[1m日本", 7);
    try std.testing.expectEqualStrings("  abc…" ++ ui_render.reset_style, out.written());

    // A link that ends right at the cut still closes before the ellipsis.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  \x1b]8;id=fx-2;https://fx.sh\x1b\\docs\x1b]8;;\x1b\\ and more", 7);
    try std.testing.expectEqualStrings("  \x1b]8;id=fx-2;https://fx.sh\x1b\\docs" ++ link_close ++ "…" ++ ui_render.reset_style, out.written());

    // Sequences before a unit that fits still apply, and so do the ones at
    // the end of a row that fits.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  \x1b[1mab\x1b[22m", 40);
    try std.testing.expectEqualStrings("  \x1b[1mab\x1b[22m…" ++ ui_render.reset_style, out.written());

    // A link that starts with a space that fits: the space is dropped at the
    // cut, and so are the opener and style that go with it.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  plain words\x1b]8;;https://fx.sh\x1b\\\x1b[4m Xyz\x1b[24m\x1b]8;;\x1b\\", 15);
    try std.testing.expectEqualStrings("  plain words…" ++ ui_render.reset_style, out.written());

    // A link that starts with a combining mark: the mark goes with the
    // character after it, which does not fit.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  plain words\x1b]8;;https://fx.sh\x1b\\\x1b[4m\u{0301}X\x1b[24m\x1b]8;;\x1b\\", 14);
    try std.testing.expectEqualStrings("  plain words…" ++ ui_render.reset_style, out.written());

    // A style that ends before a dropped space ends with it, so the
    // ellipsis keeps the drawn text's style, as at any cut.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  \x1b[1mab\x1b[22m cd", 6);
    try std.testing.expectEqualStrings("  \x1b[1mab…" ++ ui_render.reset_style, out.written());

    // A mark after the sequences at the end of a row that fits follows no
    // drawn character: it stays out, and does not join the last one.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  plain words \x1b[4m\u{0301}\x1b[24m", 40);
    try std.testing.expectEqualStrings("  plain words\x1b[4m\x1b[24m…" ++ ui_render.reset_style, out.written());

    // A mark right after a drawn character stays with it.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  plain words\u{0301}\x1b]8;;https://fx.sh\x1b\\\x1b[4mX\x1b[24m\x1b]8;;\x1b\\", 14);
    try std.testing.expectEqualStrings("  plain words\u{0301}…" ++ ui_render.reset_style, out.written());

    // A sequence after the row that is no link leaves the drawn text's link
    // open, so it still closes before the ellipsis.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  \x1b]8;;https://fx.sh\x1b\\docs\x1b]8;bad\x1b\\", 40);
    try std.testing.expectEqualStrings("  \x1b]8;;https://fx.sh\x1b\\docs\x1b]8;bad\x1b\\" ++ link_close ++ "…" ++ ui_render.reset_style, out.written());

    // A link that ends before a dropped space still closes before the
    // ellipsis, and once.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  \x1b]8;;https://fx.sh\x1b\\docs\x1b]8;;\x1b\\ more", 8);
    try std.testing.expectEqualStrings("  \x1b]8;;https://fx.sh\x1b\\docs" ++ link_close ++ "…" ++ ui_render.reset_style, out.written());

    // A link that opens at the end of a row that fits holds no cell, so it
    // is left out and the ellipsis stays out of it, with no empty link
    // pair.
    out.clearRetainingCapacity();
    try writeRowWithEllipsis(&out.writer, "  ab\x1b]8;;https://fx.sh\x1b\\", 40);
    try std.testing.expectEqualStrings("  ab…" ++ ui_render.reset_style, out.written());
}

test "a base style comes back only after a sequence that ends it" {
    inline for (.{ "\x1b[m", "\x1b[0m", "\x1b[22m", "\x1b[1;22m", "\x1b[22;39m", "\x1b[0;38;5;245m" }) |sequence| {
        try std.testing.expect(sgrEnds(sequence, .bold));
    }
    inline for (.{
        "\x1b[1m",
        "\x1b[39m",
        "\x1b[24m",
        "\x1b[38;5;22m",
        "\x1b[48;5;0m",
        "\x1b[38;2;22;0;22m",
        "\x1b[38:5:22m",
        "\x1b]8;;\x1b\\",
        "\x1b[2K",
    }) |sequence| {
        try std.testing.expect(!sgrEnds(sequence, .bold));
    }

    inline for (.{ "\x1b[m", "\x1b[0m", "\x1b[39m", "\x1b[22;39m", "\x1b[39;49m" }) |sequence| {
        try std.testing.expect(sgrEnds(sequence, .foreground));
    }
    inline for (.{ "\x1b[22m", "\x1b[24m", "\x1b[49m", "\x1b[38;5;39m", "\x1b[38;2;39;39;39m", "\x1b[4m" }) |sequence| {
        try std.testing.expect(!sgrEnds(sequence, .foreground));
    }
}

fn syncMarkdownDescriptionQuestion(prompt: *question_prompt.QuestionPrompt, markdown: bool) !void {
    const options = [_]types.QuestionOption{
        .{ .label = "pnpm", .description = "Uses `pnpm install --frozen-lockfile`.\n**Fastest** in CI, see [docs](https://fx.sh/docs)." },
        .{ .label = "npm", .description = "Steps:\n- run `npm ci`\n- no new tool" },
    };
    const entries = [_]types.QuestionBatchEntry{.{
        .question = "Which package manager?",
        .markdown = markdown,
        .options = &options,
    }};
    try prompt.syncFrom(std.testing.allocator, &entries);
}

test "markdown descriptions render in their column on the dim base style" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncMarkdownDescriptionQuestion(&prompt, true);

    // Two columns at 96 and 60, the description under the label at 40.
    for ([_]u16{ 96, 60, 40 }) |width| {
        const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
        defer std.testing.allocator.free(text);
        try expectQuestionPanelRowsMatch(&prompt, width);

        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(std.testing.allocator);
        try appendWithoutAnsi(&plain, text);
        inline for (.{ "`", "**", "](", "\n- ", "- run" }) |syntax| {
            try std.testing.expect(std.mem.find(u8, plain.items, syntax) == null);
        }
        inline for (.{ "Fastest", "docs", "• run npm ci", "• no new tool", "Steps:" }) |shown| {
            try std.testing.expect(std.mem.find(u8, plain.items, shown) != null);
        }

        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
        }

        // Emphasis shows, and the grey base returns after each styled word.
        const bold_then_dim = try std.testing.allocator.print("\x1b[1mFastest\x1b[22m in CI", .{});
        defer std.testing.allocator.free(bold_then_dim);
        try std.testing.expect(std.mem.find(u8, text, bold_then_dim) != null);
        const code_then_dim = try std.testing.allocator.print("\x1b[39m{s}", .{ui_render.dim_style});
        defer std.testing.allocator.free(code_then_dim);
        try std.testing.expect(std.mem.find(u8, text, code_then_dim) != null);
        const dim_start = try std.testing.allocator.print("{s}Uses ", .{ui_render.dim_style});
        defer std.testing.allocator.free(dim_start);
        try std.testing.expect(std.mem.find(u8, text, dim_start) != null);
    }

    // In two columns, each description row starts in the description column.
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 96, unbounded_rows);
    defer std.testing.allocator.free(text);
    const column = questionDescriptionColumn(96) - 1;
    try expectVisibleIndentBefore(text, "Uses ", column);
    try expectVisibleIndentBefore(text, "Fastest", column);
    try expectVisibleIndentBefore(text, "Steps:", column);
    try expectVisibleIndentBefore(text, "• ", column);
}

test "plain descriptions stay as written" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncMarkdownDescriptionQuestion(&prompt, false);

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 96, unbounded_rows);
    defer std.testing.allocator.free(text);
    try expectQuestionPanelRowsMatch(&prompt, 96);
    inline for (.{ "Uses `pnpm install --frozen-lockfile`.", "**Fastest** in CI, see [docs](https://fx.sh/docs).", "- run `npm ci`" }) |literal| {
        try std.testing.expect(std.mem.find(u8, text, literal) != null);
    }
}

test "tall markdown descriptions scroll with the selection in a short panel" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncMarkdownDescriptionQuestion(&prompt, true);

    const width: u16 = 40;
    for ([_][]const u8{ "1) pnpm", "2) npm", "3) " }) |label| {
        const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, 6);
        defer std.testing.allocator.free(text);
        try expectPanelRows(text, width, 6);
        try std.testing.expectEqual(@as(u16, 6), try questionPanelRowsForLayout(std.testing.allocator, prompt.projection().?, width, 6));
        try std.testing.expect(std.mem.find(u8, text, label) != null);
        prompt.moveChoice(1);
    }
}

test "resolved markdown question keeps its shape under the ordinal" {
    const answers = [_]types.QuestionAnswer{
        .{ .question = markdown_test_question, .answer = "Online" },
        .{ .question = "Push `main` after the checks **pass**?", .answer = "Yes" },
    };
    for ([_]u16{ 30, 60, 100 }) |cols| {
        const text = try composeResolvedQuestionAnswers(std.testing.allocator, &answers, cols);
        defer std.testing.allocator.free(text);

        try std.testing.expect(std.mem.startsWith(u8, text, "  1) The migration can run"));
        try std.testing.expect(std.mem.find(u8, text, "\n  2) Push ") != null);
        inline for (.{ "**", "`", "\n     - " }) |syntax| {
            try std.testing.expect(std.mem.find(u8, text, syntax) == null);
        }
        inline for (.{ "     \x1b[2m• \x1b[22m", "─ sh ─", "migrate", "\x1b[1mpass\x1b[22m" }) |shown| {
            try std.testing.expect(std.mem.find(u8, text, shown) != null);
        }
        // Each answer hangs under the last row of its question.
        const first_answer = try std.testing.allocator.print("want?\n{s}     Online", .{ui_render.statusline_style});
        defer std.testing.allocator.free(first_answer);
        try std.testing.expect(std.mem.find(u8, text, first_answer) != null);
        const last_answer = try std.testing.allocator.print("{s}     Yes{s}\n", .{ ui_render.statusline_style, ui_render.reset_style });
        defer std.testing.allocator.free(last_answer);
        try std.testing.expect(std.mem.endsWith(u8, text, last_answer));

        var rows: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| : (rows += 1) {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            if (line.len == 0) continue;
            var plain: std.ArrayList(u8) = .empty;
            defer plain.deinit(std.testing.allocator);
            try appendWithoutAnsi(&plain, line);
            const numbered = std.mem.startsWith(u8, plain.items, "  1) ") or std.mem.startsWith(u8, plain.items, "  2) ");
            try std.testing.expect(numbered or std.mem.startsWith(u8, plain.items, "     "));
        }
    }
}

test "resolved question falls back to plain text when markdown cannot fit" {
    const answers = [_]types.QuestionAnswer{.{ .question = "Use **bold**?", .answer = "Yes" }};
    const text = try composeResolvedQuestionAnswers(std.testing.allocator, &answers, 8);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "  1) Use"));
    try std.testing.expect(std.mem.find(u8, text, "**") != null);
}

test "question panel row measurement matches serialized panel rows" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "One", .description = null },
        .{ .label = "Two", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Q0?", .options = &options },
        .{ .question = "Q1?", .options = &options },
        .{ .question = "Q2?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    try expectQuestionPanelRowsMatch(&prompt, 50);

    _ = try prompt.apply(std.testing.allocator, .submit);
    try expectQuestionPanelRowsMatch(&prompt, 50);

    prompt.moveChoice(-1);
    _ = try prompt.apply(std.testing.allocator, .{ .insert_ascii = 'x' });
    try expectQuestionPanelRowsMatch(&prompt, 16);

    _ = try prompt.apply(std.testing.allocator, .submit);
    _ = try prompt.apply(std.testing.allocator, .submit);
    try expectQuestionPanelRowsMatch(&prompt, 50);
}

fn expectQuestionPanelRowsMatch(
    prompt: *const question_prompt.QuestionPrompt,
    width: u16,
) !void {
    const projection = prompt.projection().?;
    const text = try composeQuestionPanelText(std.testing.allocator, projection, width, unbounded_rows);
    defer std.testing.allocator.free(text);

    var line_start: usize = 0;
    var serialized_rows: u16 = 0;
    while (line_start < text.len) {
        _ = nextPanelLine(text, &line_start);
        serialized_rows += 1;
    }

    const measured_rows = try questionPanelRowsForLayout(std.testing.allocator, projection, width, unbounded_rows);
    try std.testing.expectEqual(serialized_rows, measured_rows);
}

test "compose question resolutions emits answered summary block" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Q0?", .options = &options },
        .{ .question = "Q1?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    _ = try prompt.apply(std.testing.allocator, .submit);
    prompt.moveChoice(1);
    _ = try prompt.apply(std.testing.allocator, .submit);

    const text = try composeQuestionResolutions(std.testing.allocator, &prompt, false, 60);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.startsWith(u8, text, "  1) Q0?\n"));
    try std.testing.expect(std.mem.find(u8, text, "     Alpha") != null);
    try std.testing.expect(std.mem.find(u8, text, "\n  2) Q1?\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "     Beta") != null);
    try std.testing.expect(std.mem.find(u8, text, "User answered") == null);

    const cancelled_text = try composeQuestionResolutions(std.testing.allocator, &prompt, true, 60);
    defer std.testing.allocator.free(cancelled_text);
    const expected_cancelled = try std.testing.allocator.print(
        "{s}▪{s} Cancelled\n",
        .{ ui_render.red_style, ui_render.reset_style },
    );
    defer std.testing.allocator.free(expected_cancelled);
    try std.testing.expectEqualStrings(expected_cancelled, cancelled_text);
}

test "resolved question answers use the live resolution layout at every width" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Thorough", .description = null },
        .{ .label = "Fast", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Which verification depth should I use?", .options = &options },
        .{ .question = "Should I ship it?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    _ = try prompt.apply(std.testing.allocator, .submit);
    _ = try prompt.apply(std.testing.allocator, .submit);

    const answers = [_]types.QuestionAnswer{
        .{ .question = "Which verification depth should I use?", .answer = "Thorough" },
        .{ .question = "Should I ship it?", .answer = "Thorough" },
    };
    for ([_]u16{ 60, 12 }) |cols| {
        const live = try composeQuestionResolutions(std.testing.allocator, &prompt, false, cols);
        defer std.testing.allocator.free(live);
        const replay = try composeResolvedQuestionAnswers(std.testing.allocator, &answers, cols);
        defer std.testing.allocator.free(replay);
        try std.testing.expectEqualStrings(live, replay);
    }
}

test "resolved multiline question fields keep every row inside the transcript rail" {
    const answers = [_]types.QuestionAnswer{.{
        .question = "Choose one\ncarefully",
        .answer = "line-one\nline-two\nline-three",
    }};
    const text = try composeResolvedQuestionAnswers(std.testing.allocator, &answers, 60);
    defer std.testing.allocator.free(text);

    const expected = try std.testing.allocator.print(
        "  1) Choose one\n" ++
            "     carefully\n" ++
            "{s}     line-one{s}\n" ++
            "{s}     line-two{s}\n" ++
            "{s}     line-three{s}\n",
        .{
            ui_render.statusline_style, ui_render.reset_style,
            ui_render.statusline_style, ui_render.reset_style,
            ui_render.statusline_style, ui_render.reset_style,
        },
    );
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, text);
}

test "resolved long question and answer wrap into hanging continuation rows" {
    const answers = [_]types.QuestionAnswer{.{
        .question = "Should the background summary cover only the assistant's written reply, or its entire completed turn including tool calls and results?",
        .answer = "Cover the entire completed turn including tool calls and results while keeping the latest user context visible",
    }};
    const width: u16 = 40;
    const text = try composeResolvedQuestionAnswers(std.testing.allocator, &answers, width);
    defer std.testing.allocator.free(text);

    // Nothing trails off: every word survives and no ellipsis is emitted.
    try std.testing.expect(std.mem.find(u8, text, "…") == null);
    try std.testing.expect(std.mem.find(u8, text, "results?") != null);
    try std.testing.expect(std.mem.find(u8, text, "context visible") != null);

    // Continuation rows hang under the question text ("  1) " is 5 wide).
    try std.testing.expect(std.mem.startsWith(u8, text, "  1) Should the background summary"));

    var rows: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| : (rows += 1) {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
        if (rows == 0 or line.len == 0) continue;
        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(std.testing.allocator);
        try appendWithoutAnsi(&plain, line);
        try std.testing.expect(std.mem.startsWith(u8, plain.items, "     "));
        try std.testing.expect(plain.items[5] != ' ');
    }
    try std.testing.expect(rows > 6);
}

fn appendWithoutAnsi(out: *std.ArrayList(u8), text: []const u8) !void {
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(text, index);
            continue;
        }
        try out.append(std.testing.allocator, text[index]);
        index += 1;
    }
}

test "resolved multiline answers use the same live and replay layout" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Choose one?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    prompt.moveChoice(-1);
    try std.testing.expectEqual(
        question_prompt.FreeformInsertResult.inserted,
        try prompt.insertFreeformSlice(std.testing.allocator, "line-one\nline-two", 64),
    );
    try std.testing.expectEqual(
        question_prompt.QuestionInputEvent.all_decided,
        try prompt.apply(std.testing.allocator, .submit),
    );

    const answers = [_]types.QuestionAnswer{.{
        .question = "Choose one?",
        .answer = "line-one\nline-two",
    }};
    for ([_]u16{ 60, 12 }) |cols| {
        const live = try composeQuestionResolutions(std.testing.allocator, &prompt, false, cols);
        defer std.testing.allocator.free(live);
        const replay = try composeResolvedQuestionAnswers(std.testing.allocator, &answers, cols);
        defer std.testing.allocator.free(replay);
        try std.testing.expectEqualStrings(live, replay);
    }
}

test "a typed answer draws no control codepoint, selected or not" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    const options = [_]types.QuestionOption{
        .{ .label = "Yes", .description = "go ahead" },
        .{ .label = "No", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    prompt.moveChoice(-1);
    _ = try prompt.insertFreeformSlice(std.testing.allocator, "q\u{85}x\u{9b}31m o\u{80}k", 64);

    for ([_]bool{ true, false }) |selected| {
        if (!selected) prompt.moveChoice(-1);
        const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 60, unbounded_rows);
        defer std.testing.allocator.free(text);
        for ([_][]const u8{ "\u{85}", "\u{9b}", "\u{80}" }) |control| {
            try std.testing.expect(std.mem.find(u8, text, control) == null);
        }
        try std.testing.expect(std.mem.find(u8, text, "qx31m") != null);
    }
}

test "a typed answer that is not selected keeps its lines" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    const options = [_]types.QuestionOption{
        .{ .label = "Yes", .description = "go ahead" },
        .{ .label = "No", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    prompt.moveChoice(-1);
    _ = try prompt.insertFreeformSlice(std.testing.allocator, "line-one\nx\u{85}y\nline-three", 64);
    prompt.moveChoice(-1);

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 60, unbounded_rows);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "line-onexy") == null);
    try std.testing.expect(std.mem.find(u8, text, "\u{85}") == null);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var found: usize = 0;
    while (lines.next()) |line| {
        for ([_][]const u8{ "line-one", "xy", "line-three" }) |part| {
            if (std.mem.find(u8, line, part) != null) found += 1;
        }
    }
    try std.testing.expect(found >= 3);
    try std.testing.expect(std.mem.find(u8, text, "line-one") != null);
}

test "the answer cursor shows on a control the answer starts or ends with" {
    const Case = struct { answer: []const u8, left_moves: usize, drawn: []const u8 };
    const cases = [_]Case{
        .{ .answer = "\u{85}hello", .left_moves = 6, .drawn = reverse_style ++ "h" },
        .{ .answer = "hello\u{9b}", .left_moves = 1, .drawn = reverse_style ++ " " },
    };
    for (cases) |case| {
        var prompt = question_prompt.QuestionPrompt{};
        defer prompt.deinit(std.testing.allocator);
        const options = [_]types.QuestionOption{
            .{ .label = "Yes", .description = "go ahead" },
            .{ .label = "No", .description = null },
        };
        const entries = [_]types.QuestionBatchEntry{
            .{ .question = "Should we proceed?", .options = &options },
        };
        try prompt.syncFrom(std.testing.allocator, &entries);
        prompt.moveChoice(-1);
        _ = try prompt.insertFreeformSlice(std.testing.allocator, case.answer, 64);
        for (0..case.left_moves) |_| prompt.freeformCursorLeft();

        const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 60, unbounded_rows);
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.find(u8, text, case.drawn) != null);
    }
}

fn composeAnswerPanelForTest(answer: []const u8, left_moves: usize, row_budget: u16) ![]u8 {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    const options = [_]types.QuestionOption{
        .{ .label = "Yes", .description = "go ahead" },
        .{ .label = "No", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    prompt.moveChoice(-1);
    _ = try prompt.insertFreeformSlice(std.testing.allocator, answer, 8192);
    for (0..left_moves) |_| prompt.freeformCursorLeft();
    return composeQuestionPanelText(std.testing.allocator, prompt.projection().?, row_budget, unbounded_rows);
}

test "the answer cursor shows on a control right after a full row" {
    // Option 3 starts after a 7 column prefix, so 40 columns leave 33 for the answer.
    const full_row = text_utils.repeat("a", 33);
    const Case = struct { answer: []const u8, left_moves: usize, drawn: []const u8 };
    const cases = [_]Case{
        .{ .answer = full_row ++ "\u{9b}", .left_moves = 1, .drawn = reverse_style ++ " " },
        .{ .answer = full_row ++ "\u{85}hello", .left_moves = 6, .drawn = reverse_style ++ "h" },
        .{ .answer = full_row ++ "\u{85}\nsecond", .left_moves = 8, .drawn = reverse_style ++ " " },
    };
    for (cases) |case| {
        const text = try composeAnswerPanelForTest(case.answer, case.left_moves, 40);
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.find(u8, text, case.drawn) != null);
    }
}

test "the answer after a full row of many combining marks reads each unit about once" {
    const answer = text_utils.repeat("a", 33) ++ text_utils.repeat("\u{301}", 2000) ++ "Z";
    const reads_before = display_width.unitReadsForTest();
    const text = try composeAnswerPanelForTest(answer, 0, 40);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "Z") != null);
    try std.testing.expect(display_width.unitReadsForTest() - reads_before < 100 * answer.len);
}

test "the answer cursor on a long run of controls reads each unit about once" {
    const answer = text_utils.repeat("\u{85}", 2045) ++ "hello";
    const reads_before = display_width.unitReadsForTest();
    const text = try composeAnswerPanelForTest(answer, 2050, 60);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, reverse_style ++ "h") != null);
    try std.testing.expect(display_width.unitReadsForTest() - reads_before < 100 * answer.len);
}

test "compose question panel hides placeholder when freeform slot is selected" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Yes", .description = "go ahead" },
        .{ .label = "No", .description = null },
        .{ .label = "Maybe", .description = "decide later" },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    prompt.moveChoice(-1);

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 60, unbounded_rows);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, question_prompt.freeform_option_label) == null);
    try std.testing.expect(std.mem.find(u8, text, "\x1b[7m") != null);
}

test "compose question panel shows dim placeholder when freeform slot is not selected" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Yes", .description = "go ahead" },
        .{ .label = "No", .description = null },
        .{ .label = "Maybe", .description = "decide later" },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 60, unbounded_rows);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, question_prompt.freeform_option_label) != null);
    try std.testing.expect(std.mem.find(u8, text, ui_render.dim_style) != null);
}

test "compose question panel renders typed buffer in place of placeholder" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Yes", .description = "go ahead" },
        .{ .label = "No", .description = null },
        .{ .label = "Maybe", .description = "decide later" },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    prompt.moveChoice(-1);
    _ = try prompt.apply(std.testing.allocator, .{ .insert_ascii = 'h' });
    _ = try prompt.apply(std.testing.allocator, .{ .insert_ascii = 'i' });

    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, 60, unbounded_rows);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "hi") != null);
    try std.testing.expect(std.mem.find(u8, text, "\x1b[7m") != null);
}

test "selected freeform answer wraps into measured continuation rows" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Yes", .description = "go ahead" },
        .{ .label = "No", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    prompt.moveChoice(-1);

    const answer = "abcdefghijklmnopqrstuvwxyz0123456789";
    for (answer) |byte| _ = try prompt.apply(std.testing.allocator, .{ .insert_ascii = byte });

    const width: u16 = 24;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "abcdefghijklmnopq") != null);
    try std.testing.expect(std.mem.find(u8, text, "rstuvwxyz01234567") != null);
    try std.testing.expect(std.mem.find(u8, text, "89") != null);
    try std.testing.expect(std.mem.find(u8, text, "…") == null);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
    }

    const measured_rows = try questionPanelRowsForLayout(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
    try std.testing.expectEqual(@as(u16, 9), measured_rows);
    try expectQuestionPanelRowsMatch(&prompt, width);
}

test "long predefined answer labels wrap into measured continuation rows" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Run the complete verification suite before pushing", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Which action should I take?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const width: u16 = 32;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "  1) Run the complete") != null);
    try std.testing.expect(std.mem.find(u8, text, "❯") == null);
    // The continuation rows are 25 columns, and "verification suite before"
    // fills one exactly, so its last word stays on that row.
    try expectVisibleIndentBefore(text, "verification suite before", 7);
    try expectVisibleIndentBefore(text, "pushing", 7);
    try std.testing.expect(std.mem.find(u8, text, "Run the complete…") == null);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
    }

    try expectQuestionPanelRowsMatch(&prompt, width);
}

test "long answer descriptions wrap in their measured column" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{
            .label = "Thorough",
            .description = "Run the complete verification suite before pushing this branch",
        },
        .{ .label = "Skip", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Which action should I take?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const width: u16 = 60;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
    defer std.testing.allocator.free(text);
    const description_indent = questionDescriptionColumn(width) - 1;

    try expectVisibleIndentBefore(text, "Run the complete verification", description_indent);
    try expectVisibleIndentBefore(text, "suite before pushing this", description_indent);
    try expectVisibleIndentBefore(text, "branch", description_indent);
    try std.testing.expect(std.mem.find(u8, text, "Run the complete verification…") == null);
    try expectQuestionPanelRowsMatch(&prompt, width);
}

fn expectVisibleIndentBefore(text: []const u8, needle: []const u8, expected: usize) !void {
    const needle_start = std.mem.find(u8, text, needle) orelse return error.TestExpectedEqual;
    const line_start = if (std.mem.findScalarLast(u8, text[0..needle_start], '\n')) |newline|
        newline + 1
    else
        0;
    try std.testing.expectEqual(
        expected,
        display_width.visibleWidthIgnoringAnsi(text[line_start..needle_start]),
    );
}

test "freeform cursor moves to a continuation row at an exact wrap boundary" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Yes", .description = null },
        .{ .label = "No", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    prompt.moveChoice(-1);

    // Exactly the freeform content width at 24 cols (24 - 7 prefix), so the
    // cursor lands on a synthetic continuation row.
    const answer = "abcdefghijklmnopq";
    for (answer) |byte| _ = try prompt.apply(std.testing.allocator, .{ .insert_ascii = byte });

    const width: u16 = 24;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "\n       \x1b[7m ") != null);
    try std.testing.expectEqual(@as(u16, 7), try questionPanelRowsForLayout(std.testing.allocator, prompt.projection().?, width, unbounded_rows));
    try expectQuestionPanelRowsMatch(&prompt, width);
}

test "pasted freeform newlines render as measured continuation rows" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Yes", .description = null },
        .{ .label = "No", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    prompt.moveChoice(-1);
    try std.testing.expectEqual(
        question_prompt.FreeformInsertResult.inserted,
        try prompt.insertFreeformSlice(std.testing.allocator, "first line\nsecond line", 128),
    );

    const width: u16 = 24;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, unbounded_rows);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "first line") != null);
    try std.testing.expect(std.mem.find(u8, text, "second line") != null);
    try std.testing.expectEqual(@as(u16, 7), try questionPanelRowsForLayout(std.testing.allocator, prompt.projection().?, width, unbounded_rows));
    try expectQuestionPanelRowsMatch(&prompt, width);
}

test "the question panel draws the control bytes of a question, its labels and descriptions as text" {
    // The panel draws a plain question, each label and a plain description
    // as text, so no escape in one reaches the terminal (RULES S8).
    // `ask_user_question` makes its own text safe, but fx's own
    // questions can hold outside text, such as the daily limit's model name.
    const alloc = std.testing.allocator;
    const raw = "a \x1b[2J b \x1b[31mred c \x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\ d \xc2\x9b31m e";
    for ([_]bool{ false, true }) |markdown| {
        errdefer std.debug.print("markdown {}\n", .{markdown});
        var prompt = question_prompt.QuestionPrompt{};
        defer prompt.deinit(alloc);
        const options = [_]types.QuestionOption{
            .{ .label = "one " ++ raw, .description = "first " ++ raw },
            .{ .label = "two" },
        };
        const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick " ++ raw, .markdown = markdown, .options = &options }};
        try prompt.syncFrom(alloc, &entries);
        const text = try composeQuestionPanelText(alloc, prompt.projection().?, 160, 40);
        defer alloc.free(text);
        for ([_][]const u8{ "\x1b[2J", "\x1b[31m", "\x1b]8;;https://example.com", "\xc2\x9b" }) |control| {
            errdefer std.debug.print("raw {f} in {f}\n", .{ std.zig.fmtString(control), std.zig.fmtString(text) });
            try std.testing.expect(std.mem.find(u8, text, control) == null);
        }
        for ([_][]const u8{ "\\x1b[2J", "\\u{009b}31m" }) |shown| {
            errdefer std.debug.print("no {s} in {f}\n", .{ shown, std.zig.fmtString(text) });
            try std.testing.expect(std.mem.count(u8, text, shown) >= 3);
        }
    }
}

fn countRenderedPanelReverseCursors(alloc: Allocator, text: []const u8, cols: u16) !usize {
    const vt_emulator = @import("../../core/terminal/engine.zig");
    const row_text = @import("row_text.zig");
    var total: usize = 0;
    var line_start: usize = 0;
    while (line_start < text.len) {
        const line = nextPanelLine(text, &line_start);
        var clipped: std.ArrayList(u8) = .empty;
        defer clipped.deinit(alloc);
        try row_text.appendClipped(alloc, &clipped, line, cols);
        try clipped.appendSlice(alloc, ui_render.reset_style);

        var grid = try vt_emulator.Grid.init(alloc, cols, 1);
        defer grid.deinit();
        try grid.feed(clipped.items);
        var col: u16 = 1;
        while (col <= cols) : (col += 1) {
            const cell = grid.cellAt(1, col).?;
            if (cell.style.flags.reverse and cell.codepoint != 0) total += 1;
        }
    }
    return total;
}

test "freeform answer shows one cursor after moving off a trailing newline" {
    const alloc = std.testing.allocator;
    const options = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = "first" },
        .{ .label = "Beta", .description = "second" },
    };
    for ([_][]const u8{ "abc\n", "abc\ndef\n" }) |draft| {
        var prompt = question_prompt.QuestionPrompt{};
        defer prompt.deinit(alloc);
        const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
        try prompt.syncFrom(alloc, &entries);
        prompt.moveChoice(-1);
        _ = try prompt.insertFreeformSlice(alloc, draft, 256);

        // At the end of the trailing newline: one cursor on the empty row.
        const at_end = try composeQuestionPanelText(alloc, prompt.projection().?, 80, unbounded_rows);
        defer alloc.free(at_end);
        try std.testing.expectEqual(@as(usize, 1), try countRenderedPanelReverseCursors(alloc, at_end, 80));

        // Moving Up onto the line before the trailing newline must leave one cursor.
        const entry = &prompt.entries.items[0];
        const moved = question_freeform_layout.moveCursor(
            entry.freeform_buffer.items,
            entry.freeform_cursor,
            question_freeform_layout.contentWidth(entry.choice_index, 80),
            .up,
            null,
        );
        try std.testing.expect(moved.moved);
        prompt.applyFreeformCursorMove(moved.cursor, moved.preferred_column);

        const after_up = try composeQuestionPanelText(alloc, prompt.projection().?, 80, unbounded_rows);
        defer alloc.free(after_up);
        errdefer std.debug.print("draft {f} after up:\n{s}\n", .{ std.zig.fmtString(draft), after_up });
        try std.testing.expectEqual(@as(usize, 1), try countRenderedPanelReverseCursors(alloc, after_up, 80));

        // Moving Left onto the newline itself must also leave one cursor.
        prompt.freeformCursorEnd();
        prompt.freeformCursorLeft();
        const after_left = try composeQuestionPanelText(alloc, prompt.projection().?, 80, unbounded_rows);
        defer alloc.free(after_left);
        errdefer std.debug.print("draft {f} after left:\n{s}\n", .{ std.zig.fmtString(draft), after_left });
        try std.testing.expectEqual(@as(usize, 1), try countRenderedPanelReverseCursors(alloc, after_left, 80));
    }
}

test "freeform answer shows one cursor at every offset, wrap boundary, and narrow width" {
    const alloc = std.testing.allocator;
    const options = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = "first" },
        .{ .label = "Beta", .description = "second" },
    };
    const drafts = [_][]const u8{
        "",
        "a",
        "abc\n",
        "abc\ndef\n",
        "\n",
        "\n\n",
        "abcd\n",
        "abcd\nef",
        "界",
        "a界\n",
        "aaaa\u{0301}",
        "ab\u{85}\n",
    };
    const widths = [_]u16{ 8, 9, 11, 24, 80 };
    const heights = [_]u16{ 5, 6, unbounded_rows };

    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(alloc);
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
    try prompt.syncFrom(alloc, &entries);

    // Non-freeform choice renders no reverse cursor.
    const choice_text = try composeQuestionPanelText(alloc, prompt.projection().?, 80, unbounded_rows);
    defer alloc.free(choice_text);
    try std.testing.expectEqual(@as(usize, 0), try countRenderedPanelReverseCursors(alloc, choice_text, 80));

    prompt.moveChoice(-1);
    for (drafts) |draft| {
        prompt.entries.items[0].freeform_buffer.clearRetainingCapacity();
        prompt.applyFreeformCursorMove(0, 0);
        if (draft.len > 0) {
            _ = try prompt.insertFreeformSlice(alloc, draft, 256);
        }
        var cursor: usize = 0;
        while (cursor <= draft.len) : (cursor += 1) {
            if (cursor < draft.len and (draft[cursor] & 0b1100_0000) == 0b1000_0000) continue;
            prompt.applyFreeformCursorMove(cursor, 0);
            for (widths) |cols| {
                for (heights) |max_rows| {
                    const text = try composeQuestionPanelText(alloc, prompt.projection().?, cols, max_rows);
                    defer alloc.free(text);
                    errdefer std.debug.print(
                        "draft={f} cursor={d} cols={d} max_rows={d}:\n{s}\n",
                        .{ std.zig.fmtString(draft), cursor, cols, max_rows, text },
                    );
                    try std.testing.expectEqual(@as(usize, 1), try countRenderedPanelReverseCursors(alloc, text, cols));
                    if (max_rows == unbounded_rows) {
                        var line_start: usize = 0;
                        while (line_start < text.len) {
                            const line = nextPanelLine(text, &line_start);
                            // A single oversized wide char at 1-column content width
                            // can still overflow when the cursor is elsewhere; every
                            // row that holds the cursor fits within cols.
                            if (std.mem.find(u8, line, reverse_style) != null) {
                                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
                            }
                        }
                        try expectQuestionPanelRowsMatch(&prompt, cols);
                    }
                }
            }
        }
    }
}
