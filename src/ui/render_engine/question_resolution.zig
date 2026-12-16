//! The block an answered question batch leaves in the transcript: each
//! question under its batch ordinal, with the muted answer hanging beneath.
//! The transcript keeps the answers and lays the block out at the width of
//! every paint, so it wraps like the text around it after a resize.

const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");
const ui_render = @import("../render.zig");
const markdown_document = @import("markdown_document.zig");
const transcript_blocks = @import("transcript_blocks.zig");
const build_checkpoint = @import("build_checkpoint.zig");
const unicode_classes = @import("../../core/shared/unicode_classes.zig");

const Allocator = std.mem.Allocator;

/// Copies `answers` and every string in them, terminal-safe as streamed text
/// is (R4.6): the block draws them, and a saved result that a resume decodes
/// can hold any byte. The caller owns the result and frees it with
/// `freeAnswers`.
pub fn dupeAnswers(alloc: Allocator, answers: []const types.QuestionAnswer) ![]types.QuestionAnswer {
    const owned = try alloc.alloc(types.QuestionAnswer, answers.len);
    var copied: usize = 0;
    errdefer {
        for (owned[0..copied]) |answer| {
            alloc.free(answer.question);
            alloc.free(answer.answer);
        }
        alloc.free(owned);
    }
    for (answers, owned) |answer, *slot| {
        const question = try text_utils.dupeTerminalSafeText(alloc, answer.question);
        errdefer alloc.free(question);
        slot.* = .{ .question = question, .answer = try text_utils.dupeTerminalSafeText(alloc, answer.answer) };
        copied += 1;
    }
    return owned;
}

pub fn freeAnswers(alloc: Allocator, answers: []const types.QuestionAnswer) void {
    for (answers) |answer| {
        alloc.free(answer.question);
        alloc.free(answer.answer);
    }
    alloc.free(answers);
}

pub fn answersRetainedBytes(answers: []const types.QuestionAnswer) usize {
    var total: usize = 0;
    for (answers) |answer| total += answer.question.len + answer.answer.len;
    return total;
}

/// Styles for Markdown shown outside the assistant's text, in the active theme.
pub fn markdownStyles() transcript_blocks.Styles {
    return .{
        .reset_style = ui_render.reset_style,
        .dim_style = ui_render.dim_style,
        .code_highlight_theme = if (ui_render.is_light) .light else .dark,
    };
}

/// Declared, not inferred: the transcript renderer calls `compose`, and the
/// Markdown renderer it calls renders transcript entries in turn.
pub const ComposeError = error{ OutOfMemory, WriteFailed };

/// The rows of `answers` at `cols`. The answer pairs are borrowed. The caller
/// owns the result.
pub fn compose(
    alloc: Allocator,
    answers: []const types.QuestionAnswer,
    cols: u16,
) ComposeError![]u8 {
    return composeInterruptible(alloc, answers, cols, null) catch |err| switch (err) {
        // With no checkpoint it polls for no input.
        error.InputPending => unreachable,
        else => |other| other,
    };
}

/// `compose` that counts its work for `checkpoint`: each answer pair, the
/// rows it draws, and the bytes its pass for the characters no row holds
/// reads, so a pending key stops many answers or one long one in Ctrl+O
/// (R2.1, FXC-4617).
pub fn composeInterruptible(
    alloc: Allocator,
    answers: []const types.QuestionAnswer,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) (ComposeError || error{InputPending})![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    for (answers, 0..) |answer, index| {
        try build_checkpoint.tick(checkpoint);
        try writeQuestionAnswer(alloc, &out.writer, answer.question, answer.answer, index + 1, cols, checkpoint);
    }

    // At one column the ordinal leaves no room, so each row goes out wider
    // than the terminal for its wrap to break.
    if (try transcript_blocks.markUnfitCharactersInterruptible(alloc, out.written(), cols, checkpoint)) |marked| return marked;
    return out.toOwnedSlice();
}

fn writeQuestionAnswer(
    alloc: Allocator,
    writer: *std.Io.Writer,
    question: []const u8,
    answer: []const u8,
    number: usize,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    // The question is numbered by its position in the batch; the muted
    // answer hangs beneath, aligned under the question text. Pure
    // typography, so the block never reads as a tool group.
    var prefix_buf: [16]u8 = undefined;
    const question_prefix = std.mem.print(&prefix_buf, "  {d}) ", .{number}) catch "  ";
    var indent_buf: [16]u8 = undefined;
    const indent = blk: {
        const width = @min(display_width.visibleWidth(question_prefix), indent_buf.len);
        @memset(indent_buf[0..width], ' ');
        break :blk indent_buf[0..width];
    };
    if (!try writeMarkdownQuestion(alloc, writer, question_prefix, indent, question, cols, checkpoint)) {
        try writeField(writer, question_prefix, indent, question, cols, null, checkpoint);
    }
    try writeField(writer, indent, indent, answer, cols, ui_render.statusline_style, checkpoint);
}

/// Writes the question as Markdown, as the prompt showed it, with its rows
/// hanging under the first text column. Returns false, with nothing written,
/// when the Markdown draws nothing or the terminal is too narrow for it.
fn writeMarkdownQuestion(
    alloc: Allocator,
    writer: *std.Io.Writer,
    first_prefix: []const u8,
    indent: []const u8,
    question: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !bool {
    // Rendered rows start after the transcript's gutter, which the ordinal
    // prefix takes the place of.
    const gutter: usize = 2;
    if (indent.len < gutter or cols < indent.len + 4) return false;
    const render_cols: u16 = @intCast(cols - (indent.len - gutter));
    if (markdown_document.gutterWidth(render_cols) != gutter) return false;

    const rendered = markdown_document.renderRowsInterruptible(alloc, question, render_cols, markdownStyles(), checkpoint) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.InputPending) return error.InputPending;
        // The question still shows, as plain text, as it does when the
        // terminal is too narrow for its Markdown.
        debug_trace.logf("question", "answered question markdown failed err={s}; drawn as plain text", .{@errorName(err)});
        return false;
    };
    defer alloc.free(rendered);
    if (rendered.len == 0) return false;

    var rows = std.mem.splitScalar(u8, rendered, '\n');
    var first = true;
    while (rows.next()) |row| {
        try build_checkpoint.consume(checkpoint, row.len + 1);
        if (!markdown_document.isBlankRow(row)) {
            try writer.writeAll(if (first) first_prefix else indent);
            try writeWithoutLeadingMarks(writer, if (std.mem.startsWith(u8, row, "  ")) row[gutter..] else row);
        }
        try writer.writeByte('\n');
        first = false;
    }
    return true;
}

// Wraps like the main transcript: soft wrap at word boundaries inside each
// hard line, with continuation rows hanging under the field's first text
// column. Long fields never trail off with an ellipsis.
fn writeField(
    writer: *std.Io.Writer,
    first_prefix: []const u8,
    continuation_prefix: []const u8,
    text: []const u8,
    cols: u16,
    style: ?[]const u8,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    var start: usize = 0;
    var first = true;
    while (first or start < text.len) {
        const prefix = if (first) first_prefix else continuation_prefix;
        const budget = @as(usize, cols) -| display_width.visibleWidth(prefix);
        const line = nextWrappedTextLine(text, start, budget);
        // Each row measures and writes its prefix, then its text.
        try build_checkpoint.consume(checkpoint, prefix.len + (line.next_start -| start) + 1);

        if (style) |row_style| try writer.writeAll(row_style);
        try writer.writeAll(prefix);
        try writeWithoutLeadingMarks(writer, text[line.content_start..line.content_end]);
        if (style != null) try writer.writeAll(ui_render.reset_style);
        try writer.writeByte('\n');

        if (text.len == 0) break;
        first = false;
        start = line.next_start;
    }
}

/// Writes `text`, a row's text after its prefix or indent, without the
/// zero-width marks before its first character, on the blanks before it too
/// (`blankLength`): they have no character of the row's own to mark, so they
/// would join the blank or the ordinal before it (FXC-3447). The blanks and
/// the escape sequences among them stay.
pub fn writeWithoutLeadingMarks(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    // The bytes from `kept` on are still to write.
    var kept: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, index);
            if (end <= index) break;
            index = end;
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        if (unit.byte_len == 0) break;
        const blank = blankLength(text[index..]);
        if (unit.cell_width > 0 and blank == 0) break;
        // A blank keeps its own bytes, and a mark alone keeps none.
        if (unit.byte_len > blank) {
            try writer.writeAll(text[kept .. index + blank]);
            kept = index + unit.byte_len;
        }
        index += unit.byte_len;
    }
    try writer.writeAll(text[kept..]);
}

/// The bytes of the blank that `text` starts with: a space separator
/// (Unicode Zs), such as a space, a no-break space, an em space, or an
/// ideographic space; 0 when it starts with anything else, a tab too.
pub fn blankLength(text: []const u8) usize {
    if (text.len == 0) return 0;
    if (text[0] == ' ') return 1;
    if (text[0] < 0x80) return 0;
    const rune = display_width.decodeNextRune(text, 0);
    return if (unicode_classes.isWhitespace(rune.codepoint)) rune.len else 0;
}

pub const WrappedTextLine = struct {
    /// Where the row's text starts: at `start`, or past zero-width
    /// characters that a break left alone, which make no row.
    content_start: usize,
    content_end: usize,
    next_start: usize,
};

/// The next row of `text` from `start` that fits `content_width` columns:
/// it breaks at a space when one fits, at a hard line break, or inside a word
/// only when the word alone is wider than the row.
///
/// A break can leave zero-width characters alone, such as a zero-width space
/// or a combining mark between two spaces. tmux 3.6 draws such a character on
/// the space before it, which the wrap drops at the break, so the characters
/// go with that break too: they make no row of their own, at a row's start or
/// after its last break (FXC-3803). A line of only such characters keeps its
/// row, as an empty line does.
pub fn nextWrappedTextLine(text: []const u8, start: usize, content_width: usize) WrappedTextLine {
    var content_start = start;
    var row = cutTextRow(text, content_start, content_width);
    while (row.next_start < row.line_end and display_width.onlyZeroWidthCharacters(text[content_start..row.content_end])) {
        content_start = row.next_start;
        row = cutTextRow(text, content_start, content_width);
    }
    var next_start = row.next_start;
    if (next_start < row.line_end and display_width.onlyZeroWidthCharacters(text[next_start..row.line_end])) {
        next_start = if (row.line_end < text.len) row.line_end + 1 else row.line_end;
    }
    return .{ .content_start = content_start, .content_end = row.content_end, .next_start = next_start };
}

const TextRow = struct {
    content_end: usize,
    next_start: usize,
    /// Where the row's line ends: at its line break, or at the text's end.
    line_end: usize,
};

/// The row of `text` from `start`, with the break spaces after it skipped.
fn cutTextRow(text: []const u8, start: usize, content_width: usize) TextRow {
    if (start >= text.len) return .{ .content_end = text.len, .next_start = text.len, .line_end = text.len };

    const newline = std.mem.findScalar(u8, text[start..], '\n');
    const segment_end = if (newline) |relative| start + relative else text.len;
    const segment = text[start..segment_end];
    const prefix = display_width.wrapCutIgnoringAnsi(segment, content_width);
    if (prefix.len < segment.len) {
        // A word wider than the row breaks after its first character.
        const content_end = if (prefix.len > 0)
            start + prefix.len
        else
            @min(start + display_width.displayUnitAt(text, start).byte_len, segment_end);
        var next_start = content_end;
        while (next_start < segment_end and
            (text[next_start] == ' ' or text[next_start] == '\t'))
        {
            next_start += 1;
        }
        // Only break spaces were left before the line break, so it ends
        // this row too, and no blank row follows.
        if (next_start == segment_end and segment_end < text.len) next_start += 1;
        return .{ .content_end = content_end, .next_start = next_start, .line_end = segment_end };
    }

    return .{
        .content_end = segment_end,
        .next_start = if (segment_end < text.len) segment_end + 1 else segment_end,
        .line_end = segment_end,
    };
}

test "an answered question draws no mark on the blank before its question or its answer" {
    // From #4788's review: the answered rows wrote the text straight after
    // the ordinal's space or the indent, so a mark at its start joined that
    // blank.
    const alloc = std.testing.allocator;
    const vt_emulator = @import("../../core/terminal/engine.zig");
    // From #4844's ship gate: an answer that starts with a space, a no-break
    // space, or an ideographic space and then a mark kept the mark on it.
    const answers = [_]types.QuestionAnswer{
        .{ .question = "\u{0301}Which one?", .answer = "\u{0301}this one" },
        .{ .question = "**\u{0301}Bold** question", .answer = "an answer that wraps\n\u{0301}on its own line" },
        .{ .question = " \u{0301}Spaced?", .answer = " \u{0301}a spaced answer" },
        .{ .question = "\u{00A0}\u{0301}No-break?", .answer = "\u{3000}\u{0301}an ideographic one" },
        // From #4844's deep review: the other Unicode spaces kept the mark.
        .{ .question = "\u{202F}\u{0301}Narrow?", .answer = "\u{2003}\u{0301}an em one" },
        .{ .question = "\u{2000}\u{0301}En quad?", .answer = "\u{205F}\u{0301}a math one" },
        .{ .question = "\u{1680}\u{0301}Ogham?", .answer = "\u{200A}\u{0301}a hair one" },
    };
    var cols: u16 = 10;
    while (cols <= 60) : (cols += 1) {
        const text = try compose(alloc, &answers, cols);
        defer alloc.free(text);
        var rows = std.mem.splitScalar(u8, text, '\n');
        while (rows.next()) |row| {
            errdefer std.debug.print("cols {d}: {s}\n", .{ cols, row });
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
}

test "nextWrappedTextLine leaves no blank row when only spaces come between the cut and a line break" {
    const text = "aaaa bbbb \ncccc";
    const first = nextWrappedTextLine(text, 0, 9);
    try std.testing.expectEqualStrings("aaaa bbbb", text[0..first.content_end]);
    const second = nextWrappedTextLine(text, first.next_start, 9);
    try std.testing.expectEqualStrings("cccc", text[first.next_start..second.content_end]);
    try std.testing.expectEqual(text.len, second.next_start);
}

/// The rows `nextWrappedTextLine` makes of `text` at `width`, as its callers
/// loop over them: one row at least, then one for each start before the end.
/// The rows borrow `text`; the caller frees the list.
fn wrappedRowsForTest(alloc: Allocator, text: []const u8, width: usize) !std.ArrayList([]const u8) {
    var rows: std.ArrayList([]const u8) = .empty;
    errdefer rows.deinit(alloc);
    var start: usize = 0;
    var first = true;
    while (first or start < text.len) {
        const line = nextWrappedTextLine(text, start, width);
        try rows.append(alloc, text[line.content_start..line.content_end]);
        if (text.len == 0) break;
        first = false;
        start = line.next_start;
    }
    return rows;
}

/// Whether `row` draws a cell other than a blank. It skips escape sequences.
fn drawsACellForTest(row: []const u8) bool {
    var index: usize = 0;
    while (index < row.len) {
        if (row[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(row, index);
            continue;
        }
        const unit = display_width.displayUnitAt(row, index);
        if (unit.byte_len == 0) break;
        if (unit.cell_width > 0 and blankLength(row[index..]) == 0) return true;
        index += unit.byte_len;
    }
    return false;
}

// FXC-3803: a break left a zero-width character alone, such as a zero-width
// space between two spaces, and it was a row of its own that drew only its
// indent. tmux 3.6 draws such a character on the space before it, which the
// wrap drops at a break, so the character goes with that break too.
test "a question row never holds only the zero-width characters that a break left alone" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, width: usize, rows: []const []const u8 };
    const cases = [_]Case{
        .{ .text = "abc \u{200b} def", .width = 3, .rows = &.{ "abc", "def" } },
        .{ .text = "abc \u{200b} def", .width = 1, .rows = &.{ "a", "b", "c", "d", "e", "f" } },
        .{ .text = "\u{200b}\tabc", .width = 2, .rows = &.{ "ab", "c" } },
        .{ .text = "\u{200b}\tabc", .width = 1, .rows = &.{ "a", "b", "c" } },
        .{ .text = "abc \u{0301} def", .width = 3, .rows = &.{ "abc", "def" } },
        .{ .text = "abc \u{200c}", .width = 3, .rows = &.{"abc"} },
        .{ .text = "abc \u{200c}", .width = 1, .rows = &.{ "a", "b", "c" } },
        .{ .text = "abc \u{200c}\ndef", .width = 3, .rows = &.{ "abc", "def" } },
        // The same at a wider row, before a word too long for the rest of it.
        .{ .text = "abcde \u{200b} fghijklmn", .width = 5, .rows = &.{ "abcde", "fghij", "klmn" } },
        // A mark that a character carries stays with it.
        .{ .text = "abc\u{0301} def\u{200d}", .width = 3, .rows = &.{ "abc\u{0301}", "def\u{200d}" } },
        // A line of only zero-width characters keeps its row, as an empty
        // line does, and so does a text of them.
        .{ .text = "abc\n\u{200b}\ndef", .width = 3, .rows = &.{ "abc", "\u{200b}", "def" } },
        .{ .text = "\u{200b}", .width = 3, .rows = &.{"\u{200b}"} },
        // An escape draws no cell, but it is no zero-width character, so a
        // row with one stays, and the escape is not lost (FXC-3840).
        .{ .text = "aaaa \x1b\u{0301} bbbb", .width = 4, .rows = &.{ "aaaa", "\x1b\u{0301}", "bbbb" } },
        .{ .text = "aaaa \x1b \u{0301} bbbb", .width = 4, .rows = &.{ "aaaa", "\x1b \u{0301}", "bbbb" } },
        .{ .text = "aaaa \x1b\ncccc", .width = 4, .rows = &.{ "aaaa", "\x1b", "cccc" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.width });
        var rows = try wrappedRowsForTest(alloc, case.text, case.width);
        defer rows.deinit(alloc);
        errdefer for (rows.items) |row| std.debug.print("  row {f}\n", .{std.zig.fmtString(row)});
        try std.testing.expectEqual(case.rows.len, rows.items.len);
        for (case.rows, rows.items) |expected, row| try std.testing.expectEqualStrings(expected, row);
    }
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

// From #5544's ship gate (FXC-3840): the answered block starts each row at
// `content_start`, past the zero-width characters that a break left alone.
// Started at the row's own start, the row drew the break space after them as
// a blank before its text.
test "an answered row that a break starts past a lone mark starts under the answer's first column" {
    const alloc = std.testing.allocator;
    const cols: u16 = 15;
    // The answer hangs under "  1) ", so each row has 10 columns.
    const answers = [_]types.QuestionAnswer{.{ .question = "Which?", .answer = "aaaaaaaaaa \u{0301} bbbbbbbbbb" }};
    const text = try compose(alloc, &answers, cols);
    defer alloc.free(text);
    errdefer std.debug.print("{f}\n", .{std.zig.fmtString(text)});
    var rows = std.mem.splitScalar(u8, text, '\n');
    var a_column: ?u16 = null;
    var b_column: ?u16 = null;
    while (rows.next()) |row| {
        if (try columnOfForTest(alloc, row, cols, 'a')) |col| a_column = col;
        if (try columnOfForTest(alloc, row, cols, 'b')) |col| b_column = col;
    }
    try std.testing.expectEqual(@as(?u16, 6), a_column);
    try std.testing.expectEqual(a_column, b_column);
}

// FXC-3803: tmux 3.6 draws a mark right after a line break, at column 0,
// nowhere, and a mark after an indent on the indent's blank, which FXC-3447
// keeps it off. A mark alone between two breaks sits on the break space
// there, which the wrap drops.
test "an answered row draws a mark after a line break, an indent, or a break on no blank and in no row of its own" {
    const alloc = std.testing.allocator;
    const vt_emulator = @import("../../core/terminal/engine.zig");
    const answers = [_]types.QuestionAnswer{.{ .question = "Q?", .answer = "abc\n\u{0301}def\n\u{0301}\nghi \u{0301} jkl" }};
    // Eight columns leave three for the answer after its indent.
    const cols: u16 = 8;
    const block = try compose(alloc, &answers, cols);
    defer alloc.free(block);
    errdefer std.debug.print("block {f}\n", .{std.zig.fmtString(block)});
    const fed = try std.mem.replaceOwned(u8, alloc, block, "\n", "\r\n");
    defer alloc.free(fed);
    var grid = try vt_emulator.Grid.init(alloc, cols, 8);
    defer grid.deinit();
    try grid.feed(fed);
    // A line of only a mark keeps its row, as an empty line does.
    const expected = [_][]const u8{ "  1) Q? ", "     abc", "     def", "        ", "     ghi", "     jkl", "        " };
    for (expected, 1..) |row_text, row| {
        var drawn: [8]u8 = undefined;
        for (&drawn, 1..) |*byte, col| {
            const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
            try std.testing.expectEqual(@as(u32, 0), cell.combining_suffix_id);
            byte.* = if (cell.codepoint == 0) ' ' else @intCast(cell.codepoint);
        }
        errdefer std.debug.print("row {d}: {s}\n", .{ row, &drawn });
        try std.testing.expectEqualStrings(row_text, &drawn);
    }
}

test "no question row draws nothing for zero-width characters at word edges, at 0 to 40 columns" {
    const alloc = std.testing.allocator;
    const zero_width = [_][]const u8{ "\u{200b}", "\u{200c}", "\u{200d}", "\u{200f}", "\u{fe0f}", "\u{0301}" };
    const shapes = [_][]const u8{
        "ab {z} cd ef", "{z} ab",          "ab {z}",                  "ab{z} cd",       "ab {z}cd",
        "{z}\tab cd",   "ab\t{z}\tcd {z}", "ab {z}{z} {z} cdefghijk", "ab {z}\ncd {z}", "{z} {z} abcdef {z}",
    };
    for (zero_width) |z| for (shapes) |shape| {
        const text = try std.mem.replaceOwned(u8, alloc, shape, "{z}", z);
        defer alloc.free(text);
        for (0..41) |width| {
            errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(text), width });
            var rows = try wrappedRowsForTest(alloc, text, width);
            defer rows.deinit(alloc);
            for (rows.items) |row| {
                errdefer std.debug.print("  row {f}\n", .{std.zig.fmtString(row)});
                try std.testing.expect(drawsACellForTest(row));
            }
        }
        // The answered block draws each row of an answer past its indent.
        // A question that fits its Markdown wraps as the reply's prose does.
        const answers = [_]types.QuestionAnswer{.{ .question = "Pick one?", .answer = text }};
        var cols: u16 = 1;
        while (cols <= 40) : (cols += 1) {
            const block = try compose(alloc, &answers, cols);
            defer alloc.free(block);
            errdefer std.debug.print("text {f} at {d} columns: {f}\n", .{ std.zig.fmtString(text), cols, std.zig.fmtString(block) });
            var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, block, "\n"), '\n');
            while (rows.next()) |row| try std.testing.expect(drawsACellForTest(row));
        }
    };
}

test "dupeAnswers frees what it copied when an allocation fails" {
    const Check = struct {
        fn run(alloc: Allocator) !void {
            const answers = [_]types.QuestionAnswer{
                .{ .question = "Ship it?", .answer = "Yes" },
                .{ .question = "Which branch?", .answer = "main" },
                .{ .question = "Notify the team?", .answer = "" },
            };
            const owned = try dupeAnswers(alloc, &answers);
            defer freeAnswers(alloc, owned);
            try std.testing.expectEqualStrings("Which branch?", owned[1].question);
            try std.testing.expectEqualStrings("main", owned[1].answer);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Check.run, .{});
}

test "an answered question draws the control bytes of its question and answer as text" {
    // From FXC-3645 (R4.6): a resume decodes the saved result, whose JSON can
    // hold any control byte, and the block drew the question and the answer
    // as they came.
    const alloc = std.testing.allocator;
    const raw = "a \x1b[2J b \x1b[31mred c \x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\ d \xc2\x9b31m e";
    const answers = [_]types.QuestionAnswer{.{ .question = "Pick " ++ raw, .answer = "ans " ++ raw }};
    const owned = try dupeAnswers(alloc, &answers);
    defer freeAnswers(alloc, owned);
    for ([_]u16{ 8, 12, 40, 120 }) |cols| {
        const text = try compose(alloc, owned, cols);
        defer alloc.free(text);
        for ([_][]const u8{ "\x1b[2J", "\x1b[31m", "\x1b]8;;https://example.com", "\xc2\x9b" }) |control| {
            errdefer std.debug.print("cols {d}: raw {f} in {f}\n", .{ cols, std.zig.fmtString(control), std.zig.fmtString(text) });
            try std.testing.expect(std.mem.find(u8, text, control) == null);
        }
        if (cols < 40) continue;
        for ([_][]const u8{ "\\x1b[2J", "\\u{009b}31m" }) |shown| {
            errdefer std.debug.print("cols {d}: no {s} in {f}\n", .{ cols, shown, std.zig.fmtString(text) });
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, shown));
        }
    }
}
