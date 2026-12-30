const std = @import("std");
const builtin = @import("builtin");
const build_checkpoint = @import("build_checkpoint.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const ansi = @import("../../core/agent/presentation/ansi.zig");
const assistant_pacer = @import("../assistant/pacer.zig");
const link_rows = @import("../../core/shared/link_rows.zig");
const theme_retint = @import("../../core/shared/theme_retint.zig");

const Allocator = std.mem.Allocator;

/// A pathological combining-mark run gets a physical row boundary at this
/// byte count. The source bytes remain exact while every retained row stays
/// bounded for compact and full-view projection.
pub const literal_command_zero_width_row_byte_limit: usize = 256;

const WordBreak = struct {
    start: usize,
    end: usize,
    source_end: usize,
    /// The styles at the run's start, which the row closes with.
    sgr: assistant_pacer.SgrState,
    hyperlink: ?[]const u8,
    /// The styles at the run's end, which the next row opens with. They
    /// differ from the start's only when escapes sit among its spaces.
    next_sgr: assistant_pacer.SgrState,
    next_hyperlink: ?[]const u8,
    has_preceding_word: bool,
    /// The run holds zero-width characters, which tmux joins to its spaces.
    has_marks: bool = false,
};

/// The last two space runs on the current row, kept as reflow points for
/// overflow wrapping and orphan avoidance.
const WordBreaks = struct {
    last: ?WordBreak = null,
    previous: ?WordBreak = null,
    /// A byte that draws came after `last`, so nothing after it joins
    /// `last`. A check that passes moves `last.end` past what it read, and
    /// one that fails sets this, so `out` is read once after `last`, not
    /// again for each mark.
    drawn_after_last: bool = false,

    /// Extends `last` when only escapes in `out` lie between it and
    /// `word_break`, so they are one run; otherwise demotes it to `previous`.
    fn record(self: *WordBreaks, out: []const u8, word_break: WordBreak) void {
        defer self.drawn_after_last = false;
        if (self.last) |*last| {
            if (!self.drawn_after_last and onlyEscapes(out[last.end..word_break.start])) {
                last.end = word_break.end;
                last.source_end = word_break.source_end;
                last.next_sgr = word_break.next_sgr;
                last.next_hyperlink = word_break.next_hyperlink;
                return;
            }
            self.previous = last.*;
        }
        self.last = word_break;
    }

    /// Extends `last` over the zero-width characters that `out` holds from
    /// `marks_start` on, when only escapes lie between: tmux joins them to
    /// its last space, so a wrap there drops them with it.
    fn takeMarks(
        self: *WordBreaks,
        out: []const u8,
        marks_start: usize,
        source_end: usize,
        sgr: assistant_pacer.SgrState,
        hyperlink: ?[]const u8,
    ) void {
        if (self.take(out, marks_start, source_end, sgr, hyperlink)) self.last.?.has_marks = true;
    }

    /// Extends `last` over the spaces that a tab drew in `out` from
    /// `tab_start` on, when only escapes lie between: a tab draws no cell of
    /// the line's own, so a wrap there drops it with the run's spaces, and
    /// the marks after it too.
    fn takeTab(
        self: *WordBreaks,
        out: []const u8,
        tab_start: usize,
        source_end: usize,
        sgr: assistant_pacer.SgrState,
        hyperlink: ?[]const u8,
    ) void {
        _ = self.take(out, tab_start, source_end, sgr, hyperlink);
    }

    /// Extends `last` to the end of `out`, over what `out` holds from
    /// `start` on, when only escapes lie between. Returns whether it did.
    fn take(
        self: *WordBreaks,
        out: []const u8,
        start: usize,
        source_end: usize,
        sgr: assistant_pacer.SgrState,
        hyperlink: ?[]const u8,
    ) bool {
        const last = if (self.last) |*last| last else return false;
        if (self.drawn_after_last) return false;
        if (!onlyEscapes(out[last.end..start])) {
            self.drawn_after_last = true;
            return false;
        }
        last.end = out.len;
        last.source_end = source_end;
        last.next_sgr = sgr;
        last.next_hyperlink = hyperlink;
        return true;
    }
};

/// How many bytes `onlyEscapes` has looked at in tests, at the start of each
/// escape and at the byte that ends its check, so a test can pin how much
/// work a wrap does without reading a clock (`RULES.md` V6).
threadlocal var test_escape_checks: usize = 0;

/// Whether `bytes` holds only whole escapes, which draw nothing.
fn onlyEscapes(bytes: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len) {
        if (builtin.is_test) test_escape_checks += 1;
        if (bytes[i] != 0x1b) return false;
        const end = display_width.ansiSequenceEnd(bytes, i);
        if (end <= i) return false;
        i = end;
    }
    return true;
}

/// Whether text can still come on the last line. While a reply streams, the
/// end of the bytes is not the end of the line.
pub const LastLine = enum {
    /// Finished paragraph: applies orphan avoidance across the entire text.
    closed,
    /// Append-only open last line (`fx ask`): disables orphan avoidance on the
    /// unfinished last line and holds back the last two words whose row
    /// position could still change when the line closes.
    open,
    /// Interactive streaming tail (`fx` TUI): draws every arrived word
    /// immediately without hold-back while disabling orphan avoidance on the
    /// unfinished last line so an already-placed word never bounces down to
    /// the next row and back up as tiny chunks stream.
    live,
};

/// A word on an open last line. `break_before` is the latest space run before
/// it on its row: only a word with another word before it on its row can move
/// down, to join the word after it.
const OpenWord = struct { break_before: ?WordBreak };

/// The last two words of an open last line. The orphan rule moves only the
/// second to last word of a finished line, and only when the last word starts
/// a row. On an open line either of these two words can still become that
/// word: a later word that starts a row moves `last`, and when the line ends
/// after `last`, a row start before it moves `previous`. `last` can also start
/// a row itself, since it can still grow, as a run with no spaces does. So the
/// wrap holds back each of the two that a word comes before on its row.
const OpenLineWords = struct {
    previous: ?OpenWord = null,
    last: ?OpenWord = null,

    fn start(self: *OpenLineWords, break_before: ?WordBreak) void {
        self.previous = self.last;
        self.last = .{ .break_before = break_before };
    }

    /// The space run where the held words start, or null when every word stays.
    fn heldFrom(self: OpenLineWords) ?WordBreak {
        if (self.previous) |previous| if (previous.break_before) |word_break| return word_break;
        if (self.last) |last| if (last.break_before) |word_break| return word_break;
        return null;
    }
};

fn lastLineStart(text: []const u8) usize {
    var i = text.len;
    while (i > 0) : (i -= 1) {
        if (text[i - 1] == '\n' or text[i - 1] == '\r') return i;
    }
    return 0;
}

const AssistantContinuation = union(enum) {
    /// The columns of the marker that starts the line: a list marker, a
    /// definition's indent, or a footnote's label or indent.
    list_indent: usize,
    /// The spaces that start a line of prose, which are its own text.
    prose_indent: usize,
    blockquote: struct {
        indent: usize,
        depth: usize,
        /// The columns of a list marker after the rails, for a list item in
        /// a quote: its rows after the first draw the rails and then this
        /// many spaces, so its text lines up under the item's.
        list: usize = 0,
    },
};

/// How rows are laid out. Prose reflows at word breaks under its markers.
/// Literal text keeps every byte where it is and breaks only at the row's
/// width: `railed` draws the main screen's command rail in the gutter,
/// `plain` leaves the gutter blank, as Ctrl+O does.
const Literal = enum { prose, railed, plain };

/// The rows a wrap has started. Each start writes a line break.
const RowStarts = struct {
    count: usize = 1,
    source_map: if (builtin.is_test) ?*RetentionSourceMap else void = if (builtin.is_test) null else {},

    fn add(self: *RowStarts, alloc: Allocator, source_index: usize) !void {
        self.count += 1;
        if (comptime builtin.is_test) {
            if (self.source_map) |map| try map.rows.append(alloc, source_index);
        } else {
            _ = .{ alloc, source_index };
        }
    }
};

/// Tests turn this off to verify that the bulk printable-ASCII prose wrap fast
/// path produces byte-for-byte identical output to the per-unit path.
threadlocal var test_ascii_bulk_wrap: bool = true;

/// How many steps the wrap's loop has taken in tests, so a test can pin how
/// much work a wrap does without reading a clock (`RULES.md` V6).
pub threadlocal var test_wrap_steps: usize = 0;
/// How many output bytes the clean-checkpoint non-newline check has scanned in
/// tests, so a test can verify each emitted byte is examined at most once.
pub threadlocal var test_checkpoint_scan_bytes: usize = 0;
/// How many steps `zeroWidthLineStartEnd`'s loop has taken in tests.
threadlocal var test_line_start_steps: usize = 0;
/// How many tab spans `RowTabs.add` has started in tests.
threadlocal var test_tab_spans: usize = 0;
/// How many digits `footnotePrefix` has read in tests.
threadlocal var test_footnote_digit_steps: usize = 0;

/// Tests turn this off to wrap a run of tabs past a row's end one tab at a
/// time, as the wrap and the scan of a line's leading blanks did before they
/// stepped over the run, and to step over a dropped run
/// of blanks and a rest of a line's blanks one at a time, so a
/// test can compare the two.
threadlocal var test_skip_tab_runs: bool = true;

/// The widest row the wrap draws. The wrap keeps the column after a row's
/// last cell in a u16, so a row of 65535 columns would put it past u16, as
/// fx's grids also allow for (`src/core/terminal/contracts.zig`
/// `max_grid_side`); a wider request draws rows 65534 wide.
const max_wrap_cols: u16 = std.math.maxInt(u16) - 1;

/// With a `row_limit`, the wrap stops once it has started the row after the
/// limit, so the output holds at least `row_limit` line breaks and its first
/// `row_limit` rows are those of the whole wrap: a wrap changes only the row
/// it is on. Null wraps all of `text`.
pub fn wrapAssistantTextWithBaseGutter(
    alloc: Allocator,
    text: []const u8,
    requested_cols: u16,
    base_gutter: u16,
    too_wide: TooWide,
    literal: Literal,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    finalized_prefix_bytes: ?*usize,
    source_map: ?*RetentionSourceMap,
    last_line: LastLine,
    row_limit: ?usize,
) ![]u8 {
    return wrapAssistantTextFromRow(alloc, text, requested_cols, base_gutter, too_wide, literal, checkpoint, finalized_prefix_bytes, source_map, last_line, row_limit, false, null, false);
}

const WrapCheckpoint = struct {
    source_end: usize = 0,
    output_end: usize = 0,
};

/// `wrapAssistantTextWithBaseGutter`, where `first_row_has_word` says that
/// the first row goes on from a row of the same line with a word on it, as
/// one that the zero-width bound starts does, so a space on it is a break
/// from its start.
fn wrapAssistantTextFromRow(
    alloc: Allocator,
    text: []const u8,
    requested_cols: u16,
    base_gutter: u16,
    too_wide: TooWide,
    literal: Literal,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    finalized_prefix_bytes: ?*usize,
    source_map: ?*RetentionSourceMap,
    last_line: LastLine,
    row_limit: ?usize,
    first_row_has_word: bool,
    clean_checkpoint: ?*WrapCheckpoint,
    had_non_newline_before: bool,
) ![]u8 {
    const cols = @min(requested_cols, max_wrap_cols);
    const literal_command = literal != .prose;
    // Held words are cut from the output, which a source map does not follow.
    std.debug.assert(last_line != .open or source_map == null);
    // Held words can reach back into rows before the last, so they are not
    // final until the line ends.
    std.debug.assert(last_line != .open or row_limit == null);
    const open_line_start: ?usize = if (last_line != .closed and !literal_command) lastLineStart(text) else null;
    var open_words: OpenLineWords = .{};
    var open_after_space = true;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (finalized_prefix_bytes) |bytes| bytes.* = 0;
    var finalized_source_end: usize = 0;
    if (finalized_prefix_bytes != null) {
        if (std.mem.findScalarLast(u8, text, '\n')) |newline| {
            finalized_source_end = newline + 1;
        }
    }

    if (cols == 0) {
        return out.toOwnedSlice(alloc);
    }
    if (text.len == 0) {
        if (literal_command) {
            try appendAssistantRowStart(
                alloc,
                &out,
                base_gutter,
                .{},
                null,
                literal,
            );
        }
        return out.toOwnedSlice(alloc);
    }

    if (comptime builtin.is_test) {
        if (source_map) |map| try map.rows.append(alloc, 0);
    }
    if (row_limit == null and text.len >= 256) {
        try out.ensureTotalCapacity(alloc, text.len + text.len / 16 + 64);
    }
    var row_starts: RowStarts = if (builtin.is_test) .{ .source_map = source_map } else .{};
    var sgr: assistant_pacer.SgrState = .{};
    var hyperlink: ?[]const u8 = null;
    // Whether the row carries `hyperlink` but has not opened it yet: a row
    // opens it only before the first cell it draws, so a blank row, or one
    // of only zero-width characters, holds no link with no cell in it.
    var link_due = false;
    const content_cols = cols -| base_gutter;
    var col: u16 = base_gutter + 1;
    var continuation: ?AssistantContinuation = null;
    var word_breaks: WordBreaks = .{};
    var row_tabs: RowTabs = .{};
    defer row_tabs.deinit(alloc);
    var has_word_on_row = first_row_has_word;
    var row_has_content = false;
    var has_non_newline_output = had_non_newline_before;
    var non_newline_checked: usize = 0;
    var zero_width_run_bytes: usize = 0;
    // The escapes among the dropped blanks still go out.
    var drop_blank: BlankDrop = .{};
    // Where the text of a line whose marker wraps starts, and where the
    // line's marker ends (`ProseLineStart`).
    var marker_text_start: ?usize = null;
    var line_marker_end: usize = 0;
    // Whether only escapes came before `i` on its line. MarkdownProcessor
    // writes a footnote or definition marker only at a line's start, so the
    // same bytes after a tab, a space, a mark, or a control byte of the
    // line's own are its text and draw, though the row holds no cell yet,
    // as when the line's start drops its blanks.
    var at_line_marker = true;
    var rest_scans: RestOfLineScans = .{};
    if (!literal_command) {
        const line = try proseLineStart(text, 0, col, cols, content_cols, too_wide, checkpoint);
        continuation = line.continuation;
        drop_blank = line.drop;
        marker_text_start = line.text_start;
        line_marker_end = line.marker_end;
    }
    var i: usize = 0;
    while (i < text.len) {
        if (builtin.is_test) test_wrap_steps += 1;
        if (row_limit) |limit| if (row_starts.count > limit) break;
        try build_checkpoint.tick(checkpoint);
        if (!row_has_content and !literal_command and at_line_marker) {
            if (infeasibleMarkerEnd(text, i, base_gutter, cols)) |marker_end| {
                // The marker goes in one step, so its bytes count as work,
                // past the first, which the loop's tick took (RULES H3).
                try build_checkpoint.consume(checkpoint, rest_scans.uncountedLen(i + 1, marker_end));
                i = marker_end;
                at_line_marker = false;
                // The row draws no marker, so its text starts the row, and
                // the blanks that start it make no row. When the
                // text there finds none, as for a tab that the row holds
                // before a mark, the blanks that the line's start found
                // still go, so the mark draws on no blank cell and starts
                // no row.
                if (col == base_gutter + 1) {
                    const marker_drop = lineStartBlankDrop(text, .{ .index = i, .width = 0 }, col, cols, content_cols, too_wide);
                    if (marker_drop.until > marker_drop.from) drop_blank = marker_drop;
                }
                continue;
            }
        }
        if (marker_text_start) |text_start| if (i >= text_start) {
            marker_text_start = null;
            // The marker wrapped, so its text starts here, at `col` on a
            // later row, and the blanks that start it go when the row would
            // hold only them and marks. A drop that the wrap's break set for
            // these bytes stands.
            if (!drop_blank.holds(i)) drop_blank = lineStartBlankDrop(text, .{ .index = i, .width = 0 }, col, cols, content_cols, too_wide);
        };

        if (source_map) |map| try map.record(alloc, i, out.items.len);
        const ch = text[i];
        if (ch != 0x1b) at_line_marker = false;
        const in_unclosed_line = if (open_line_start) |line_start| i >= line_start else false;
        const in_held_open_line = last_line == .open and in_unclosed_line;

        if (ch == 0x1b) {
            // The sequence goes in one step, so its bytes count as work, past
            // the first, which the loop's tick took, and past the ones that a
            // rest-of-line scan counted already (RULES H3).
            const end = display_width.ansiSequenceEnd(text, i);
            if (end <= i) {
                // Preserve an incomplete trailing escape without stalling the loop.
                try out.appendSlice(alloc, text[i..]);
                break;
            }
            try build_checkpoint.consume(checkpoint, rest_scans.uncountedLen(i + 1, end));
            try appendWrapEscape(alloc, &out, text[i..end], base_gutter == 0 or row_has_content, &sgr, &hyperlink, &link_due);
            i = end;
            continue;
        }

        if (ch == '\r' or ch == '\n') {
            // A blank row draws no cell, so it takes back no style or link,
            // which it would never end before the next row's rail.
            if (literal_command and !row_has_content) {
                try appendAssistantRowStart(alloc, &out, base_gutter, .{}, null, literal);
            }
            const held = if (link_due) null else hyperlink;
            if (base_gutter > 0) {
                if (row_has_content) try closeAssistantRowStyles(alloc, &out, sgr, held);
            } else if (held != null) {
                // With no gutter the styles go on past the break, but the
                // link closes, so that each row holds only the link it
                // draws in, and opens again before the next row's first cell.
                try out.appendSlice(alloc, "\x1b]8;;\x1b\\");
            }
            link_due = base_gutter == 0 and hyperlink != null;
            try out.append(alloc, ch);
            col = base_gutter + 1;
            i += 1;
            if (ch == '\n') {
                try row_starts.add(alloc, i);
                if (clean_checkpoint) |cp| {
                    if (!has_non_newline_output) {
                        const checked = @min(non_newline_checked, out.items.len);
                        if (out.items.len > checked) {
                            const unchecked = out.items[checked..];
                            if (builtin.is_test) test_checkpoint_scan_bytes += unchecked.len;
                            has_non_newline_output = std.mem.findNone(u8, unchecked, "\n") != null;
                            non_newline_checked = out.items.len;
                        }
                    }
                    if (!sgr.isActive() and hyperlink == null and has_non_newline_output) {
                        cp.* = .{ .source_end = i, .output_end = out.items.len };
                    }
                }
            }
            if (finalized_prefix_bytes) |bytes| {
                if (i == finalized_source_end) bytes.* = out.items.len;
            }
            word_breaks = .{};
            has_word_on_row = false;
            row_has_content = false;
            at_line_marker = true;
            zero_width_run_bytes = 0;
            if (!literal_command) {
                const line = try proseLineStart(text, i, col, cols, content_cols, too_wide, checkpoint);
                continuation = line.continuation;
                drop_blank = line.drop;
                marker_text_start = line.text_start;
                line_marker_end = line.marker_end;
            }
            continue;
        }
        if (ch == '\t') {
            if (drop_blank.holds(i)) {
                i = try droppedBlanksEnd(text, i, drop_blank, source_map == null, rest_scans, checkpoint);
                continue;
            }
            try startRowText(alloc, &out, base_gutter, sgr, literal, hyperlink, &row_has_content, &link_due);
            const tab_start = out.items.len;
            // A tab past the last column draws no cell, so it opens no link.
            const next_col = display_width.nextTabStopColumn(col, cols);
            const draws_cell = next_col > col;
            if (draws_cell) try openDueLink(alloc, &out, &link_due, hyperlink);
            const unopened_link = if (link_due) hyperlink else null;
            // Only a reflow at a break before the tab on its row moves it
            // (`RowTabs.after`), so a tab with no break before it keeps no
            // span.
            const notes_tab = word_breaks.last != null;
            if (notes_tab) try row_tabs.add(alloc, row_starts.count, out.items.len, next_col -| col, i, 1, unopened_link);
            try out.appendNTimes(alloc, ' ', next_col -| col);
            col = @max(col, next_col);
            i += 1;
            if (!literal_command) word_breaks.takeTab(out.items, tab_start, i, sgr, if (link_due) null else hyperlink);
            // A tab that draws no cell, at the row's last column, leaves a run
            // of zero-width characters going, so the run's row bound holds
            // across it.
            if (draws_cell) zero_width_run_bytes = 0;
            open_after_space = true;
            // At the row's last column each tab after this one writes
            // nothing, changes nothing, and starts no row, so the wrap steps
            // over the run at once. Its bytes still count as work
            // (RULES H3). A source map would record each of them, so a wrap with
            // one, which only prose has, steps one by one. Prose with none
            // steps over the run too.
            if (source_map == null and col >= cols and (!builtin.is_test or test_skip_tab_runs)) {
                const run_end = std.mem.findNonePos(u8, text, i, "\t") orelse text.len;
                try build_checkpoint.consume(checkpoint, run_end - i);
                if (notes_tab) try row_tabs.add(alloc, row_starts.count, out.items.len, 0, i, run_end - i, unopened_link);
                i = run_end;
            }
            continue;
        }
        if (ch < 32) {
            if (base_gutter == 0 or row_has_content) try out.append(alloc, ch);
            i += 1;
            continue;
        }

        // Fast path for a contiguous run of printable ASCII prose (including
        // single spaces) that fits on the current row with default style, no
        // hyperlink, and no special line-start marker. Updating `word_breaks`
        // from the last two spaces in the copied slice preserves overflow
        // reflow and orphan-wrap semantics identically.
        if (ch >= 0x21 and ch <= 0x7e and
            source_map == null and
            row_limit == null and
            !literal_command and
            !in_held_open_line and
            content_cols > 0 and
            col <= cols and
            i >= line_marker_end and
            !drop_blank.holds(i) and
            !sgr.isActive() and
            hyperlink == null and
            (!builtin.is_test or test_ascii_bulk_wrap))
        {
            const room: usize = @as(usize, cols) + 1 - col;
            const limit = @min(text.len, i + room);
            var end = i + 1;
            while (end < limit) : (end += 1) {
                const b = text[end];
                if (b < 0x20 or b > 0x7e) break;
                if (b == ' ' and end + 1 < limit and text[end + 1] == ' ') break;
            }
            if (end < text.len and text[end] >= 0x80) end -= 1;
            while (end > i and text[end - 1] == ' ') end -= 1;
            if (end > i) {
                const run_len = end - i;
                if (run_len > 1) try build_checkpoint.consume(checkpoint, run_len - 1);
                try startRowText(alloc, &out, base_gutter, sgr, literal, hyperlink, &row_has_content, &link_due);
                const out_start = out.items.len;
                try out.appendSlice(alloc, text[i..end]);
                if (std.mem.findScalarLast(u8, text[i..end], ' ')) |rel_sp1| {
                    if (std.mem.findScalarLast(u8, text[i .. i + rel_sp1], ' ')) |rel_sp2| {
                        const had_before_sp2 = word_breaks.last != null or
                            std.mem.findScalar(u8, text[i .. i + rel_sp2], ' ') != null;
                        word_breaks.previous = .{
                            .start = out_start + rel_sp2,
                            .end = out_start + rel_sp2 + 1,
                            .source_end = i + rel_sp2 + 1,
                            .sgr = .{},
                            .hyperlink = null,
                            .next_sgr = .{},
                            .next_hyperlink = null,
                            .has_preceding_word = had_before_sp2,
                        };
                        word_breaks.last = .{
                            .start = out_start + rel_sp1,
                            .end = out_start + rel_sp1 + 1,
                            .source_end = i + rel_sp1 + 1,
                            .sgr = .{},
                            .hyperlink = null,
                            .next_sgr = .{},
                            .next_hyperlink = null,
                            .has_preceding_word = true,
                        };
                    } else {
                        const had_before_sp1 = word_breaks.last != null;
                        if (word_breaks.last) |prev| word_breaks.previous = prev;
                        word_breaks.last = .{
                            .start = out_start + rel_sp1,
                            .end = out_start + rel_sp1 + 1,
                            .source_end = i + rel_sp1 + 1,
                            .sgr = .{},
                            .hyperlink = null,
                            .next_sgr = .{},
                            .next_hyperlink = null,
                            .has_preceding_word = had_before_sp1,
                        };
                    }
                    word_breaks.drawn_after_last = true;
                } else if (word_breaks.last != null) {
                    word_breaks.drawn_after_last = true;
                }
                col += @intCast(run_len);
                has_word_on_row = true;
                i = end;
                continue;
            }
        }

        // Fast path for a contiguous run of printable non-space ASCII bytes
        // that fit on the current row without wrapping or reflow. Stopping
        // before any byte followed by `>= 0x80` preserves keycap and combining
        // boundaries, and `consume` preserves checkpoint work accounting (RULES H3).
        if (ch >= 0x21 and ch <= 0x7e and
            source_map == null and
            content_cols > 0 and
            col <= cols and
            !drop_blank.holds(i) and
            (!builtin.is_test or test_ascii_bulk_wrap))
        {
            const room: usize = @as(usize, cols) + 1 - col;
            const limit = @min(text.len, i + room);
            var end = i + 1;
            while (end < limit and text[end] >= 0x21 and text[end] <= 0x7e) : (end += 1) {}
            if (end < text.len and text[end] >= 0x80) end -= 1;
            if (end > i) {
                const run_len = end - i;
                if (run_len > 1) try build_checkpoint.consume(checkpoint, run_len - 1);
                if (literal_command) zero_width_run_bytes = 0;
                try startRowText(alloc, &out, base_gutter, sgr, literal, hyperlink, &row_has_content, &link_due);
                try openDueLink(alloc, &out, &link_due, hyperlink);
                try out.appendSlice(alloc, text[i..end]);
                col += @intCast(run_len);
                has_word_on_row = true;
                if (in_held_open_line and open_after_space) {
                    open_words.start(word_breaks.last);
                    open_after_space = false;
                }
                i = end;
                continue;
            }
        }

        const unit: display_width.DisplayUnit = if (ch >= 0x20 and ch <= 0x7e and
            (i + 1 == text.len or text[i + 1] < 0x80))
            .{ .byte_len = 1, .cell_width = 1 }
        else
            display_width.displayUnitAt(text, i);
        if (drop_blank.holds(i) and (ch == ' ' or unit.cell_width == 0)) {
            i = if (ch == ' ')
                try droppedBlanksEnd(text, i, drop_blank, source_map == null, rest_scans, checkpoint)
            else
                i + @max(unit.byte_len, 1);
            continue;
        }
        const w_usize = unit.cell_width;
        if (w_usize == 0) {
            if (literal_command and
                zero_width_run_bytes +| unit.byte_len > literal_command_zero_width_row_byte_limit)
            {
                // The row goes on with zero-width characters, so it opens
                // its link only before a cell it draws.
                col = try appendAssistantContinuation(
                    alloc,
                    &out,
                    sgr,
                    if (link_due) null else hyperlink,
                    null,
                    continuation,
                    cols,
                    base_gutter,
                    1,
                    literal,
                );
                link_due = hyperlink != null;
                // The row goes on with the line, so a space on it after the
                // line's word is still a break: a word that does not fit
                // after a run of tabs and marks wraps whole, as it does when
                // the run stays on one row. The breaks before are the last
                // row's.
                word_breaks = .{};
                row_has_content = true;
                zero_width_run_bytes = 0;
                try row_starts.add(alloc, i);
            }
            try startRowText(alloc, &out, base_gutter, sgr, literal, hyperlink, &row_has_content, &link_due);
            if (source_map) |map| try map.record(alloc, i, out.items.len);
            const marks_start = out.items.len;
            try out.appendSlice(alloc, text[i .. i + unit.byte_len]);
            if (literal_command) zero_width_run_bytes += unit.byte_len;
            i += unit.byte_len;
            // A mark draws no cell, so it opens no link that is only due:
            // the run's next row takes only the link the row holds, and a
            // reflow that moves a cell past it opens the due link before
            // that cell.
            if (!literal_command) word_breaks.takeMarks(out.items, marks_start, i, sgr, if (link_due) null else hyperlink);
            continue;
        } else if (literal_command) {
            zero_width_run_bytes = 0;
        }
        const replace_wide_unit = too_wide.replaces(content_cols, w_usize);
        const w = too_wide.width(content_cols, w_usize);

        if (ch == ' ' and display_width.shouldWrapAt(col, w, cols)) {
            // The blanks and zero-width characters that end the line after
            // the row's last break draw no cell, so they go with the break
            // and start no row. An open line can still
            // go on after them.
            const rest_end = if (literal_command or in_held_open_line) null else try rest_scans.find(text, i + unit.byte_len, checkpoint);
            if (rest_end) |line_end| {
                drop_blank = .{ .from = i, .until = line_end };
                continue;
            }
            const orphan_wrap: ?OrphanWrap = if (word_breaks.last == null or in_unclosed_line)
                null
            else
                try orphanWrapAtSpace(alloc, &out, word_breaks.last.?, row_tabs.after(row_starts.count, word_breaks.last.?.source_end), text, i + unit.byte_len, w, continuation, cols, base_gutter, literal, source_map);
            if (orphan_wrap) |wrap| {
                col = wrap.col;
                // The row opens the link before its next cell when the moved
                // word left none open.
                link_due = !wrap.link_open and hyperlink != null;
                word_breaks = .{};
                // A row that starts with a kept space has no word before it,
                // so that space is no break.
                has_word_on_row = wrap.moves_word;
                row_has_content = true;
                // A wrap that keeps no space starts its row at the next word,
                // as the plain wrap below does for prose: it drops the space
                // that did not fit, the run's last space, since a word follows
                // it.
                if (!wrap.keeps_space) {
                    i += unit.byte_len;
                    // The tabs and zero-width characters between the dropped
                    // space and the word go with it.
                    drop_blank = .{ .from = i, .until = tabAndMarkRunEnd(text, i) };
                    try row_starts.add(alloc, drop_blank.until);
                    continue;
                }
                try row_starts.add(alloc, wrap.source_end);
            } else {
                // Prose drops the rest of the run with the space that did not
                // fit, so the next row starts at its word, not a column right
                // of it. The row closes with the styles it drew, and the next
                // opens with its word's. Literal text keeps its spaces.
                var row_sgr = sgr;
                var row_hyperlink = if (link_due) null else hyperlink;
                if (!literal_command) if (word_breaks.last) |run| {
                    // A run that ends the row and holds zero-width characters
                    // goes with the break too, as a reflow at it does, since
                    // tmux would draw them on its spaces.
                    if (run.has_marks and !word_breaks.drawn_after_last and onlyEscapes(out.items[run.end..])) {
                        cutRowEnd(&out, run.start, source_map);
                        row_sgr = run.sgr;
                        row_hyperlink = run.hyperlink;
                    }
                };
                try closeAssistantRowStyles(alloc, &out, row_sgr, row_hyperlink);
                i += unit.byte_len;
                if (!literal_command) {
                    // The run goes in one step, so its bytes count as work.
                    // A closed line's rest-of-line scan read them already,
                    // but an open line makes none (RULES H3).
                    const run_end = skipWrappedSpaceRun(text, i, &sgr, &hyperlink);
                    try build_checkpoint.consume(checkpoint, rest_scans.uncountedLen(i, run_end));
                    i = run_end;
                }
                // Prose's next row starts at the word after the run, so it
                // draws its indent only when that word's first cell fits after
                // it, as a reflow there measures the row.
                const first_width: u16 = if (literal_command) w else if (firstVisibleWidth(text[i..])) |width| too_wide.width(content_cols, width) else w;
                // The next row opens the link before its first cell, which
                // can be past a close or another link.
                col = try openAssistantContinuationRow(
                    alloc,
                    &out,
                    sgr,
                    null,
                    continuation,
                    cols,
                    base_gutter,
                    first_width,
                    literal,
                );
                link_due = hyperlink != null;
                word_breaks = .{};
                has_word_on_row = false;
                row_has_content = true;
                try row_starts.add(alloc, i);
                if (in_held_open_line) open_after_space = true;
                continue;
            }
        }

        if (display_width.shouldWrapAt(col, w, cols)) {
            if (word_breaks.last) |word_break| {
                var break_to_use = word_break;
                if (word_breaks.previous) |previous| {
                    if (previous.has_preceding_word and
                        !in_unclosed_line and
                        isFinalWordOnLine(text, i))
                    {
                        const moved = try movedText(alloc, out.items, previous.end, row_tabs.after(row_starts.count, previous.source_end), continuation, cols, base_gutter, w);
                        if (moved != null and wordBreakFits(moved.?, 0, text, i, cols)) break_to_use = previous;
                    }
                }

                if (try reflowAtWordBreak(
                    alloc,
                    &out,
                    break_to_use,
                    row_tabs.after(row_starts.count, break_to_use.source_end),
                    continuation,
                    cols,
                    base_gutter,
                    w,
                    literal,
                    .keep,
                    source_map,
                )) |reflowed| {
                    col = reflowed.col;
                    link_due = !reflowed.link_open and hyperlink != null;
                    word_breaks = .{};
                    row_has_content = true;
                    try row_starts.add(alloc, break_to_use.source_end);
                    // On an open line the reflow moves only the word being
                    // written, which now starts its row.
                    if (in_held_open_line and !open_after_space) {
                        if (open_words.last) |*word| word.break_before = null;
                    }
                }
            }
        }

        if (display_width.shouldWrapAt(col, w, cols)) {
            col = try appendAssistantContinuation(
                alloc,
                &out,
                sgr,
                if (link_due) null else hyperlink,
                hyperlink,
                continuation,
                cols,
                base_gutter,
                w,
                literal,
            );
            link_due = false;
            word_breaks = .{};
            has_word_on_row = false;
            row_has_content = true;
            try row_starts.add(alloc, i);
        }

        try startRowText(alloc, &out, base_gutter, sgr, literal, hyperlink, &row_has_content, &link_due);
        // A link that opens for a space belongs to that space's break, so a
        // wrap that drops the space drops the link with it, and the row
        // above holds no link with no cell in it.
        const link_start = out.items.len;
        const opens_link = link_due and hyperlink != null;
        try openDueLink(alloc, &out, &link_due, hyperlink);

        if (source_map) |map| try map.record(alloc, i, out.items.len);
        const space_start = out.items.len;
        if (replace_wide_unit) {
            try out.append(alloc, '?');
        } else {
            try out.appendSlice(alloc, text[i .. i + unit.byte_len]);
        }
        col += w;
        // A space in the line's marker is the marker's, so no break.
        if (ch == ' ' and has_word_on_row and i >= line_marker_end) {
            word_breaks.record(out.items, .{
                .start = if (opens_link) link_start else space_start,
                .end = out.items.len,
                .source_end = i + unit.byte_len,
                .sgr = sgr,
                .hyperlink = if (opens_link) null else hyperlink,
                .next_sgr = sgr,
                .next_hyperlink = hyperlink,
                .has_preceding_word = word_breaks.last != null,
            });
        } else if (ch != ' ') {
            has_word_on_row = true;
        }
        if (in_held_open_line) {
            if (ch == ' ') {
                open_after_space = true;
            } else if (open_after_space) {
                open_words.start(word_breaks.last);
                open_after_space = false;
            }
        }
        i += unit.byte_len;
        // The `?` takes the character's place, and its marks go with it, as
        // `transcript_blocks.unitOnRow` draws it. The bytes it drops count
        // as work, so a long run of them still polls for input (RULES H3).
        if (replace_wide_unit) {
            const marks_end = display_width.marksRunEnd(text, i);
            try build_checkpoint.consume(checkpoint, marks_end - i);
            i = marks_end;
        }
    }

    if (open_words.heldFrom()) |held| {
        out.items.len = held.start;
        try closeAssistantRowStyles(alloc, &out, held.sgr, held.hyperlink);
    }

    if (source_map) |map| try map.record(alloc, text.len, out.items.len);
    if (literal_command and !row_has_content) {
        try appendAssistantRowStart(alloc, &out, base_gutter, .{}, null, literal);
    }

    return out.toOwnedSlice(alloc);
}

/// Opens the link a row carries before the first cell it draws, once
/// (`link_due`).
fn openDueLink(alloc: Allocator, out: *std.ArrayList(u8), link_due: *bool, hyperlink: ?[]const u8) !void {
    if (!link_due.*) return;
    link_due.* = false;
    if (hyperlink) |open| try out.appendSlice(alloc, open);
}

fn closeAssistantRowStyles(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    sgr: assistant_pacer.SgrState,
    hyperlink: ?[]const u8,
) !void {
    if (sgr.isActive()) try out.appendSlice(alloc, "\x1b[0m");
    if (hyperlink != null) try out.appendSlice(alloc, "\x1b]8;;\x1b\\");
}

fn appendAssistantRowStart(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    base_gutter: u16,
    sgr: assistant_pacer.SgrState,
    hyperlink: ?[]const u8,
    literal: Literal,
) !void {
    if (literal == .railed and base_gutter >= 2) {
        try out.appendSlice(alloc, "│ ");
        try out.appendNTimes(alloc, ' ', base_gutter - 2);
    } else {
        try out.appendNTimes(alloc, ' ', base_gutter);
    }
    if (sgr.isActive()) {
        var reopen: [assistant_pacer.SgrState.max_opens_bytes]u8 = undefined;
        const n = sgr.writeOpens(reopen[0..]);
        try out.appendSlice(alloc, reopen[0..n]);
    }
    if (hyperlink) |open| try out.appendSlice(alloc, open);
}

pub fn gutterWidth(cols: u16) u16 {
    return if (cols >= 3) 2 else if (cols == 2) 1 else 0;
}

/// Counts each line's bytes and its break as work for `checkpoint`, so a
/// pending key stops a table or a code block of many rows (RULES H3).
pub fn prefixStructuralRows(alloc: Allocator, bytes: []const u8, gutter: u16, checkpoint: ?*build_checkpoint.BuildCheckpoint) ![]u8 {
    if (gutter == 0 or bytes.len == 0) return alloc.dupe(u8, bytes);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var line_start: usize = 0;
    while (line_start < bytes.len) {
        const newline = std.mem.findScalarPos(u8, bytes, line_start, '\n');
        const line_end = newline orelse bytes.len;
        try build_checkpoint.consume(checkpoint, line_end - line_start + 1);
        if (firstVisibleWidth(bytes[line_start..line_end]) != null) {
            try out.appendNTimes(alloc, ' ', gutter);
        }
        try out.appendSlice(alloc, bytes[line_start..line_end]);
        if (newline) |_| try out.append(alloc, '\n');
        line_start = line_end + 1;
    }
    return out.toOwnedSlice(alloc);
}

/// `bytes` is owned by the caller. `finalized_prefix_bytes` ends after the
/// last source hard newline and excludes soft wraps from the unfinished line.
const TranscriptAssistantWrap = struct {
    bytes: []u8,
    finalized_prefix_bytes: usize,
};

/// An open `last_line` leaves out its words that a later word could still move.
pub fn wrapTranscriptAssistantTextWithFinalityInterruptible(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    last_line: LastLine,
) !TranscriptAssistantWrap {
    var finalized_prefix_bytes: usize = 0;
    const bytes = try wrapAssistantTextWithBaseGutter(
        alloc,
        text,
        cols,
        gutterWidth(cols),
        .question_mark,
        .prose,
        checkpoint,
        &finalized_prefix_bytes,
        null,
        last_line,
        null,
    );
    return .{
        .bytes = bytes,
        .finalized_prefix_bytes = finalized_prefix_bytes,
    };
}

/// Incremental wrap cache for a single growing committed `.assistant_turn`
/// entry. Reuses the wrapped output across appends at clean line boundaries
/// (default SGR, no active hyperlink, non-empty prior content) and returns an
/// exact copy when the turn finishes unchanged (e.g. when `turn_summary` is
/// appended). Every reuse is verified by a content hash.
pub const AssistantWrapCache = struct {
    entry_id: u32 = 0,
    cols: u16 = 0,
    input_len: usize = 0,
    input_hash: u64 = 0,
    finalized_prefix_bytes: usize = 0,
    checkpoint_source_end: usize = 0,
    checkpoint_source_hash: u64 = 0,
    checkpoint_output_end: usize = 0,
    wrapped_bytes: []u8 = &.{},
    alloc: ?Allocator = null,

    pub fn deinit(self: *AssistantWrapCache) void {
        self.clear();
    }

    pub fn clear(self: *AssistantWrapCache) void {
        if (self.alloc) |alloc| {
            if (self.wrapped_bytes.len > 0) alloc.free(self.wrapped_bytes);
        }
        self.* = .{};
    }

    pub fn wrapInterruptible(
        self: *AssistantWrapCache,
        alloc: Allocator,
        entry_id: u32,
        text: []const u8,
        cols: u16,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
        store_result: bool,
    ) !TranscriptAssistantWrap {
        if (text.len == 0 or cols == 0) {
            return wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, checkpoint, .closed);
        }
        // Exact hit: entry did not change since last preparation (e.g. turn end).
        if (self.alloc != null and self.entry_id == entry_id and self.cols == cols and
            self.input_len == text.len and std.hash.Wyhash.hash(0, text) == self.input_hash)
        {
            const duped = try alloc.dupe(u8, self.wrapped_bytes);
            return .{
                .bytes = duped,
                .finalized_prefix_bytes = self.finalized_prefix_bytes,
            };
        }
        // Incremental append hit: only wrap the suffix after the last clean line boundary.
        if (self.alloc != null and self.entry_id == entry_id and self.cols == cols and
            self.checkpoint_source_end > 0 and self.checkpoint_source_end <= text.len and
            self.checkpoint_output_end <= self.wrapped_bytes.len and
            std.hash.Wyhash.hash(0, text[0..self.checkpoint_source_end]) == self.checkpoint_source_hash)
        {
            const suffix_text = text[self.checkpoint_source_end..];
            var suffix_finalized: usize = 0;
            var suffix_cp: WrapCheckpoint = .{};
            const suffix_bytes = try wrapAssistantTextFromRow(
                alloc,
                suffix_text,
                cols,
                gutterWidth(cols),
                .question_mark,
                .prose,
                checkpoint,
                &suffix_finalized,
                null,
                .closed,
                null,
                false,
                &suffix_cp,
                true,
            );
            defer alloc.free(suffix_bytes);

            const prefix = self.wrapped_bytes[0..self.checkpoint_output_end];
            const combined = try alloc.alloc(u8, prefix.len + suffix_bytes.len);
            errdefer alloc.free(combined);
            @memcpy(combined[0..prefix.len], prefix);
            @memcpy(combined[prefix.len..], suffix_bytes);

            const finalized = if (suffix_finalized > 0) prefix.len + suffix_finalized else prefix.len;
            const next_cp: WrapCheckpoint = if (suffix_cp.source_end > 0) .{
                .source_end = self.checkpoint_source_end + suffix_cp.source_end,
                .output_end = prefix.len + suffix_cp.output_end,
            } else .{
                .source_end = self.checkpoint_source_end,
                .output_end = self.checkpoint_output_end,
            };
            if (store_result) {
                try self.store(alloc, entry_id, cols, text, combined, finalized, next_cp);
            }
            return .{
                .bytes = combined,
                .finalized_prefix_bytes = finalized,
            };
        }

        // Cache miss: wrap whole entry and record clean line boundary for next append.
        var finalized_prefix_bytes: usize = 0;
        var cp: WrapCheckpoint = .{};
        const bytes = try wrapAssistantTextFromRow(
            alloc,
            text,
            cols,
            gutterWidth(cols),
            .question_mark,
            .prose,
            checkpoint,
            &finalized_prefix_bytes,
            null,
            .closed,
            null,
            false,
            if (store_result) &cp else null,
            false,
        );
        errdefer alloc.free(bytes);
        if (store_result) {
            try self.store(alloc, entry_id, cols, text, bytes, finalized_prefix_bytes, cp);
        }
        return .{
            .bytes = bytes,
            .finalized_prefix_bytes = finalized_prefix_bytes,
        };
    }

    fn store(
        self: *AssistantWrapCache,
        alloc: Allocator,
        entry_id: u32,
        cols: u16,
        text: []const u8,
        wrapped: []const u8,
        finalized_prefix_bytes: usize,
        cp: WrapCheckpoint,
    ) !void {
        const owned = try alloc.dupe(u8, wrapped);
        const input_hash = std.hash.Wyhash.hash(0, text);
        const cp_hash = if (cp.source_end == text.len)
            input_hash
        else if (cp.source_end > 0)
            std.hash.Wyhash.hash(0, text[0..cp.source_end])
        else
            0;
        self.clear();
        self.* = .{
            .entry_id = entry_id,
            .cols = cols,
            .input_len = text.len,
            .input_hash = input_hash,
            .finalized_prefix_bytes = finalized_prefix_bytes,
            .checkpoint_source_end = cp.source_end,
            .checkpoint_source_hash = cp_hash,
            .checkpoint_output_end = cp.output_end,
            .wrapped_bytes = owned,
            .alloc = alloc,
        };
    }
};

const RetentionSourceMap = struct {
    const Point = struct { source: usize, rendered: usize };
    rows: if (builtin.is_test) std.ArrayList(usize) else void = if (builtin.is_test) .empty else {},
    points: std.ArrayList(Point) = .empty,

    pub fn deinit(self: *RetentionSourceMap, alloc: Allocator) void {
        if (comptime builtin.is_test) self.rows.deinit(alloc);
        self.points.deinit(alloc);
    }

    fn record(self: *RetentionSourceMap, alloc: Allocator, source: usize, rendered: usize) !void {
        try self.points.append(alloc, .{ .source = source, .rendered = rendered });
    }

    fn boundary(self: RetentionSourceMap, comptime field: enum { source, rendered }, offset: usize) Point {
        var lo: usize = 0;
        var hi = self.points.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (@field(self.points.items[mid], @tagName(field)) <= offset) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) .{ .source = 0, .rendered = 0 } else self.points.items[lo - 1];
    }

    pub fn sourceAt(self: RetentionSourceMap, rendered: usize) usize {
        return self.boundary(.rendered, rendered).source;
    }
};

/// Caller-owned source coordinates emitted by the actual wrapping decisions.
/// Generated gutters and presentation controls never split an input display unit.
pub fn retentionSourceMap(alloc: Allocator, text: []const u8, cols: u16) !RetentionSourceMap {
    var map: RetentionSourceMap = .{};
    errdefer map.deinit(alloc);
    const wrapped = try wrapAssistantTextWithBaseGutter(
        alloc,
        text,
        cols,
        gutterWidth(cols),
        .question_mark,
        .prose,
        null,
        null,
        &map,
        .closed,
        null,
    );
    defer alloc.free(wrapped);
    var leading: usize = 0;
    while (leading < wrapped.len and wrapped[leading] == '\n') : (leading += 1) {}
    if (comptime builtin.is_test) {
        const skip = @min(leading, map.rows.items.len);
        @memmove(map.rows.items[0 .. map.rows.items.len - skip], map.rows.items[skip..]);
        map.rows.items.len -= skip;
    }
    for (map.points.items) |*point| point.rendered -|= leading;
    return map;
}

/// `wrapLiteralCommandOutput`. With a `row_limit`, it stops once it has
/// started the row after the limit (`wrapAssistantTextWithBaseGutter`).
pub fn wrapLiteralCommandOutputRows(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    row_limit: ?usize,
) ![]u8 {
    if (cols == 0) return alloc.alloc(u8, 0);
    const gutter = if (cols >= 3) @as(u16, 2) else @as(u16, 0);
    return wrapAssistantTextWithBaseGutter(
        alloc,
        text,
        cols,
        gutter,
        .question_mark,
        .railed,
        null,
        null,
        null,
        .closed,
        row_limit,
    );
}

/// Columns of blank indent before every row of tool detail in Ctrl+O, past
/// the two of the tool's own line.
pub const full_detail_indent: u16 = 4;

/// Reflows literal tool detail for Ctrl+O under a blank four-column indent.
pub fn wrapLiteralToolOutputInterruptible(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    return wrapLiteralToolOutputFromRowInterruptible(alloc, text, cols, checkpoint, false);
}

/// `wrapLiteralToolOutputInterruptible` for the last rows of a longer line,
/// as a paged command record hands them on: `first_row_has_word` says that
/// the first of them goes on from a row with the line's word on it, as one
/// that the zero-width bound starts does.
pub fn wrapLiteralToolOutputFromRowInterruptible(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    first_row_has_word: bool,
) ![]u8 {
    if (cols == 0) return alloc.alloc(u8, 0);
    // A screen too narrow for the indent and some text drops it.
    const gutter: u16 = if (cols > full_detail_indent + 1) full_detail_indent else 0;
    return wrapAssistantTextFromRow(
        alloc,
        text,
        cols,
        gutter,
        .question_mark,
        .plain,
        checkpoint,
        null,
        null,
        .closed,
        null,
        first_row_has_word,
        null,
        false,
    );
}

const LiteralCommandOutputPrefix = struct {
    bytes: []u8,
    has_more: bool,

    pub fn deinit(self: *LiteralCommandOutputPrefix, alloc: Allocator) void {
        alloc.free(self.bytes);
        self.* = undefined;
    }
};

/// The first `row_limit` rows of `wrapLiteralCommandOutput`, for the compact
/// view, and whether the whole wrap has more. It is the same wrap, stopped at
/// the row after the limit, so its memory follows the rows it shows, not the
/// size of the record.
///
/// That bound holds for a record as `command_output_content.Decoder` writes
/// it, with no line break, carriage return, escape, or control byte but a
/// tab: a row of such text draws at most its columns, and starts the next row
/// after `literal_command_zero_width_row_byte_limit` bytes of zero-width
/// characters. Tabs past the row's last column and the marks a `?` drops
/// write nothing, but the wrap still reads them. A carriage return, an
/// escape, or a control byte starts no row, so in other text a long run of
/// them makes one row as long as the run.
pub fn wrapLiteralCommandOutputPrefix(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    row_limit: usize,
) !LiteralCommandOutputPrefix {
    if (row_limit == 0 or cols == 0) {
        return .{
            .bytes = try alloc.alloc(u8, 0),
            .has_more = text.len > 0,
        };
    }

    const wrapped = try wrapLiteralCommandOutputRows(alloc, text, cols, row_limit);
    defer alloc.free(wrapped);
    const prefix = literalPhysicalRowPrefix(wrapped, row_limit);
    return .{
        .bytes = try alloc.dupe(u8, prefix),
        .has_more = literalHardLineCount(wrapped) > row_limit,
    };
}

/// Whether a row with `content_cols` columns of text draws a character
/// `cell_width` columns wide as `?`: one wider than the row, as
/// `transcript_blocks.unitOnRow` draws it. The `?` takes the character's marks
/// with it (`display_width.marksRunEnd`).
fn drawsAsQuestionMark(content_cols: u16, cell_width: usize) bool {
    return content_cols > 0 and cell_width > content_cols;
}

/// What a wrap draws for a character wider than the row's text columns: the
/// transcript's wraps draw it as `?` (`drawsAsQuestionMark`), and the plain
/// wrap keeps it.
const TooWide = enum {
    kept,
    question_mark,

    /// Whether a row with `content_cols` columns of text draws a character
    /// `cell_width` columns wide as `?`.
    fn replaces(self: TooWide, content_cols: u16, cell_width: usize) bool {
        return self == .question_mark and drawsAsQuestionMark(content_cols, cell_width);
    }

    /// The columns that such a character takes on that row.
    fn width(self: TooWide, content_cols: u16, cell_width: usize) u16 {
        return if (self.replaces(content_cols, cell_width)) 1 else @intCast(cell_width);
    }
};

fn literalHardLineCount(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    return std.mem.count(u8, bytes, "\n") + 1;
}

fn literalPhysicalRowPrefix(bytes: []const u8, row_count: usize) []const u8 {
    if (row_count == 0) return bytes[0..0];
    var rows: usize = 1;
    for (bytes, 0..) |byte, index| {
        if (byte != '\n') continue;
        if (rows == row_count) return bytes[0..index];
        rows += 1;
    }
    return bytes;
}

/// Ends the row, closing `held`, the link it holds, and starts the next,
/// opening `opens` there.
fn appendAssistantContinuation(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    sgr: assistant_pacer.SgrState,
    held: ?[]const u8,
    opens: ?[]const u8,
    continuation: ?AssistantContinuation,
    cols: u16,
    base_gutter: u16,
    next_width: u16,
    literal: Literal,
) !u16 {
    try closeAssistantRowStyles(alloc, out, sgr, held);
    return openAssistantContinuationRow(alloc, out, sgr, opens, continuation, cols, base_gutter, next_width, literal);
}

/// Whether a continuation row draws `prefix`, the marker's indent or the
/// line's prose indent, before a first cell `first_width` wide: only when
/// the row has room for both. A row too narrow for them draws the gutter
/// alone, and its text starts right after it.
fn drawsContinuationPrefix(prefix: AssistantContinuation, cols: u16, base_gutter: u16, first_width: usize) bool {
    const total_indent = @as(usize, base_gutter) + continuationWidth(prefix);
    return total_indent < cols and first_width <= @as(usize, cols) - total_indent;
}

/// The columns before the text of a continuation row whose first cell is
/// `first_width` wide (`drawsContinuationPrefix`). The reflows measure the
/// row that `openAssistantContinuationRow` draws with it.
fn continuationRowIndent(continuation: ?AssistantContinuation, cols: u16, base_gutter: u16, first_width: usize) usize {
    if (continuation) |prefix| if (drawsContinuationPrefix(prefix, cols, base_gutter, first_width)) return @as(usize, base_gutter) + continuationWidth(prefix);
    return base_gutter;
}

/// `appendAssistantContinuation` after the row's styles are closed: the line
/// break, the gutter and marker indent, and the reopened styles.
fn openAssistantContinuationRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    sgr: assistant_pacer.SgrState,
    hyperlink: ?[]const u8,
    continuation: ?AssistantContinuation,
    cols: u16,
    base_gutter: u16,
    next_width: u16,
    literal: Literal,
) !u16 {
    try out.append(alloc, '\n');

    if (literal == .railed and base_gutter >= 2) {
        try out.appendSlice(alloc, "│ ");
        try out.appendNTimes(alloc, ' ', base_gutter - 2);
    } else {
        try out.appendNTimes(alloc, ' ', base_gutter);
    }
    var col: u16 = base_gutter + 1;
    if (continuation) |prefix| {
        const indent = continuationWidth(prefix);
        const total_indent = @as(usize, base_gutter) + indent;
        if (drawsContinuationPrefix(prefix, cols, base_gutter, next_width)) {
            switch (prefix) {
                .list_indent, .prose_indent => try out.appendNTimes(alloc, ' ', indent),
                .blockquote => |blockquote| {
                    try out.appendNTimes(alloc, ' ', blockquote.indent);
                    for (0..blockquote.depth) |_| {
                        try ansi.writeMarked(alloc, out, shared_theme.current().quote_open, ansi.vertical_rule_prefix, .dim);
                    }
                    try out.appendNTimes(alloc, ' ', blockquote.list);
                },
            }
            col = @intCast(total_indent + 1);
        }
    }
    if (sgr.isActive()) {
        var reopen: [assistant_pacer.SgrState.max_opens_bytes]u8 = undefined;
        const n = sgr.writeOpens(reopen[0..]);
        try out.appendSlice(alloc, reopen[0..n]);
    }
    if (hyperlink) |open| try out.appendSlice(alloc, open);
    return col;
}

/// Where the rest of a prose space run that a wrap drops ends, from `start`:
/// after its last space or tab. A tab draws no cell of the line's own, so it
/// goes with the spaces, as it does at the line's start.
/// Escapes between its blanks, such as a code span's or a link's end or the
/// pacer's reassertion, draw nothing there, so they only update `sgr` and
/// `hyperlink`, which the next row opens with. Escapes after the last blank
/// stay for the word.
///
/// Zero-width characters in the run, such as a zero-width space or a
/// combining mark, go with it too. Such a character marks the character
/// before it, a blank of the run, and tmux draws it on that blank, which the
/// wrap drops, so the next row does not start with it.
fn skipWrappedSpaceRun(text: []const u8, start: usize, sgr: *assistant_pacer.SgrState, hyperlink: *?[]const u8) usize {
    var run_end = start;
    var run_sgr = sgr.*;
    var run_hyperlink = hyperlink.*;
    var i = start;
    while (i < text.len) {
        if (text[i] == ' ' or text[i] == '\t') {
            // The styles are large, so they are copied once for each run of
            // blanks, not once for each blank.
            while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
            run_end = i;
            sgr.* = run_sgr;
            hyperlink.* = run_hyperlink;
            continue;
        }
        const step = noCellStep(text, i) orelse break;
        i = step.end;
        if (step.marks) {
            run_end = i;
            sgr.* = run_sgr;
            hyperlink.* = run_hyperlink;
            continue;
        }
        const seq = text[step.start..step.end];
        run_sgr.apply(seq);
        if (link_rows.linkSequence(seq)) |update| switch (update) {
            .open => |open| run_hyperlink = open,
            .close => run_hyperlink = null,
        };
    }
    return run_end;
}

/// Writes the gutter that starts a row's text, with the styles the text
/// carries, before the first byte of text on a row that a gutter begins.
/// The row then opens its link before its first cell (`link_due`).
fn startRowText(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    base_gutter: u16,
    sgr: assistant_pacer.SgrState,
    literal: Literal,
    hyperlink: ?[]const u8,
    row_has_content: *bool,
    link_due: *bool,
) !void {
    if (base_gutter == 0 or row_has_content.*) return;
    try appendAssistantRowStart(alloc, out, base_gutter, sgr, null, literal);
    row_has_content.* = true;
    link_due.* = hyperlink != null;
}

/// Writes `seq`, one whole escape sequence of the text, when the row
/// `writes` its escapes, and follows the styles and the link it sets. A row
/// opens a link before the first cell it draws (`link_due`), so an opener
/// writes nothing and ends the link the row holds, and a close while the row
/// holds no link closes nothing, so it is left out.
fn appendWrapEscape(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    seq: []const u8,
    writes: bool,
    sgr: *assistant_pacer.SgrState,
    hyperlink: *?[]const u8,
    link_due: *bool,
) !void {
    sgr.apply(seq);
    if (link_rows.linkSequence(seq)) |update| {
        const holds_link = !link_due.* and hyperlink.* != null;
        switch (update) {
            .open => |open| {
                hyperlink.* = open;
                link_due.* = true;
                if (holds_link and writes) try out.appendSlice(alloc, link_rows.link_close);
                return;
            },
            .close => {
                hyperlink.* = null;
                link_due.* = false;
                if (!holds_link) return;
            },
        }
    }
    if (writes) try out.appendSlice(alloc, seq);
}

/// One step over bytes at `text[start]` that draw no cell: a whole escape
/// sequence, or a run of zero-width characters (`marks`).
const NoCellStep = struct { start: usize, end: usize, marks: bool };

/// The step that `NoCellStep` describes at `start`, or null when a byte that
/// draws, a space, a control byte, or an escape cut short comes there. The
/// scans of the blanks and marks around a break take it.
fn noCellStep(text: []const u8, start: usize) ?NoCellStep {
    if (text[start] == 0x1b) {
        const end = display_width.ansiSequenceEnd(text, start);
        return if (end > start) .{ .start = start, .end = end, .marks = false } else null;
    }
    const end = display_width.nonAsciiMarksEnd(text, start);
    return if (end > start) .{ .start = start, .end = end, .marks = true } else null;
}

/// The end of the tabs and zero-width characters at `start`, and of the
/// escapes among them; `start` when none come there. A tab draws no cell of
/// the line's own, so a wrap that drops the space before it drops it with
/// the marks.
fn tabAndMarkRunEnd(text: []const u8, start: usize) usize {
    var end = start;
    var i = start;
    while (i < text.len) {
        if (text[i] == '\t') {
            i += 1;
            end = i;
            continue;
        }
        const step = noCellStep(text, i) orelse break;
        i = step.end;
        if (step.marks) end = i;
    }
    return end;
}

/// How many steps the scans for a rest of a line that draws no cell have
/// taken in tests, so a test can pin how much work a wrap does without
/// reading a clock (`RULES.md` V6).
threadlocal var test_rest_of_line_steps: usize = 0;

/// What a scan from `start` found in the rest of the line that holds it.
/// When, from `start` to the line's end, the line holds only spaces, tabs,
/// escapes, and zero-width characters, `no_cell` is true and `end` is the
/// line's end, and `marks` tells whether a zero-width character is among
/// them. Such a rest draws no cell after a break: a tab
/// there moves to a stop and draws no cell of the line's own.
/// Otherwise `end` is the first byte that draws a cell.
const RestOfLineScan = struct { end: usize, no_cell: bool, marks: bool };

fn scanRestOfLine(text: []const u8, start: usize) RestOfLineScan {
    var marks = false;
    var i = start;
    while (i < text.len and text[i] != '\n' and text[i] != '\r') {
        if (builtin.is_test) test_rest_of_line_steps += 1;
        if (text[i] == ' ' or text[i] == '\t') {
            // A run of blanks goes in one step.
            i = if (!builtin.is_test or test_skip_tab_runs) std.mem.findNonePos(u8, text, i, " \t") orelse text.len else i + 1;
            continue;
        }
        const step = noCellStep(text, i) orelse return .{ .end = i, .no_cell = false, .marks = marks };
        if (step.marks) marks = true;
        i = step.end;
    }
    return .{ .end = i, .no_cell = true, .marks = marks };
}

/// The scans for a rest of a line that draws no cell that one wrap makes at
/// its breaks, whose starts only move forward. A scan that finds none
/// stopped at a byte that draws a cell, so every later start up to there
/// finds none too. A later scan from there reads nothing again, and the
/// scans read each byte of a line once, where the wrap after a break goes on
/// at the next tab. The bytes a scan reads count as
/// work (RULES H3).
const RestOfLineScans = struct {
    none_until: ?usize = null,
    /// The end of the bytes that the scans read, which counted as work.
    counted_until: usize = 0,

    fn find(self: *RestOfLineScans, text: []const u8, start: usize, checkpoint: ?*build_checkpoint.BuildCheckpoint) !?usize {
        if (self.none_until) |until| if (start <= until) return null;
        const scan = scanRestOfLine(text, start);
        try build_checkpoint.consume(checkpoint, scan.end - start);
        self.counted_until = @max(self.counted_until, scan.end);
        if (scan.no_cell) return scan.end;
        self.none_until = scan.end;
        return null;
    }

    /// How many of the bytes from `start` to `end` no scan counted as work.
    fn uncountedLen(self: RestOfLineScans, start: usize, end: usize) usize {
        return end -| @max(start, self.counted_until);
    }
};

/// The spaces, tabs, and zero-width characters from `from` to `until` that
/// make no cell and no row: a break left them alone.
const BlankDrop = struct {
    from: usize = 0,
    until: usize = 0,

    fn holds(self: BlankDrop, index: usize) bool {
        return index >= self.from and index < self.until;
    }
};

/// Where the wrap goes on after the dropped space or tab at `start`. A
/// dropped blank draws nothing, so a wrap with no source map, which would
/// record each one, steps over the run of spaces and tabs that `drop` holds
/// at once. The run's bytes still count as work, past the first, which the
/// loop's tick took (RULES H3).
fn droppedBlanksEnd(
    text: []const u8,
    start: usize,
    drop: BlankDrop,
    no_source_map: bool,
    rest_scans: RestOfLineScans,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !usize {
    if (!no_source_map or (builtin.is_test and !test_skip_tab_runs)) return start + 1;
    const end = @max(@min(std.mem.findNonePos(u8, text, start, " \t") orelse text.len, drop.until), start + 1);
    try build_checkpoint.consume(checkpoint, rest_scans.uncountedLen(start + 1, end));
    return end;
}

/// How the prose line at `line_start` lays out: the indent of its rows after
/// the first, and the blanks at its text's start that make no row. A marker
/// wider than the row wraps, so its text starts at a column that only the
/// wrap reaches: then `text_start` is where that text starts, and the wrap
/// finds its blanks there. A footnote or definition marker that
/// does not fit is left out instead (`leftOutMarker`), and the loop finds
/// them again where it ends. `marker_end` is where the marker ends: every
/// space before it, such as a quote rail's before a list marker, is the
/// marker's, so no wrap breaks there.
const ProseLineStart = struct { continuation: ?AssistantContinuation, drop: BlankDrop, text_start: ?usize = null, marker_end: usize };

/// The scans of the line's marker or prose indent, and of the blanks after
/// it, count as work, each once it ends, so a key pressed while they read a
/// long marker or run of blanks stops the wrap before the next scan reads it
/// again (RULES H3).
fn proseLineStart(
    text: []const u8,
    line_start: usize,
    col: u16,
    cols: u16,
    content_cols: u16,
    too_wide: TooWide,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !ProseLineStart {
    // Plain ASCII letters can never start a list/definition/footnote/blockquote
    // marker, a prose indent, or a leading zero-width blank run.
    if (line_start < text.len) {
        const first = text[line_start];
        if ((first >= 'A' and first <= 'Z') or (first >= 'a' and first <= 'z')) {
            return .{ .continuation = null, .drop = .{}, .marker_end = line_start };
        }
    }
    const continuation = assistantContinuation(text, line_start);
    const line_text = lineTextStart(text, line_start, continuation);
    const prefix_len = if (continuation) |prefix| switch (prefix) {
        .prose_indent => |width| width,
        else => line_text.index - line_start,
    } else 0;
    try build_checkpoint.consume(checkpoint, prefix_len);
    if (@as(usize, col) + line_text.width > @as(usize, cols) + 1) {
        const marker = leftOutMarker(text, line_start) orelse
            return .{ .continuation = continuation, .drop = .{}, .text_start = line_text.index, .marker_end = line_text.index };
        try build_checkpoint.consume(checkpoint, marker.end - line_start);
    }
    const drop = lineStartBlankDrop(text, line_text, col, cols, content_cols, too_wide);
    try build_checkpoint.consume(checkpoint, drop.until - drop.from);
    // The drop takes the spaces that a prose indent counts, so the line's
    // text starts its first row, and the rows after it take no indent
    // either. A drop of only the marks before those spaces
    // leaves them, and the indent with them, as the text without the marks
    // keeps it.
    const drops_indent = continuation != null and continuation.? == .prose_indent and dropTakesSpace(text, drop);
    return .{ .continuation = if (drops_indent) null else continuation, .drop = drop, .marker_end = line_text.index };
}

/// Whether `drop` holds a space of `text`, outside its escapes.
fn dropTakesSpace(text: []const u8, drop: BlankDrop) bool {
    var i = drop.from;
    while (i < drop.until) {
        if (text[i] == ' ') return true;
        i = if (text[i] == 0x1b) @max(display_width.ansiSequenceEnd(text, i), i + 1) else i + 1;
    }
    return false;
}

/// The blanks that start a line's text, after its marker (`lineTextStart`),
/// and make no row (`zeroWidthLineStartEnd`).
fn lineStartBlankDrop(
    text: []const u8,
    line_text: LineTextStart,
    col: u16,
    cols: u16,
    content_cols: u16,
    too_wide: TooWide,
) BlankDrop {
    const text_col = col +| @as(u16, @intCast(@min(line_text.width, std.math.maxInt(u16))));
    const until = zeroWidthLineStartEnd(text, line_text.index, text_col, cols, content_cols, too_wide) orelse return .{};
    return .{ .from = line_text.index, .until = until };
}

/// Where the spaces, tabs, and zero-width characters that start a line's text
/// at `start` end, when they make no row: the row from `col` would hold a
/// zero-width character and no cell of the line's own, and tmux joins such a
/// character to the cell before it, the gutter or the marker. Null when they
/// keep their row.
fn zeroWidthLineStartEnd(text: []const u8, start: usize, col: u16, cols: u16, content_cols: u16, too_wide: TooWide) ?usize {
    var next_col: usize = col;
    var zero_width = false;
    var row_ends = false;
    var blank_seen = false;
    var space_seen = false;
    var leading_marks_end: ?usize = null;
    var i = start;
    while (i < text.len) {
        if (builtin.is_test) test_line_start_steps += 1;
        if (text[i] == ' ') {
            // A space that wraps before any zero-width character drops them
            // with the run (`skipWrappedSpaceRun`).
            if (next_col > cols) {
                if (!zero_width) return null;
                row_ends = true;
            }
            next_col += 1;
            i += 1;
            blank_seen = true;
            space_seen = true;
        } else if (text[i] == '\t') {
            // A tab moves to its stop and never wraps, so it draws no cell of
            // the line's own and goes with the marks, as a space does. At the
            // row's last column the tabs after it change nothing.
            if (next_col < cols) next_col = display_width.nextTabStopColumn(@intCast(next_col), cols);
            i += 1;
            blank_seen = true;
            if (next_col >= cols and (!builtin.is_test or test_skip_tab_runs)) i = std.mem.findNonePos(u8, text, i, "\t") orelse text.len;
        } else {
            const step = noCellStep(text, i) orelse break;
            i = step.end;
            if (step.marks) {
                zero_width = true;
                if (!space_seen) leading_marks_end = i;
            }
        }
    }
    // A line of only such characters keeps its row, as an empty line does,
    // and so does one where an escape cut short or a control byte comes next.
    if (!zero_width or i == text.len or text[i] < 0x20) return null;
    if (!row_ends) {
        const unit = display_width.displayUnitAt(text, i);
        if (unit.byte_len == 0) return null;
        row_ends = next_col > cols or display_width.shouldWrapAt(@intCast(next_col), too_wide.width(content_cols, unit.cell_width), cols);
    }
    // When the row does not end, the characters after a space join that
    // space, which is the line's own, so only the ones before it go. A tab
    // draws no cell of the line's own, so the ones that only tabs come
    // before go too, with the tabs, as Markdown drops a paragraph's leading
    // blanks.
    if (row_ends and blank_seen) return i;
    return leading_marks_end;
}

/// Cuts `out` back to `end`, the start of the run that ends its row, and
/// moves the source points past it there.
fn cutRowEnd(out: *std.ArrayList(u8), end: usize, source_map: ?*RetentionSourceMap) void {
    out.items.len = end;
    const map = source_map orelse return;
    var index = map.points.items.len;
    while (index > 0) {
        index -= 1;
        const point = &map.points.items[index];
        if (point.rendered <= end) break;
        point.rendered = end;
    }
}

/// The spaces that a run of tabs on the row being written drew in the wrap's
/// output: `count` tabs one after another from `start`, `len` spaces in all,
/// from the source bytes `source_start` to `source_end`. A tab at the row's
/// last column draws none, so it opens no link that is only due: `link` is
/// that link, which the run's spaces take when it draws them again on
/// another row.
const TabSpan = struct { start: usize, len: usize, count: usize, source_start: usize, source_end: usize, link: ?[]const u8 = null };

/// The tab runs of the row being written. A tab's spaces depend on its
/// column, so a reflow that moves them to the next row draws them again
/// from there.
const RowTabs = struct {
    /// The row that `spans` are on, by `RowStarts.count`.
    row: usize = 0,
    spans: std.ArrayList(TabSpan) = .empty,

    fn deinit(self: *RowTabs, alloc: Allocator) void {
        self.spans.deinit(alloc);
    }

    /// Notes `count` tabs from the source byte `source` on row `row`, which
    /// drew `len` spaces from `start` and left `link` due (`TabSpan.link`).
    /// Tabs that follow the last span in the output and in the source join
    /// it. An escape between them that writes nothing, such as a link's
    /// close with no link open, keeps them apart, so that a span's source
    /// bytes are only its tabs.
    fn add(self: *RowTabs, alloc: Allocator, row: usize, start: usize, len: usize, source: usize, count: usize, link: ?[]const u8) !void {
        if (row != self.row) {
            self.spans.clearRetainingCapacity();
            self.row = row;
        }
        if (self.spans.items.len > 0) {
            const last = &self.spans.items[self.spans.items.len - 1];
            if (last.start + last.len == start and last.source_end == source and sameLink(last.link, link)) {
                last.len += len;
                last.count += count;
                last.source_end = source + count;
                return;
            }
        }
        if (builtin.is_test) test_tab_spans += 1;
        try self.spans.append(alloc, .{ .start = start, .len = len, .count = count, .source_start = source, .source_end = source + count, .link = link });
    }

    fn sameLink(a: ?[]const u8, b: ?[]const u8) bool {
        if (a == null or b == null) return a == null and b == null;
        return a.?.ptr == b.?.ptr and a.?.len == b.?.len;
    }

    /// The tab runs on row `row` from the source byte `source` on, such as
    /// the ones after a break's `source_end`. A tab that the break took goes
    /// with it, also one that drew no space, which starts where the break
    /// ends in the output.
    fn after(self: RowTabs, row: usize, source: usize) []const TabSpan {
        if (row != self.row) return &.{};
        var index = self.spans.items.len;
        while (index > 0 and self.spans.items[index - 1].source_start >= source) index -= 1;
        return self.spans.items[index..];
    }
};

/// Draws `out[from..]`, text that a reflow moves, as it goes from column
/// `col` of its new row: each byte as it is, but each run in `tabs` with the
/// spaces that its tabs take from their new column. A run before `from`,
/// among the escapes and marks that lead the text, drew no space, and it
/// draws at `from`. A run that left a link due (`TabSpan.link`) and now
/// draws spaces opens that link before them and closes it after, as on a
/// row that the text starts, where the tab opens the link and the text
/// after it goes on with the links it sets. Appends the text to
/// `dest`, and the bytes that each run now writes to `lens`, when they are
/// given, and returns the column after the text.
fn redrawMovedText(
    alloc: Allocator,
    dest: ?*std.ArrayList(u8),
    lens: ?[]usize,
    out: []const u8,
    from: usize,
    tabs: []const TabSpan,
    col: u16,
    cols: u16,
) !usize {
    var at: usize = col;
    var index = from;
    var tab_index: usize = 0;
    while (true) {
        while (tab_index < tabs.len and tabs[tab_index].start <= index) : (tab_index += 1) {
            const tab = tabs[tab_index];
            const tab_col = at;
            // Past the row's last column the rest of the run draws nothing.
            var steps: usize = 0;
            while (steps < tab.count and at < cols) : (steps += 1) at = display_width.nextTabStopColumn(@intCast(at), cols);
            const spaces = at - tab_col;
            const link = if (spaces > 0) tab.link else null;
            if (dest) |bytes| {
                if (link) |opener| try bytes.appendSlice(alloc, opener);
                try bytes.appendNTimes(alloc, ' ', spaces);
                if (link != null) try bytes.appendSlice(alloc, link_rows.link_close);
            }
            if (lens) |new_lens| new_lens[tab_index] = spaces + if (link) |opener| opener.len + link_rows.link_close.len else 0;
            index = @max(index, tab.start + tab.len);
        }
        if (index >= out.len) return at;
        var end = index + 1;
        if (out[index] == 0x1b) {
            end = @max(display_width.ansiSequenceEnd(out, index), end);
        } else {
            const unit = display_width.displayUnitAt(out, index);
            at += unit.cell_width;
            end = index + @max(unit.byte_len, 1);
        }
        if (dest) |bytes| try bytes.appendSlice(alloc, out[index..end]);
        index = end;
    }
}

/// Where a reflow leaves the row it moved a word to: the column after the
/// word, and whether the word leaves a link open there.
const Reflow = struct { col: u16, link_open: bool };

/// Whether a reflow keeps the zero-width characters among the bytes before
/// the moved text's first cell. The orphan rule's wrap that moves no word
/// and keeps no space drops them: the row starts past the dropped space
/// after them, and they drew on the break's spaces, which the wrap drops,
/// as tmux joins a mark after a control byte to the space before it.
const LeadMarks = enum { keep, drop };

/// Moves the text after `word_break` to a new row, with the tab runs in
/// `tabs`, the moved text's, drawn again from their new column.
fn reflowAtWordBreak(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    word_break: WordBreak,
    tabs: []const TabSpan,
    continuation: ?AssistantContinuation,
    cols: u16,
    base_gutter: u16,
    next_width: u16,
    literal: Literal,
    lead_marks: LeadMarks,
    source_map: ?*RetentionSourceMap,
) !?Reflow {
    const suffix = out.items[word_break.end..];
    const first_width = firstVisibleWidth(suffix) orelse next_width;
    const indent = continuationRowIndent(continuation, cols, base_gutter, first_width);
    if (indent >= cols) return null;
    const suffix_width = try redrawMovedText(alloc, null, null, out.items, word_break.end, tabs, @intCast(indent + 1), cols) - (indent + 1);
    if (suffix_width + next_width > @as(usize, cols) - indent) return null;

    // The moved word takes the link back only when its first cell is in it,
    // and then a close before that cell closes nothing, so it is left out.
    // A tab run that drew no space at the row's end draws spaces from the
    // new row's first column when the row has a column after it, so they
    // are the first cells, and the escapes and marks after the run stay
    // after them, as on a row that the text starts.
    const lead_end = if (tabs.len > 0 and indent + 1 < cols) @min(suffix.len, tabs[0].start -| word_break.end) else suffix.len;
    const lead_len = link_rows.rowFirstCell(suffix, 0, lead_end);
    const lead = suffix[0..lead_len];
    const takes = if (word_break.next_hyperlink) |opener| link_rows.rowTakesLinkBack(opener, lead, suffix_width > 0) else false;
    var held: ?[]const u8 = if (takes) word_break.next_hyperlink else null;

    var replacement: std.ArrayList(u8) = .empty;
    defer replacement.deinit(alloc);
    try closeAssistantRowStyles(alloc, &replacement, word_break.sgr, word_break.hyperlink);
    const col = try openAssistantContinuationRow(
        alloc,
        &replacement,
        word_break.next_sgr,
        held,
        continuation,
        cols,
        base_gutter,
        first_width,
        literal,
    );
    const lead_start = replacement.items.len;
    var lead_without_marks: std.ArrayList(u8) = .empty;
    defer lead_without_marks.deinit(alloc);
    if (lead_marks == .drop) try appendWithoutMarks(alloc, &lead_without_marks, lead);
    try link_rows.appendWithoutLoneLinkCloses(alloc, &replacement, if (lead_marks == .drop) lead_without_marks.items else lead, &held);
    const lead_kept = replacement.items.len - lead_start == lead_len;
    link_rows.updateLink(suffix[lead_len..], &held);
    const link_open = held != null;
    const replaced_end = word_break.end + lead_len;
    const rest_start = replacement.items.len;
    const lens = try alloc.alloc(usize, tabs.len);
    defer alloc.free(lens);
    const end_col = try redrawMovedText(alloc, &replacement, lens, out.items, replaced_end, tabs, col, cols);
    if (source_map) |map| remapMovedSourceMap(map, word_break, tabs, lens, replaced_end, .{ .lead_start = lead_start, .lead_kept = lead_kept, .rest_start = rest_start });
    try out.replaceRange(alloc, word_break.start, out.items.len - word_break.start, replacement.items);
    return .{ .col = @intCast(end_col), .link_open = link_open };
}

/// Appends `bytes` without their zero-width characters: their escapes,
/// control bytes, and cells stay.
fn appendWithoutMarks(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        const step = noCellStep(bytes, i) orelse {
            const len = @max(display_width.displayUnitAt(bytes, i).byte_len, 1);
            try out.appendSlice(alloc, bytes[i .. i + len]);
            i += len;
            continue;
        };
        if (!step.marks) try out.appendSlice(alloc, bytes[step.start..step.end]);
        i = step.end;
    }
}

/// Where a reflow's replacement for the bytes from its break's start puts
/// the moved word's lead and the rest of the moved text, from the
/// replacement's start, and whether the lead kept all its bytes.
const MovedPlaces = struct { lead_start: usize, lead_kept: bool, rest_start: usize };

/// Moves the points of `map` that a reflow at `word_break` replaced, from
/// the break's start to the output's end. The bytes from `replaced_end` on
/// are the moved text, whose tab runs `tabs` now draw `lens` spaces.
fn remapMovedSourceMap(map: *RetentionSourceMap, word_break: WordBreak, tabs: []const TabSpan, lens: []const usize, replaced_end: usize, places: MovedPlaces) void {
    // A point among the moved bytes keeps its place among them: after each
    // tab run, by its source byte, it moves by the change in that run's
    // spaces, and a tab's own point goes to the run's new spaces. A tab that
    // drew no space shares its place with the next byte, so the source byte
    // tells which side of the new spaces a point goes to.
    var added: usize = 0;
    var removed: usize = 0;
    for (tabs, lens) |tab, len| {
        added += len;
        removed += tab.len;
    }
    var tab_index = tabs.len;
    var index = map.points.items.len;
    while (index > 0) {
        index -= 1;
        const point = &map.points.items[index];
        if (point.rendered <= word_break.start) break;
        if (point.rendered < word_break.end) {
            point.rendered = word_break.start;
            continue;
        }
        if (point.rendered < replaced_end) {
            // A point in the word's lead moves with it, to where its kept
            // bytes start when a close is left out.
            point.rendered = word_break.start + places.lead_start + if (places.lead_kept) point.rendered - word_break.end else 0;
            continue;
        }
        while (tab_index > 0 and tabs[tab_index - 1].source_start > point.source) {
            tab_index -= 1;
            added -= lens[tab_index];
            removed -= tabs[tab_index].len;
        }
        // Each form stays above zero only in its own case: a point in a run
        // can sit before old spaces that the run's new ones do not make up
        // for.
        const in_run = tab_index > 0 and point.source < tabs[tab_index - 1].source_end;
        const moved = if (in_run) moved: {
            const tab = tabs[tab_index - 1];
            const len = lens[tab_index - 1];
            break :moved (tab.start -| replaced_end) + (added - len) - (removed - tab.len) + @min(point.rendered -| tab.start, len);
        } else point.rendered - replaced_end + added - removed;
        point.rendered = word_break.start + places.rest_start + moved;
    }
}

fn firstVisibleWidth(text: []const u8) ?u16 {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            if (end <= i) return null;
            i = end;
            continue;
        }
        if (text[i] < 32) return null;
        const unit = display_width.displayUnitAt(text, i);
        if (unit.cell_width > 0) return @intCast(unit.cell_width);
        i += unit.byte_len;
    }
    return null;
}

/// The footnote or definition marker at `start`. A row too narrow for it
/// leaves it out (`infeasibleMarkerEnd`), so it never wraps.
fn leftOutMarker(text: []const u8, start: usize) ?MarkerPrefix {
    if (footnotePrefix(text, start)) |prefix| return prefix;
    if (definitionPrefixEnd(text, start)) |end| return .{ .end = end, .indent = 2 };
    return null;
}

/// Returns the end of a row-leading footnote or definition marker that cannot
/// fit within `cols` together with the next visible rune.
fn infeasibleMarkerEnd(text: []const u8, start: usize, base_gutter: u16, cols: u16) ?usize {
    const marker = leftOutMarker(text, start) orelse return null;
    const next_width = firstVisibleWidth(text[marker.end..]) orelse 1;
    if (@as(usize, base_gutter) + marker.indent + next_width <= cols) return null;
    return marker.end;
}

/// How the orphan rule wrapped at a space that did not fit.
const OrphanWrap = struct {
    /// The column where the new row goes on.
    col: u16,
    moves_word: bool,
    /// The new row keeps the space that did not fit.
    keeps_space: bool,
    /// The source byte the new row starts at when it keeps the space.
    source_end: usize,
    /// The moved word leaves a link open on the new row.
    link_open: bool,
};

/// The orphan rule at a space that does not fit, before `next_word_start` in
/// `text`: when the line's last word would take a row alone, the row's last
/// break (`word_break`) moves down with it, if the moved text, the kept
/// space, and the word fit together. When the run ends the row's last word,
/// the reflow moves no word: it only wraps at the run. Null when the rule
/// does not apply, and the caller wraps at the space.
fn orphanWrapAtSpace(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    word_break: WordBreak,
    tabs: []const TabSpan,
    text: []const u8,
    next_word_start: usize,
    space_width: u16,
    continuation: ?AssistantContinuation,
    cols: u16,
    base_gutter: u16,
    literal: Literal,
    source_map: ?*RetentionSourceMap,
) !?OrphanWrap {
    if (remainingWordWidth(text, next_word_start) == 0 or !isFinalWordOnLine(text, next_word_start)) return null;
    const moves_word = display_width.visibleWidthIgnoringAnsi(out.items[word_break.end..]) > 0;
    // A wrap that keeps no space drops the tabs and marks before the word
    // with the space (`tabAndMarkRunEnd`, as the caller's drop does), so
    // the word starts after them and they take no column. In
    // prose, a wrap that moves no word and no tab keeps no space, and the
    // word's first cell is then the new row's first, so the row's indent
    // and the word's fit are measured on it, not on the tab before it.
    const word_after_drop = tabAndMarkRunEnd(text, next_word_start);
    const drops_space = !moves_word and tabs.len == 0 and literal == .prose;
    const next_width = firstVisibleWidth(text[if (drops_space) word_after_drop else next_word_start..]) orelse space_width;
    const moved = try movedText(alloc, out.items, word_break.end, tabs, continuation, cols, base_gutter, next_width) orelse return null;
    // A tab that drew no space at the row's end draws spaces on the new
    // row, so the row keeps the space after it, as a row that the tab
    // starts does, though no word moves.
    const keeps_space = moves_word or moved.end > moved.start or literal != .prose;
    const word_start = if (keeps_space) next_word_start else word_after_drop;
    if (!wordBreakFits(moved, if (keeps_space) space_width else 0, text, word_start, cols)) return null;
    const reflow = try reflowAtWordBreak(alloc, out, word_break, tabs, continuation, cols, base_gutter, next_width, literal, if (keeps_space) .keep else .drop, source_map) orelse return null;
    return .{ .col = reflow.col, .moves_word = moves_word, .keeps_space = keeps_space, .source_end = word_break.source_end, .link_open = reflow.link_open };
}

/// Where `out[from..]`, the text that a reflow moves, starts and ends on a
/// continuation row, with its tab runs `tabs` drawn again from their new
/// column: the row's first column for text, after the indent that
/// the row draws before its first cell (`continuationRowIndent`),
/// and the column after the moved text. `next_width` is the width of the
/// cell after the moved text, the row's first when the moved text draws
/// none, as the reflow takes it. Null when the row has no column for text.
const MovedText = struct { start: usize, end: usize };

fn movedText(
    alloc: Allocator,
    out: []const u8,
    from: usize,
    tabs: []const TabSpan,
    continuation: ?AssistantContinuation,
    cols: u16,
    base_gutter: u16,
    next_width: usize,
) !?MovedText {
    const first_width: usize = if (firstVisibleWidth(out[from..])) |width| width else next_width;
    const indent = continuationRowIndent(continuation, cols, base_gutter, first_width);
    if (indent >= cols) return null;
    return .{ .start = indent + 1, .end = try redrawMovedText(alloc, null, null, out, from, tabs, @intCast(indent + 1), cols) };
}

/// Whether `gap` columns and then the word at `word_start` fit after `moved`
/// on its row of `cols` columns. The word goes from the column where it
/// lands, so a tab in it takes the columns that the row draws for it
/// (`wordEndColumn`).
fn wordBreakFits(moved: MovedText, gap: usize, text: []const u8, word_start: usize, cols: u16) bool {
    return wordEndColumn(text, word_start, moved.end + gap, cols) <= @as(usize, cols) + 1;
}

/// The column after the word at `start` in `text` when it is drawn from
/// column `col`. A tab in the word goes to the next tab stop, as the wrap
/// draws it, so it can take more than one column, and none past the row's
/// last column.
fn wordEndColumn(text: []const u8, start: usize, col: usize, cols: u16) usize {
    var at = col;
    var i = start;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            if (end <= i) break;
            i = end;
            continue;
        }
        if (text[i] == ' ' or text[i] == '\r' or text[i] == '\n') break;
        if (text[i] == '\t') {
            if (at < cols) at = display_width.nextTabStopColumn(@intCast(at), cols);
            i += 1;
            continue;
        }
        const unit = display_width.displayUnitAt(text, i);
        at += unit.cell_width;
        i += unit.byte_len;
    }
    return at;
}

fn remainingWordWidth(text: []const u8, start: usize) usize {
    var width: usize = 0;
    var i = start;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            if (end <= i) break;
            i = end;
            continue;
        }
        if (text[i] == ' ' or text[i] == '\r' or text[i] == '\n') break;
        const unit = display_width.displayUnitAt(text, i);
        width += unit.cell_width;
        i += unit.byte_len;
    }
    return width;
}

fn isFinalWordOnLine(text: []const u8, start: usize) bool {
    var i = start;
    var passed_current_word = false;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            if (end <= i) return true;
            i = end;
            continue;
        }
        if (text[i] == '\r' or text[i] == '\n') return true;
        // The tabs and zero-width characters among the spaces after the word
        // start no word, as the wrap's scan of a line's end reads them
        // (`scanRestOfLine`), so a line that ends with them ends with the
        // word, as it does with them trimmed. A tab or a mark right after
        // the word is no break, so it stays in the word.
        if (text[i] == ' ' or (passed_current_word and text[i] == '\t')) {
            passed_current_word = true;
            i += 1;
            continue;
        }
        if (passed_current_word) {
            const marks_end = display_width.nonAsciiMarksEnd(text, i);
            if (marks_end == i) return false;
            i = marks_end;
            continue;
        }
        const rune = display_width.decodeNextRune(text, i);
        i += rune.len;
    }
    return true;
}

fn continuationWidth(continuation: AssistantContinuation) usize {
    return switch (continuation) {
        .list_indent, .prose_indent => |indent| indent,
        .blockquote => |blockquote| blockquote.indent + 2 * blockquote.depth + blockquote.list,
    };
}

/// Recognizes MarkdownProcessor's list, definition, and blockquote prefixes, including
/// pacer-inserted dim reassertions between visible marker characters.
fn assistantContinuation(text: []const u8, line_start: usize) ?AssistantContinuation {
    var list_restores: MarkerRestores = .init(text, line_start);
    if (listContinuationIndentWidth(&list_restores, line_start)) |indent| {
        return .{ .list_indent = indent };
    }
    if (definitionPrefixEnd(text, line_start) != null) {
        return .{ .list_indent = 2 };
    }
    if (footnotePrefix(text, line_start)) |prefix| {
        return .{ .list_indent = prefix.indent };
    }
    if (footnoteContinuationIndent(text, line_start)) |indent| {
        return .{ .list_indent = indent };
    }

    var i = line_start;
    while (i < text.len and text[i] == ' ') : (i += 1) {}
    const indent = i - line_start;
    var depth: usize = 0;
    var restores: MarkerRestores = .init(text, line_start);
    while (blockquoteMarkerEnd(&restores, i)) |end| {
        depth += 1;
        i = end;
    }
    // A list item in a quote has its marker after the rails, and the marker
    // is part of the line's prefix, as it is outside a quote.
    if (depth > 0) return .{ .blockquote = .{ .indent = indent, .depth = depth, .list = listContinuationIndentWidth(&restores, i) orelse 0 } };
    return if (proseIndent(text, line_start)) |width| .{ .prose_indent = width } else null;
}

/// Where a line's text starts after the marker that MarkdownProcessor writes
/// at its start, and the columns the marker takes; the line's start when it
/// has none. The marker draws on the line's first row, so the text's first
/// row starts after it. `continuation` is `assistantContinuation`
/// of the same line, which already found the marker.
const LineTextStart = struct { index: usize, width: usize };

fn lineTextStart(text: []const u8, line_start: usize, continuation: ?AssistantContinuation) LineTextStart {
    const no_marker: LineTextStart = .{ .index = line_start, .width = 0 };
    const line_continuation = continuation orelse return no_marker;
    if (line_continuation == .prose_indent) return no_marker;
    const marker_width = continuationWidth(line_continuation);
    // The marker's cells, and the escapes among them, end right after the
    // last of its columns; the zero-width characters after them are text.
    var width: usize = 0;
    var i = line_start;
    while (i < text.len and width < marker_width) {
        if (text[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            if (end <= i) break;
            i = end;
            continue;
        }
        const unit = display_width.displayUnitAt(text, i);
        if (unit.byte_len == 0) break;
        width += unit.cell_width;
        i += unit.byte_len;
    }
    return .{ .index = i, .width = width };
}

fn proseIndent(text: []const u8, line_start: usize) ?usize {
    var i = line_start;
    var width: usize = 0;
    var line_end: ?usize = null;
    while (i < text.len) {
        switch (text[i]) {
            ' ' => {
                width += 1;
                i += 1;
            },
            0x1b => {
                // Bound control parsing to this logical line, including incomplete tails.
                if (line_end == null) {
                    var end = i;
                    while (end < text.len and text[end] != '\r' and text[end] != '\n') : (end += 1) {}
                    line_end = end;
                }
                const sequence_end = display_width.ansiSequenceEnd(text[0..line_end.?], i);
                const seq = text[i..sequence_end];
                if (seq.len < 3) return null;
                const sgr = std.mem.startsWith(u8, seq, "\x1b[") and seq[seq.len - 1] == 'm';
                if (!sgr and link_rows.linkSequence(seq) == null) return null;
                i = sequence_end;
            },
            0...8, 9...13, 14...26, 28...31, 127 => return null,
            else => {
                // A zero-width mark draws no cell, so it ends no indent: the
                // byte after it decides, as it does without the mark.
                const marks_end = display_width.nonAsciiMarksEnd(text, i);
                if (marks_end > i) {
                    i = marks_end;
                    continue;
                }
                return if (width > 0) width else null;
            },
        }
    }
    return null;
}

fn definitionPrefixEnd(text: []const u8, start: usize) ?usize {
    const dim_open = "\x1b[2m";
    const dim_close = "\x1b[22m";

    var i = start;
    if (!std.mem.startsWith(u8, text[i..], dim_open)) return null;
    i += dim_open.len;
    i = skipPacerDimReassertions(text, i);
    if (i >= text.len or text[i] != ' ') return null;
    i += 1;
    i = skipPacerDimReassertions(text, i);
    if (i >= text.len or text[i] != ' ') return null;
    i += 1;
    i = skipPacerDimReassertions(text, i);
    if (!std.mem.startsWith(u8, text[i..], dim_close)) return null;
    return i + dim_close.len;
}

const MarkerPrefix = struct {
    end: usize,
    indent: usize,
};

fn footnotePrefix(text: []const u8, start: usize) ?MarkerPrefix {
    var i = footnoteDimOpenEnd(text, start) orelse return null;
    i = skipPacerDimReassertions(text, i);
    if (i >= text.len or text[i] != '[') return null;
    i += 1;
    i = skipPacerDimReassertions(text, i);

    var digits: usize = 0;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') {
        if (builtin.is_test) test_footnote_digit_steps += 1;
        digits += 1;
        i += 1;
        i = skipPacerDimReassertions(text, i);
    }
    if (digits == 0 or i >= text.len or text[i] != ']') return null;
    i += 1;
    i = skipPacerDimReassertions(text, i);
    if (i >= text.len or text[i] != ' ') return null;
    i += 1;
    const close_end = footnotePrefixBoundaryEnd(text, i) orelse return null;
    return .{ .end = close_end, .indent = digits + 3 };
}

fn footnoteContinuationIndent(text: []const u8, start: usize) ?usize {
    var i = footnoteDimOpenEnd(text, start) orelse return null;

    var indent: usize = 0;
    while (true) {
        i = skipPacerDimReassertions(text, i);
        if (i >= text.len or text[i] != ' ') break;
        indent += 1;
        i += 1;
    }
    if (indent < 4) return null;
    _ = footnotePrefixBoundaryEnd(text, i) orelse return null;
    return indent;
}

fn footnotePrefixBoundaryEnd(text: []const u8, start: usize) ?usize {
    if (dimCloseEnd(text, start)) |end| return end;
    const reassert = "\x1b[0m\x1b[2m";
    if (std.mem.startsWith(u8, text[start..], reassert)) return start + reassert.len;
    return null;
}

fn footnoteDimOpenEnd(text: []const u8, start: usize) ?usize {
    const reset = "\x1b[0m";
    const dim_open = "\x1b[2m";

    var i = start;
    if (std.mem.startsWith(u8, text[i..], reset)) i += reset.len;
    if (!std.mem.startsWith(u8, text[i..], dim_open)) return null;
    while (std.mem.startsWith(u8, text[i..], dim_open)) : (i += dim_open.len) {}
    return i;
}

fn dimCloseEnd(text: []const u8, start: usize) ?usize {
    if (std.mem.startsWith(u8, text[start..], "\x1b[22m")) return start + "\x1b[22m".len;
    if (std.mem.startsWith(u8, text[start..], "\x1b[0m")) return start + "\x1b[0m".len;
    return null;
}

fn blockquoteMarkerEnd(restores: *MarkerRestores, start: usize) ?usize {
    const text = restores.text;
    const vertical_rule = "\xe2\x94\x82";

    const open = markerOpenEnd(text, start, shared_theme.current().quote_open) orelse return null;
    var i = restores.skip(open.end);
    if (!std.mem.startsWith(u8, text[i..], vertical_rule)) return null;
    i += vertical_rule.len;
    i = restores.skip(i);
    if (i >= text.len or text[i] != ' ') return null;
    i += 1;
    return markerCloseEnd(restores, i, open.style);
}

/// Recognizes MarkdownProcessor's list prefix and pacer reassertions.
fn listContinuationIndentWidth(restores: *MarkerRestores, start: usize) ?usize {
    const text = restores.text;
    const bullet = "\xe2\x80\xa2";

    var i = start;
    while (i < text.len and text[i] == ' ') : (i += 1) {}
    const indent = i - start;
    if (taskMarkerWidth(restores, i)) |task_width| return indent + task_width;
    const open = markerOpenEnd(text, i, shared_theme.current().list_marker_open) orelse return null;
    i = restores.skip(open.end);

    if (dimTaskMarkerWidth(restores, i)) |task_width| return indent + task_width;

    if (std.mem.startsWith(u8, text[i..], bullet)) {
        i += bullet.len;
        i = restores.skip(i);
        if (i >= text.len or text[i] != ' ') return null;
        i += 1;
        _ = markerCloseEnd(restores, i, open.style) orelse return null;
        return indent + 2;
    }

    var marker_width: usize = 0;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') {
        i += 1;
        marker_width += 1;
        i = restores.skip(i);
    }
    if (marker_width == 0 or i >= text.len or (text[i] != '.' and text[i] != ')')) return null;
    i += 1;
    marker_width += 1;
    i = markerCloseEnd(restores, i, open.style) orelse return null;
    if (i >= text.len or text[i] != ' ') return null;
    i += 1;

    if (taskMarkerWidth(restores, i)) |task_width| return indent + marker_width + 1 + task_width;

    return indent + marker_width + 1;
}

fn dimTaskMarkerWidth(restores: *MarkerRestores, start: usize) ?usize {
    const text = restores.text;
    const pending = "\xe2\x98\x90";

    var i = restores.skip(start);
    if (!std.mem.startsWith(u8, text[i..], pending)) return null;
    i += pending.len;

    // The box's separator comes before its close, and a box with none ends
    // its line (`block_render.zig` `writeTaskListMarker`), so a space after
    // the pacer's restores is the separator.
    var width: usize = 1;
    const after_box = restores.skip(i);
    if (after_box < text.len and text[after_box] == ' ') {
        i = after_box + 1;
        width += 1;
    }
    _ = markerCloseEnd(restores, i, dim_marker) orelse return null;
    return width;
}

fn taskMarkerWidth(restores: *MarkerRestores, start: usize) ?usize {
    const text = restores.text;
    const dim_open = "\x1b[2m";
    // Recognize both builtin variants plus whatever the active theme set, so
    // completed markers keep measuring correctly under custom themes.
    const completed_opens = [_][]const u8{ shared_theme.fx_dark.task_completed_open, shared_theme.fx_light.task_completed_open, shared_theme.current().task_completed_open };
    const completed = "\xe2\x9c\x93";

    if (std.mem.startsWith(u8, text[start..], dim_open)) {
        return dimTaskMarkerWidth(restores, start + dim_open.len);
    }

    const open = for (completed_opens) |open| {
        if (std.mem.startsWith(u8, text[start..], open)) break open;
    } else return null;
    var i = restores.skip(start + open.len);
    if (!std.mem.startsWith(u8, text[i..], completed)) return null;
    i += completed.len;
    // The open's close, with every SGR it needs (`ansi.zig` `applyTheme`),
    // and then the box's separator (`block_render.zig` `writeTaskListMarker`).
    i = markerCloseEnd(restores, i, .{ .open = open, .close = shared_theme.closingFor(open) }) orelse return null;
    i = restores.skip(i);
    return if (i < text.len and text[i] == ' ') 2 else 1;
}

fn skipPacerDimReassertions(text: []const u8, start: usize) usize {
    const reassert = "\x1b[0m\x1b[2m";
    var i = start;
    while (std.mem.startsWith(u8, text[i..], reassert)) : (i += reassert.len) {}
    return i;
}

/// A marker's open, and the close that ends it.
const MarkerStyle = struct { open: []const u8, close: []const u8 };

/// The end of a list or quote marker's open, and its style.
const MarkerOpen = struct { end: usize, style: MarkerStyle };

/// The list or quote marker's open at `start`: dim, as the builtin themes
/// draw it, or `themed`, the theme's color for the marker, which closes
/// with every SGR it needs (`shared_theme.closingFor`), as
/// `block_render.zig` `writeListLine` and `writeBlockquoteLine` write it.
fn markerOpenEnd(text: []const u8, start: usize, themed: []const u8) ?MarkerOpen {
    const dim_open = dim_marker.open;
    if (std.mem.startsWith(u8, text[start..], dim_open)) return .{ .end = start + dim_open.len, .style = dim_marker };
    if (themed.len != 0 and std.mem.startsWith(u8, text[start..], themed)) return .{ .end = start + themed.len, .style = .{ .open = themed, .close = shared_theme.closingFor(themed) } };
    return null;
}

/// The builtin themes' marker style.
const dim_marker: MarkerStyle = .{ .open = "\x1b[2m", .close = "\x1b[22m" };

/// The end of the close of `style`, a marker's (`markerOpenEnd`), at
/// `start`. The pacer's restores can come before it and, since a theme's
/// close can be several SGRs, between them. An unread restore,
/// as after a log that passed its limit, runs on into the rest of the
/// close (`unreadRestoreClose`), also between two SGRs of the close and
/// when more ticks end in it.
fn markerCloseEnd(restores: *MarkerRestores, start: usize, style: MarkerStyle) ?usize {
    const text = restores.text;
    var i = start;
    var rest = style.close;
    while (true) {
        i = restores.skipExact(i);
        if (std.mem.startsWith(u8, text[i..], MarkerRestores.reset)) {
            const read = unreadRestoreClose(text, i, style, rest) orelse return null;
            if (read.rest.len == 0) return read.end;
            i = read.end;
            rest = read.rest;
            continue;
        }
        const escape_len = sgrEnd(rest, 0) orelse return null;
        if (!std.mem.startsWith(u8, text[i..], rest[0..escape_len])) return null;
        i += escape_len;
        rest = rest[escape_len..];
        if (rest.len == 0) return i;
    }
}

/// Reads the pacer's restores in the markers at a line's start. A tick
/// that ends inside a marker makes the next one start with a reset and
/// every SGR the shown text drew since its last reset (`pacer.zig`
/// `RestoreLog`), which for a themed marker are its color and attributes
/// rather than dim. The log forgets a line that ends with no style on, as
/// MarkdownProcessor's lines do, so a restore in a marker is exactly a
/// reset and the SGRs of the marker's line before it, from the line's
/// last reset. A restore that is not, as one after a log that passed its
/// limit, is unread: its run of SGRs after the reset is skipped
/// (`skipUnreadRestore`).
const MarkerRestores = struct {
    const reset = "\x1b[0m";

    text: []const u8,
    line_start: usize,
    /// Where the SGRs the pacer's log holds start: the line's start or
    /// its last reset before `read`.
    log_start: usize,
    /// How far the line was read for `log_start`.
    read: usize,

    fn init(text: []const u8, line_start: usize) MarkerRestores {
        return .{ .text = text, .line_start = line_start, .log_start = line_start, .read = line_start };
    }

    /// Skips the pacer's restores at `start`, exact or unread.
    fn skip(self: *MarkerRestores, start: usize) usize {
        var i = start;
        while (true) {
            i = self.skipExact(i);
            if (!std.mem.startsWith(u8, self.text[i..], reset)) return i;
            i = skipUnreadRestore(self.text, i);
        }
    }

    /// Skips the pacer's exact restores at `start`.
    fn skipExact(self: *MarkerRestores, start: usize) usize {
        var i = start;
        while (self.exactEnd(i)) |end| i = end;
        return i;
    }

    /// The end of the restore at `at` when it is exactly a reset and the
    /// SGRs the pacer's log holds there; null otherwise. A log that held
    /// nothing writes no restore, and one past its limit collapses to its
    /// state (`RestoreLog.collapse`), which the wrap leaves unread.
    fn exactEnd(self: *MarkerRestores, at: usize) ?usize {
        if (!std.mem.startsWith(u8, self.text[at..], reset)) return null;
        self.readTo(at);
        const before = self.text[0..at];
        var end = at + reset.len;
        var logged: usize = 0;
        var index = self.log_start;
        while (nextSgr(before, index)) |sgr| : (index = sgr.end) {
            const escape = before[sgr.start..sgr.end];
            logged += escape.len;
            if (logged > assistant_pacer.max_restore_bytes) return null;
            if (!std.mem.startsWith(u8, self.text[end..], escape)) return null;
            end += escape.len;
        }
        return if (logged == 0) null else end;
    }

    /// Moves `log_start` to where the pacer's log begins at `at`: after the
    /// line's last reset before it, or at that reset when it sets a style
    /// too, as `RestoreLog.noteEscape` keeps it.
    fn readTo(self: *MarkerRestores, at: usize) void {
        if (at < self.read) {
            self.log_start = self.line_start;
            self.read = self.line_start;
        }
        var index = self.read;
        while (nextSgr(self.text[0..at], index)) |sgr| : (index = sgr.end) {
            switch (theme_retint.resetOf(self.text[sgr.start..sgr.end])) {
                .none => {},
                .reset_only => self.log_start = sgr.end,
                .reset_then_sets => self.log_start = sgr.start,
            }
        }
        self.read = at;
    }
};

/// Skips one restore the wrap cannot read exactly: its reset and the SGRs
/// after it up to the next reset or a character. A marker's close after it
/// is in that run (`unreadRestoreClose`).
fn skipUnreadRestore(text: []const u8, start: usize) usize {
    var i = start + MarkerRestores.reset.len;
    while (!std.mem.startsWith(u8, text[i..], MarkerRestores.reset)) i = sgrEnd(text, i) orelse break;
    return i;
}

/// What `unreadRestoreClose` read: where it stopped, and the part of the
/// close still to come there, empty when the close ended.
const ClosePart = struct { end: usize, rest: []const u8 };

/// Reads the close of `style` past the unread restore at `start`, before
/// which the close drew all but `rest`. The restore is a reset and SGRs
/// that leave on what the marker's open turned on and the close did not
/// yet turn off, the state at the tick's end, and the next tick starts
/// with the rest of the close (`pacer.zig` `RestoreLog`). When another
/// restore follows before a character, that tick also ended in the close
/// or after it: the part of `rest` it drew ends the run, and the rest of
/// it comes after that restore. Else the close is the run's last whole
/// `rest`, since the marker's writer puts only the next marker's open
/// between the close and a character (`block_render.zig` `writeListLine`,
/// `writeTaskListMarker`). Null when the SGRs before it would not leave
/// the marker's style on, as in a run that is no marker's, such as a dim
/// heading's `ESC[2m` after rails' closes.
fn unreadRestoreClose(text: []const u8, start: usize, style: MarkerStyle, rest: []const u8) ?ClosePart {
    const run_start = start + MarkerRestores.reset.len;
    const run_end = skipUnreadRestore(text, start);
    const run = text[run_start..run_end];
    if (std.mem.startsWith(u8, text[run_end..], MarkerRestores.reset)) {
        var drawn: ?usize = null;
        var len: usize = 0;
        while (sgrEnd(rest, len)) |end| : (len = end) {
            if (end <= run.len and std.mem.endsWith(u8, run, rest[0..end])) drawn = end;
        }
        if (drawn) |end| return .{ .end = run_end, .rest = rest[end..] };
    }
    var close_start: ?usize = null;
    var i: usize = 0;
    while (i < run.len) {
        if (std.mem.startsWith(u8, run[i..], rest)) {
            close_start = i;
            i += rest.len;
            continue;
        }
        i = @max(display_width.ansiSequenceEnd(run, i), i + 1);
    }
    const at = close_start orelse return null;
    var marker_on: assistant_pacer.SgrState = .{};
    applySgrs(&marker_on, style.open);
    applySgrs(&marker_on, style.close[0 .. style.close.len - rest.len]);
    var restored: assistant_pacer.SgrState = .{};
    applySgrs(&restored, run[0..at]);
    if (!restored.holds(marker_on)) return null;
    return .{ .end = run_start + at + rest.len, .rest = "" };
}

fn applySgrs(state: *assistant_pacer.SgrState, bytes: []const u8) void {
    var index: usize = 0;
    while (nextSgr(bytes, index)) |sgr| : (index = sgr.end) state.apply(bytes[sgr.start..sgr.end]);
}

const SgrSpan = struct { start: usize, end: usize };

/// The first SGR in `text` at or after `index`.
fn nextSgr(text: []const u8, index: usize) ?SgrSpan {
    var i = index;
    while (std.mem.findScalarPos(u8, text, i, 0x1b)) |escape| {
        if (sgrEnd(text, escape)) |end| return .{ .start = escape, .end = end };
        i = @max(display_width.ansiSequenceEnd(text, escape), escape + 1);
    }
    return null;
}

/// The end of an SGR at `start`, one that turns styles on or off.
fn sgrEnd(text: []const u8, start: usize) ?usize {
    if (!std.mem.startsWith(u8, text[start..], "\x1b[")) return null;
    var i = start + 2;
    while (i < text.len and (std.ascii.isDigit(text[i]) or text[i] == ';' or text[i] == ':')) : (i += 1) {}
    if (i >= text.len or text[i] != 'm') return null;
    return i + 1;
}

test "wrapAssistantText preserves explicit paragraph indentation" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "1. Heading\n   alpha beta gamma delta\n\n  alpha beta gamma delta\nalpha beta gamma delta", 16, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "1. Heading\n   alpha beta\n   gamma delta\n\n  alpha beta\n  gamma delta\nalpha beta\ngamma delta",
        out,
    );
}

test "wrapAssistantText preserves paced paragraph indentation and links" {
    const alloc = std.testing.allocator;
    const prefix = "\x1b[1m \x1b[0m\x1b[1m  ";
    const link = "\x1b]8;;https://example.com\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const out = try wrapAssistantTextWithBaseGutter(alloc, prefix ++ link ++ "alpha beta gamma delta" ++ close ++ "\x1b[0m", 16, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(prefix ++ link ++ "alpha beta\x1b[0m" ++ close ++ "\n   \x1b[1m" ++ link ++ "gamma delta" ++ close ++ "\x1b[0m", out);
}

test "paragraph indentation ignores blank incomplete and non-prose prefixes" {
    for ([_][]const u8{ "   ", "   \nnext", "   \rnext", "  \ttext", "  \x1b[", "  \x1b[\ntext", "  \x1b]8;;unfinished", "  \x1b[Atext" }) |text| {
        try std.testing.expectEqual(@as(?usize, null), proseIndent(text, 0));
    }
    try std.testing.expectEqual(@as(?usize, 3), proseIndent("\x1b[2m \x1b[0m  text", 0));
    try std.testing.expectEqual(@as(?usize, 2), proseIndent(" \x1b]8;;https://example.com\x07 text", 0));
}

test "a mark among a line's leading blanks does not change its prose indent" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, indent: ?usize };
    for ([_]Case{
        .{ .text = "  \u{301}\tab cd ef gh", .cols = 6, .indent = null },
        .{ .text = "\u{301} ab cd\tef gh", .cols = 10, .indent = 1 },
        .{ .text = "  \u{301} ab cd\tef gh", .cols = 10, .indent = 3 },
        .{ .text = "  \x1b[31m\u{302}\x1b[39m a\u{6f22}x", .cols = 6, .indent = 3 },
        .{ .text = "\u{301}\u{302} ab cd ef gh", .cols = 7, .indent = 1 },
        // A space inside a link's opener is no blank of the line: the drop
        // of the marks and the opener between them leaves the indent.
        .{ .text = "\u{301}\x1b]8;id=a b;https://a.example\x1b\\\u{302}  ab cd ef gh\x1b]8;;\x1b\\", .cols = 8, .indent = 2 },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        try std.testing.expectEqual(case.indent, proseIndent(case.text, 0));
        const markless = try std.mem.replaceOwned(u8, alloc, case.text, "\u{301}", "");
        defer alloc.free(markless);
        const plain = try std.mem.replaceOwned(u8, alloc, markless, "\u{302}", "");
        defer alloc.free(plain);
        const want = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, plain, case.cols, null, .closed)).bytes;
        defer alloc.free(want);
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, .closed)).bytes;
        defer alloc.free(wrapped);
        // The rows are the rows of the text without the marks, with the
        // marks that stay on a space of the line's own.
        const drawn = try std.mem.replaceOwned(u8, alloc, wrapped, "\u{301}", "");
        defer alloc.free(drawn);
        const drawn_plain = try std.mem.replaceOwned(u8, alloc, drawn, "\u{302}", "");
        defer alloc.free(drawn_plain);
        try std.testing.expectEqualStrings(want, drawn_plain);
    }
}

test "a line whose prose indent does not fit moves its words as a row with no indent does" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, want: []const u8 };
    const blank_row = "        ";
    for ([_]Case{
        // The reflow at a break.
        .{ .text = "       \u{6f22}x def klm nop", .want = blank_row ++ "\n  \u{6f22}x\n  def\n  klm\n  nop" },
        // The orphan rule's checks, at a space and in a word.
        .{ .text = "       aa bbb c", .want = blank_row ++ "\n  aa\n  bbb c" },
        .{ .text = "       a b c dd", .want = blank_row ++ "\n  a b\n  c dd" },
    }) |case| {
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(case.text)});
        const out = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, 8, null, .closed)).bytes;
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
    // With a mark among the blanks, they make no row and take no indent, and
    // the rows break the same way.
    const marked = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "      \u{301} \u{6f22}x def klm nop", 8, null, .closed)).bytes;
    defer alloc.free(marked);
    try std.testing.expectEqualStrings("  \u{6f22}x\n  def\n  klm\n  nop", marked);
}

test "a row that a wrapped space opens draws its indent only when its word's first cell fits after it" {
    const alloc = std.testing.allocator;
    const bullet = "\x1b[2m\u{2022} \x1b[22m";
    const rail = "\x1b[2m\u{2502} \x1b[22m";
    const Case = struct { text: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .text = bullet ++ "  \u{65e5} b", .want = "  " ++ bullet ++ " \n  \u{65e5}\n    b" },
        .{ .text = bullet ++ "  \u{302}\u{65e5}", .want = "  " ++ bullet ++ "\n  \u{65e5}" },
        .{ .text = rail ++ "  \u{65e5}", .want = "  " ++ rail ++ "\n  \u{65e5}" },
    }) |case| {
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(case.text)});
        const closed = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, 5, null, .closed)).bytes;
        defer alloc.free(closed);
        try std.testing.expectEqualStrings(case.want, closed);
        try expectOpenDrawsClosedRows(alloc, case.text, 5, closed);
    }
}

test "a row with one column for text drops the marks of a character it draws as ?" {
    const alloc = std.testing.allocator;
    for ([_]usize{ 1, 30 }) |mark_count| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try text.appendSlice(alloc, "\u{65e5}");
        for (0..mark_count) |_| try text.appendSlice(alloc, "\u{301}");
        // A character that fits keeps its mark.
        try text.appendSlice(alloc, "e\u{301}");

        for ([_]enum { prose, command, tool }{ .prose, .command, .tool }) |writer| {
            const out = switch (writer) {
                .prose => (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 1, null, .closed)).bytes,
                .command => try wrapLiteralCommandOutputRows(alloc, text.items, 1, null),
                .tool => try wrapLiteralToolOutputInterruptible(alloc, text.items, 1, null),
            };
            defer alloc.free(out);
            try std.testing.expect(std.mem.find(u8, out, "?") != null);
            try std.testing.expect(std.mem.find(u8, out, "\u{65e5}") == null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\u{301}"));
            try std.testing.expect(std.mem.find(u8, out, "e\u{301}") != null);
        }

        // With two columns for text the character fits, with all its marks.
        const fits = try wrapLiteralCommandOutputRows(alloc, text.items, 2, null);
        defer alloc.free(fits);
        try std.testing.expectEqual(mark_count + 1, std.mem.count(u8, fits, "\u{301}"));
    }
}

test "a row with one column for text drops a mark after a tab with the character it draws as ?" {
    const alloc = std.testing.allocator;
    const text = "\u{65e5}\t\u{301}\t\t\u{302}e\u{301}\n\u{65e5}\tx";
    for ([_]enum { prose, command, tool }{ .prose, .command, .tool }) |writer| {
        errdefer std.debug.print("writer {t}\n", .{writer});
        const out = switch (writer) {
            .prose => (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, 1, null, .closed)).bytes,
            .command => try wrapLiteralCommandOutputRows(alloc, text, 1, null),
            .tool => try wrapLiteralToolOutputInterruptible(alloc, text, 1, null),
        };
        defer alloc.free(out);
        errdefer std.debug.print("out {f}\n", .{std.zig.fmtString(out)});
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "?"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\u{301}"));
        try std.testing.expect(std.mem.find(u8, out, "\u{302}") == null);
        try std.testing.expect(std.mem.find(u8, out, "e\u{301}") != null);
        try std.testing.expect(std.mem.find(u8, out, "x") != null);
    }

    // With two columns for text the character fits, and the marks after its
    // tab join it, as the terminal joins them.
    const fits = try wrapLiteralCommandOutputRows(alloc, text, 2, null);
    defer alloc.free(fits);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, fits, "\u{301}"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, fits, "\u{302}"));
}

test "a row with one column for text reads a long run of tab-separated marks in linear time" {
    const alloc = std.testing.allocator;
    const Writer = enum { command_prefix, command, tool, prose };
    for (std.enums.values(Writer)) |writer| {
        var reads: [2]usize = undefined;
        for ([_]usize{ 2048, 4096 }, 0..) |pairs, index| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(alloc);
            try text.appendSlice(alloc, "\u{65e5}");
            for (0..pairs) |_| try text.appendSlice(alloc, "\t\u{301}");
            try text.append(alloc, 'x');
            const before = display_width.unitReadsForTest();
            switch (writer) {
                .command_prefix => {
                    const prefix = try wrapLiteralCommandOutputPrefix(alloc, text.items, 1, 8);
                    alloc.free(prefix.bytes);
                },
                .command => alloc.free(try wrapLiteralCommandOutputRows(alloc, text.items, 1, null)),
                .tool => alloc.free(try wrapLiteralToolOutputInterruptible(alloc, text.items, 1, null)),
                .prose => alloc.free((try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 1, null, .closed)).bytes),
            }
            reads[index] = display_width.unitReadsForTest() - before;
        }
        errdefer std.debug.print("{t}: {d} reads for 2048 pairs, {d} for 4096\n", .{ writer, reads[0], reads[1] });
        try std.testing.expect(reads[1] <= 2 * reads[0] + 64);
    }
}

// The rule takes every character wider than the row, not only the one case
// that a 2-column limit leaves, a 2-column character in one column, so no
// wider character draws past a row of two columns.
test "a row draws as ? each character wider than its columns for text" {
    for (0..5) |content_cols| for (0..display_width.max_cell_width + 3) |cell_width| {
        errdefer std.debug.print("{d} columns, a character {d} wide\n", .{ content_cols, cell_width });
        try std.testing.expectEqual(content_cols > 0 and cell_width > content_cols, drawsAsQuestionMark(@intCast(content_cols), cell_width));
    };
}

test "wrapAssistantText explicit indentation respects narrow widths and wide units" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "   abcdef", 3, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("   \nabc\ndef", out);
    const wide = try wrapAssistantTextWithBaseGutter(alloc, "  界界界", 4, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(wide);
    try std.testing.expectEqualStrings("  界\n  界\n  界", wide);
}

test "paragraph indentation preserves finalized source boundaries" {
    const alloc = std.testing.allocator;
    const text = "   alpha beta gamma delta\n  unfinished";
    const partial = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, 18, null, .closed);
    defer alloc.free(partial.bytes);
    const finished = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text ++ "\n", 18, null, .closed);
    defer alloc.free(finished.bytes);
    try std.testing.expectEqualStrings("     alpha beta\n     gamma delta\n", partial.bytes[0..partial.finalized_prefix_bytes]);
    try std.testing.expectEqualStrings(partial.bytes, finished.bytes[0 .. finished.bytes.len - 1]);
    try std.testing.expectEqual(finished.bytes.len, finished.finalized_prefix_bytes);
}

fn expectOpenWrap(text: []const u8, cols: u16, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    const wrapped = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .open);
    defer alloc.free(wrapped.bytes);
    try std.testing.expectEqualStrings(expected, wrapped.bytes);
}

test "an open last line holds the words that a later word could still move" {
    // `gamma` shares its row with `beta`: a long next word that ends the line
    // would take it down. `beta` waits too, since `gamma` can still grow onto
    // the next row.
    try expectOpenWrap("alpha beta gamma", 20, "  alpha");
    // `delta` starts a row: if the line ends there, `gamma` goes down to it.
    try expectOpenWrap("alpha beta gamma delta", 20, "  alpha beta");
    // A word alone on its row stays, as does a line's only word.
    try expectOpenWrap("alpha beta gamma delta epsilon", 20, "  alpha beta gamma\n  delta");
    try expectOpenWrap("alpha", 20, "  alpha");
    // Finished lines keep the orphan rule; only the open last line holds words.
    try expectOpenWrap("alpha beta gamma delta\nalpha beta", 20, "  alpha beta\n  gamma delta\n  alpha");
}

test "an open last line closes the styles of the words it holds" {
    try expectOpenWrap("\x1b[1malpha beta\x1b[22m", 20, "  \x1b[1malpha\x1b[0m");
    const link = "\x1b]8;;https://fx.sh\x1b\\";
    try expectOpenWrap(link ++ "alpha beta" ++ "\x1b]8;;\x1b\\", 20, "  " ++ link ++ "alpha\x1b]8;;\x1b\\");
}

test "the held words of an open line are the ones the closed line moves" {
    const alloc = std.testing.allocator;
    const line = "aa bbb c dddd ee f gggg hhh i jjjjj kk l mmm nnnnnn o pp";
    for (8..40) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        var end: usize = 1;
        while (end <= line.len) : (end += 1) {
            const open = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, line[0..end], cols, null, .open);
            defer alloc.free(open.bytes);
            // The line can end at any later byte.
            for (end..line.len + 1) |final_end| {
                const final = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, line[0..final_end], cols, null, .closed);
                defer alloc.free(final.bytes);
                var shown_rows = std.mem.splitScalar(u8, open.bytes, '\n');
                var final_rows = std.mem.splitScalar(u8, final.bytes, '\n');
                while (shown_rows.next()) |shown| {
                    const final_row = final_rows.next() orelse "";
                    try std.testing.expect(std.mem.startsWith(u8, final_row, std.mem.trimEnd(u8, shown, " ")));
                }
            }
        }
    }
}

test "a live last line keeps already-placed words stable while streaming without holding back tokens" {
    const alloc = std.testing.allocator;

    // 1. Streaming tiny-chunk prose at 80 cols: "bursts" stays on row 1 across every chunk.
    const prefix = "[T002] Tiny-chunk paragraph two after pause: testing whether paused bursts ";
    const streaming_steps = [_][]const u8{
        prefix,
        prefix ++ "c",
        prefix ++ "cre",
        prefix ++ "creat",
        prefix ++ "create",
        prefix ++ "create ",
        prefix ++ "create ph",
        prefix ++ "create phantom gaps.",
    };
    const row1 = "  [T002] Tiny-chunk paragraph two after pause: testing whether paused bursts";
    for (streaming_steps) |step| {
        const live = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, step, 80, null, .live);
        defer alloc.free(live.bytes);
        var rows = std.mem.splitScalar(u8, live.bytes, '\n');
        const first = rows.next().?;
        try std.testing.expect(std.mem.startsWith(u8, first, row1));
    }
    // Once a second word sits on row 2, `.live` and `.closed` produce the exact same layout.
    const live_final = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, prefix ++ "create phantom gaps.", 80, null, .live);
    defer alloc.free(live_final.bytes);
    const closed_final = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, prefix ++ "create phantom gaps.", 80, null, .closed);
    defer alloc.free(closed_final.bytes);
    try std.testing.expectEqualStrings(closed_final.bytes, live_final.bytes);

    // 2. Finished lines before '\n' keep `.closed` orphan avoidance; once '\n' arrives,
    //    `.live` equals `.closed` byte-for-byte (final wrapping unchanged).
    const multi = "alpha beta gamma delta\nalpha beta gamma delta";
    const multi_live = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, multi, 20, null, .live);
    defer alloc.free(multi_live.bytes);
    try std.testing.expectEqualStrings("  alpha beta\n  gamma delta\n  alpha beta gamma\n  delta", multi_live.bytes);
    const multi_done_live = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, multi ++ "\n", 20, null, .live);
    defer alloc.free(multi_done_live.bytes);
    const multi_done_closed = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, multi ++ "\n", 20, null, .closed);
    defer alloc.free(multi_done_closed.bytes);
    try std.testing.expectEqualStrings(multi_done_closed.bytes, multi_done_live.bytes);

    // 3. Exhaustive monotonic prefix stability across narrow widths, 48, 80, prose,
    //    CJK, long words, and tabs: rows above the last are byte-for-byte frozen,
    //    and completed words on the last row never jump to another row.
    const corpora = [_][]const u8{
        "aa bbb c dddd ee f gggg hhh i jjjjj kk l mmm nnnnnn o pp",
        "alpha supercalifragilisticexpialidocious beta gamma delta epsilon",
        "hello world 漢字詞語 日本語テスト alpha beta 漢字 extra words",
        "narrow\tcols test with\ttabs and trailing words here",
    };
    const widths = [_]u16{ 4, 8, 12, 16, 20, 48, 80 };
    for (corpora) |line| {
        for (widths) |cols| {
            var prev_bytes: ?[]u8 = null;
            defer if (prev_bytes) |b| alloc.free(b);

            var end: usize = 0;
            while (end < line.len) {
                const cp_len = std.unicode.utf8ByteSequenceLength(line[end]) catch 1;
                end = @min(line.len, end + cp_len);
                const cur = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, line[0..end], cols, null, .live);
                errdefer alloc.free(cur.bytes);

                // Bulk printable-ASCII fast path must match per-unit path identically on `.live`.
                {
                    const saved_bulk = test_ascii_bulk_wrap;
                    test_ascii_bulk_wrap = false;
                    defer test_ascii_bulk_wrap = saved_bulk;
                    const slow = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, line[0..end], cols, null, .live);
                    defer alloc.free(slow.bytes);
                    try std.testing.expectEqualStrings(slow.bytes, cur.bytes);
                }

                if (prev_bytes) |prev| {
                    var prev_rows = std.mem.splitScalar(u8, prev, '\n');
                    var cur_rows = std.mem.splitScalar(u8, cur.bytes, '\n');
                    while (prev_rows.next()) |prow| {
                        const crow = cur_rows.next() orelse return error.TestRowDisappeared;
                        if (prev_rows.peek() != null) {
                            // Every row already above the last row is completely frozen.
                            try std.testing.expectEqualStrings(prow, crow);
                        } else if (std.mem.findScalarLast(u8, std.mem.trimEnd(u8, prow, " "), ' ')) |last_sp| {
                            // Every completed word on the current row stays on this row.
                            const committed_prefix = prow[0..last_sp];
                            if (std.mem.trimStart(u8, committed_prefix, " ").len > 0) {
                                try std.testing.expect(std.mem.startsWith(u8, crow, committed_prefix));
                            }
                        }
                    }
                    alloc.free(prev);
                }
                prev_bytes = cur.bytes;
            }
        }
    }

    // 4. Bulk printable-ASCII fast path stays active on `.live`.
    var long_line: std.ArrayList(u8) = .empty;
    defer long_line.deinit(alloc);
    for (0..80) |_| try long_line.appendSlice(alloc, "streaming prose words stay fast ");
    const closed_before = test_wrap_steps;
    const closed_long = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, long_line.items, 80, null, .closed);
    defer alloc.free(closed_long.bytes);
    const closed_steps = test_wrap_steps - closed_before;

    const live_before = test_wrap_steps;
    const live_long = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, long_line.items, 80, null, .live);
    defer alloc.free(live_long.bytes);
    const live_steps = test_wrap_steps - live_before;
    // Both `.live` and `.closed` take the bulk ASCII fast path (far fewer steps than byte length).
    try std.testing.expect(live_steps < long_line.items.len / 4);
    try std.testing.expect(live_steps <= closed_steps + 4);
}

test "wrapAssistantText wraps plain ascii at cols" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "abcdefghij", 5, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("abcde\nfghij", out);
}

test "wrapAssistantText keeps paragraph words together and avoids a final orphan" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "alpha beta gamma delta", 16, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("alpha beta\ngamma delta", out);
}

test "wrapAssistantText avoids an orphan after a fitting separator" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "aaaa bbbb cccc dddd", 16, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("aaaa bbbb\ncccc dddd", out);
}

test "wrapAssistantText keeps word-aware list continuations aligned" {
    const alloc = std.testing.allocator;
    const input = "\x1b[2m\xe2\x80\xa2 \x1b[22malpha beta gamma delta";
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 18, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x80\xa2 \x1b[22malpha beta\n  gamma delta",
        out,
    );
}

test "wrapAssistantText repeats every styled nested blockquote rule on word-aware continuations" {
    const alloc = std.testing.allocator;
    const input = "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[1malpha beta gamma delta\x1b[22m";
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 18, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[1malpha beta\x1b[0m\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[1mgamma delta\x1b[22m",
        out,
    );
}

test "wrapAssistantText repeats paced nested blockquote rules" {
    const alloc = std.testing.allocator;
    const paced_rule = "\x1b[2m\xe2\x94\x82\x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22m";
    const input = paced_rule ++ paced_rule ++ "abcdefghijkl";
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 9, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        paced_rule ++ paced_rule ++ "abcde\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22mfghij\n" ++
            "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22mkl",
        out,
    );
}

test "wrapAssistantText keeps a list item's marker in a quote on its first row and its rows under its text" {
    const alloc = std.testing.allocator;
    const rail = "\x1b[2m\xe2\x94\x82 \x1b[22m";
    const bullet = "\x1b[2m\xe2\x80\xa2 \x1b[22m";
    const Case = struct { text: []const u8, cols: u16, want: []const u8 };
    for ([_]Case{
        .{ .text = rail ++ bullet ++ "alpha beta gamma", .cols = 14, .want = rail ++ bullet ++ "alpha\n" ++ rail ++ "  beta gamma" },
        .{ .text = rail ++ bullet ++ "alphabetagamma", .cols = 7, .want = rail ++ bullet ++ "alp\n" ++ rail ++ "  hab\n" ++ rail ++ "  eta\n" ++ rail ++ "  gam\n" ++ rail ++ "  ma" },
        // Each line finds its own marker, so the space inside a later
        // line's marker is no break either, and the marker is no word
        // before `alpha`.
        .{ .text = "a\n\x1b[2m12.\x1b[22m \x1b[2m\xe2\x98\x90 \x1b[22malpha beta gamma", .cols = 20, .want = "a\n\x1b[2m12.\x1b[22m \x1b[2m\xe2\x98\x90 \x1b[22malpha beta\n      gamma" },
        // A nested list's item in a quote: its indent is the marker's too.
        .{ .text = rail ++ "  " ++ bullet ++ "alpha beta gamma", .cols = 16, .want = rail ++ "  " ++ bullet ++ "alpha\n" ++ rail ++ "    beta gamma" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        const out = try wrapAssistantTextWithBaseGutter(alloc, case.text, case.cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
}

// From #6019's deep review (FXC-4308): MarkdownProcessor wrote a list item's
// indent tabs as they were, and the wrap reads a list marker after spaces
// only, so `> \t- …` went on at the rail, the bullet could take a row alone,
// and a mark after the item's own tab drew on the tab's blanks.
test "a tab-indented list item's rows go on under its text, in a quote or not" {
    const alloc = std.testing.allocator;
    const presentation = @import("../../core/agent/assistant_presentation.zig");
    const Case = struct { tabbed: []const u8, spaced: []const u8 };
    var rendered: [2]std.ArrayList(u8) = .{ .empty, .empty };
    defer for (&rendered) |*text| text.deinit(alloc);
    for ([_]Case{
        .{ .tabbed = "> \t- alpha beta gamma delta\n", .spaced = ">     - alpha beta gamma delta\n" },
        .{ .tabbed = "> \t- \t\u{301}abc def ghi\n", .spaced = ">     - \t\u{301}abc def ghi\n" },
        .{ .tabbed = "\t- alpha beta gamma delta\n", .spaced = "    - alpha beta gamma delta\n" },
        .{ .tabbed = "- one\n\t- nested alpha beta gamma\n", .spaced = "- one\n    - nested alpha beta gamma\n" },
        .{ .tabbed = "> \t1. alpha beta gamma delta\n", .spaced = ">     1. alpha beta gamma delta\n" },
    }) |case| {
        for ([_][]const u8{ case.tabbed, case.spaced }, &rendered) |markdown, *text| {
            var processor = presentation.MarkdownProcessor{};
            defer processor.deinit(alloc);
            text.clearRetainingCapacity();
            try processor.push(alloc, markdown, text);
            text.items.len = std.mem.trimEnd(u8, text.items, "\n").len;
        }
        for ([_]u16{ 14, 20 }) |cols| for ([_]bool{ false, true }) |transcript| {
            errdefer std.debug.print("{f} at {d} columns, transcript {}\n", .{ std.zig.fmtString(case.tabbed), cols, transcript });
            var wrapped: [2][]u8 = undefined;
            for (&rendered, &wrapped) |text, *rows| rows.* = if (transcript)
                try wrapTranscriptAssistantTextInterruptible(alloc, text.items, cols, null)
            else
                try wrapAssistantText(alloc, text.items, cols);
            defer for (wrapped) |rows| alloc.free(rows);
            // The tabs take the columns of the spaces that Markdown counts
            // for them, so the item wraps as with those spaces.
            try std.testing.expectEqualStrings(wrapped[1], wrapped[0]);
            try expectNoMarkOnRowBlanks(wrapped[0], cols);
        };
    }
    const quoted = try wrapTranscriptAssistantTextInterruptible(alloc, "\x1b[2m\xe2\x94\x82 \x1b[22m    \x1b[2m\xe2\x80\xa2 \x1b[22malpha beta gamma delta", 20, null);
    defer alloc.free(quoted);
    try std.testing.expectEqualStrings("  \x1b[2m\xe2\x94\x82 \x1b[22m    \x1b[2m\xe2\x80\xa2 \x1b[22malpha beta\n  \x1b[2m\xe2\x94\x82 \x1b[22m      gamma\n  \x1b[2m\xe2\x94\x82 \x1b[22m      delta", quoted);
}

test "wrapAssistantText preserves bold SGR across wrap boundary" {
    const alloc = std.testing.allocator;
    const input = "\x1b[1mabcdef\x1b[22m";
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 3, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\x1b[1mabc\x1b[0m\n\x1b[1mdef\x1b[22m", out);
}

test "wrapAssistantText preserves inline code foreground across wrap boundary" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "\x1b[38;5;245mabcdef\x1b[39m",
            .expected = "\x1b[38;5;245mabc\x1b[0m\n\x1b[38;5;245mdef\x1b[39m",
        },
        .{
            .input = "\x1b[38;5;247mabcdef\x1b[39m",
            .expected = "\x1b[38;5;247mabc\x1b[0m\n\x1b[38;5;247mdef\x1b[39m",
        },
    };

    for (cases) |case| {
        const out = try wrapAssistantTextWithBaseGutter(alloc, case.input, 3, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
    }
}

test "wrapAssistantText keeps a theme's inline code and link background across a wrap" {
    // The reopen writes the slot's background too, not only its attributes
    // and foreground, so a user theme's `{ "fg": ..., "bg": ... }` inline
    // code or link keeps its background on every wrapped row.
    const alloc = std.testing.allocator;
    var theme = shared_theme.fx_dark;
    theme.inline_code_open = "\x1b[38;2;255;255;255;48;2;51;68;85m";
    theme.link_style = "\x1b[38;5;75;48;5;236m";
    shared_theme.activate(theme);
    defer shared_theme.activate(shared_theme.fx_dark);
    const Case = struct { open: []const u8, reopen: []const u8 };
    for ([_]Case{
        .{ .open = theme.inline_code_open, .reopen = "\x1b[38;2;255;255;255m\x1b[48;2;51;68;85m" },
        .{ .open = theme.link_style, .reopen = "\x1b[38;5;75m\x1b[48;5;236m" },
    }) |case| {
        const close = shared_theme.closingFor(case.open);
        const input = try std.mem.concat(alloc, u8, &.{ case.open, "abcdef", close });
        defer alloc.free(input);
        const expected = try std.mem.concat(alloc, u8, &.{ case.open, "abc\x1b[0m\n", case.reopen, "def", close });
        defer alloc.free(expected);
        const out = try wrapAssistantTextWithBaseGutter(alloc, input, 3, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(expected, out);
    }
}

test "wrapAssistantText preserves heading underline across wrap boundary" {
    const alloc = std.testing.allocator;
    const input = "\x1b[1m\x1b[4mabcdef\x1b[24m\x1b[22m";
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 3, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[1m\x1b[4mabc\x1b[0m\n\x1b[1m\x1b[4mdef\x1b[24m\x1b[22m",
        out,
    );
}

test "wrapAssistantText preserves an underlined OSC 8 link across a wrap" {
    const alloc = std.testing.allocator;
    const input =
        "\x1b]8;id=fx-1;https://example.com\x1b\\\x1b[4mabcdef\x1b[24m\x1b]8;;\x1b\\ tail";
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 3, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[4m\x1b]8;id=fx-1;https://example.com\x1b\\abc\x1b[0m\x1b]8;;\x1b\\\n" ++
            "\x1b[4m\x1b]8;id=fx-1;https://example.com\x1b\\def\x1b[24m\x1b]8;;\x1b\\\ntai\nl",
        out,
    );
}

test "wrapAssistantText reopens an OSC 8 link after a word-balanced wrap" {
    const alloc = std.testing.allocator;
    const input =
        "\x1b]8;id=fx-1;https://example.com\x1b\\\x1b[4malpha beta\x1b[24m\x1b]8;;\x1b\\";
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 6, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[4m\x1b]8;id=fx-1;https://example.com\x1b\\alpha\x1b[0m\x1b]8;;\x1b\\\n" ++
            "\x1b[4m\x1b]8;id=fx-1;https://example.com\x1b\\beta\x1b[24m\x1b]8;;\x1b\\",
        out,
    );
}

test "wrapAssistantText honours hard newlines without extra reset" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "ab\ncd", 10, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("ab\ncd", out);
}

test "wrapAssistantText with cols=0 returns empty" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "foo", 0, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("", out);
}

test "wrapAssistantText with empty text returns empty" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "", 80, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("", out);
}

test "wrapAssistantText passes non-SGR ANSI through without counting for width" {
    const alloc = std.testing.allocator;
    const input = "a\x1b[Ab";
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 2, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("a\x1b[Ab", out);
}

test "wrapAssistantText indents unordered list continuations" {
    const alloc = std.testing.allocator;
    const input = "\x1b[2m\xe2\x80\xa2 \x1b[22mabcdefghijkl";
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 7, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\x1b[2m\xe2\x80\xa2 \x1b[22mabcde\n  fghij\n  kl", out);
}

test "wrapAssistantText recognizes paced list markers" {
    const alloc = std.testing.allocator;

    const unordered = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m\xe2\x80\xa2\x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22mabcdefghij", 7, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(unordered);
    try std.testing.expectEqualStrings("\x1b[2m\xe2\x80\xa2\x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22mabcde\n  fghij", unordered);

    const ordered = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m1\x1b[0m\x1b[2m2\x1b[0m\x1b[2m.\x1b[0m\x1b[2m\x1b[22m abcdefgh", 10, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(ordered);
    try std.testing.expectEqualStrings("\x1b[2m1\x1b[0m\x1b[2m2\x1b[0m\x1b[2m.\x1b[0m\x1b[2m\x1b[22m abcdef\n    gh", ordered);

    const blockquote = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m\xe2\x94\x82\x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22mabcdefghij", 7, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(blockquote);
    try std.testing.expectEqualStrings("\x1b[2m\xe2\x94\x82\x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22mabcde\n\x1b[2m\xe2\x94\x82 \x1b[22mfghij", blockquote);
}

test "wrapAssistantText recognizes paced list and quote markers in a theme's colors" {
    const alloc = std.testing.allocator;
    var theme = shared_theme.fx_dark;
    theme.list_marker_open = "\x1b[1;38;5;2m";
    theme.quote_open = "\x1b[38;2;240;240;240m";
    shared_theme.activate(theme);
    defer shared_theme.activate(shared_theme.fx_dark);

    // The pacer restores a bold color as a reset, bold, and the color.
    const list_restore = "\x1b[0m\x1b[1m\x1b[1;38;5;2m";
    const unordered_marker = "\x1b[1;38;5;2m\xe2\x80\xa2" ++ list_restore ++ " " ++ list_restore ++ "\x1b[39m\x1b[22m";
    const unordered = try wrapAssistantTextWithBaseGutter(alloc, unordered_marker ++ "abcdefghij", 7, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(unordered);
    try std.testing.expectEqualStrings(unordered_marker ++ "abcde\n  fghij", unordered);

    const ordered_marker = "\x1b[1;38;5;2m1" ++ list_restore ++ "2" ++ list_restore ++ "." ++ list_restore ++ "\x1b[39m\x1b[22m";
    const ordered = try wrapAssistantTextWithBaseGutter(alloc, ordered_marker ++ " abcdefgh", 10, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(ordered);
    try std.testing.expectEqualStrings(ordered_marker ++ " abcdef\n    gh", ordered);

    const quote_restore = "\x1b[0m\x1b[38;2;240;240;240m";
    const rail = "\x1b[38;2;240;240;240m\xe2\x94\x82" ++ quote_restore ++ " " ++ quote_restore ++ "\x1b[39m";
    const blockquote = try wrapAssistantTextWithBaseGutter(alloc, rail ++ "abcdefghij", 7, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(blockquote);
    try std.testing.expectEqualStrings(rail ++ "abcde\n\x1b[38;2;240;240;240m\xe2\x94\x82 \x1b[39mfghij", blockquote);
}

test "wrapAssistantText finds a theme's close of several SGRs after a restore it cannot read" {
    // The wrap does not take the `ESC[22m` in a bold and italic close for
    // the whole close, and finds the space after an ordered marker and the
    // bullet after a rail.
    const alloc = std.testing.allocator;
    var theme = shared_theme.fx_dark;
    theme.list_marker_open = "\x1b[1;3;38;5;2m";
    theme.quote_open = "\x1b[1;3;38;5;4;48;5;0m";
    shared_theme.activate(theme);
    defer shared_theme.activate(shared_theme.fx_dark);

    // A collapsed log restores the state, not the line's own SGRs.
    const list_restore = "\x1b[0m\x1b[1m\x1b[3m\x1b[38;5;2m";
    const list_close = "\x1b[39m\x1b[22m\x1b[23m";
    const ordered_marker = "\x1b[1;3;38;5;2m1" ++ list_restore ++ "2." ++ list_restore ++ list_close;
    const ordered = try wrapAssistantTextWithBaseGutter(alloc, ordered_marker ++ " abcdefgh", 10, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(ordered);
    try std.testing.expectEqualStrings(ordered_marker ++ " abcdef\n    gh", ordered);

    const quote_restore = "\x1b[0m\x1b[1m\x1b[3m\x1b[38;5;4m\x1b[48;5;0m";
    const rail = "\x1b[1;3;38;5;4;48;5;0m\xe2\x94\x82 " ++ quote_restore ++ "\x1b[39m\x1b[49m\x1b[22m\x1b[23m";
    const bullet = "\x1b[1;3;38;5;2m\xe2\x80\xa2 " ++ list_close;
    const quoted = try wrapAssistantTextWithBaseGutter(alloc, rail ++ bullet ++ "abcdefgh", 9, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(quoted);
    try std.testing.expectEqualStrings(rail ++ bullet ++ "abcde\n\x1b[1;3;38;5;4;48;5;0m\xe2\x94\x82 \x1b[39m\x1b[49m\x1b[22m\x1b[23m  fgh", quoted);
}

test "wrapAssistantText indents paren-style ordered list continuations" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m12)\x1b[22m abcdefghij", 10, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\x1b[2m12)\x1b[22m abcdef\n    ghij", out);
}

test "wrapAssistantText indents ordered and nested list continuations" {
    const alloc = std.testing.allocator;

    const ordered = try wrapAssistantTextWithBaseGutter(alloc, "  \x1b[2m12.\x1b[22m abcdefghij", 10, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(ordered);
    try std.testing.expectEqualStrings("  \x1b[2m12.\x1b[22m abcd\n      efgh\n      ij", ordered);

    const nested = try wrapAssistantTextWithBaseGutter(alloc, "  \x1b[2m\xe2\x80\xa2 \x1b[22mabcdefgh", 8, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(nested);
    try std.testing.expectEqualStrings("  \x1b[2m\xe2\x80\xa2 \x1b[22mabcd\n    efgh", nested);
}

test "wrapAssistantText indents dim definition continuations" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m  \x1b[22malpha beta gamma delta", 14, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[2m  \x1b[22malpha beta\n  gamma delta",
        out,
    );
}

test "wrapAssistantText recognizes paced dim definition prefixes" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m \x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22malpha beta gamma delta", 14, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[2m \x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22malpha beta\n  gamma delta",
        out,
    );
}

test "wrapAssistantText indents dim footnote continuations" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m[1] \x1b[22mabcdefghijkl", 8, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[2m[1] \x1b[22mabcd\n    efgh\n    ijkl",
        out,
    );
}

test "wrapAssistantText recognizes reset-closed dim footnote prefixes" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m[1] \x1b[0mabcdefghijkl", 8, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[2m[1] \x1b[0mabcd\n    efgh\n    ijkl",
        out,
    );
}

test "wrapAssistantText recognizes paced dim footnote prefixes" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m[1] \x1b[0m\x1b[2mabcdefghijkl\x1b[22m", 8, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[2m[1] \x1b[0m\x1b[2mabcd\x1b[0m\n" ++
            "    \x1b[2mefgh\x1b[0m\n" ++
            "    \x1b[2mijkl\x1b[22m",
        out,
    );
}

test "wrapAssistantText recognizes a leading paced footnote reassertion" {
    const alloc = std.testing.allocator;
    const out = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[0m\x1b[2m[2] \x1b[0mThis definition appears before its reference.", 32, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "\n    before its reference.") != null);
}

test "wrapTranscriptAssistantText retains reset-closed footnote indentation after prose" {
    const alloc = std.testing.allocator;
    const out = (try wrapTranscriptAssistantTextWithFinalityInterruptible(
        alloc,
        "Forward reference.\n\n" ++
            "\x1b[2m[2] \x1b[0mThis definition appears before its reference and ends with FOOTNOTE_DONE.",
        32,
        null,
        .closed,
    )).bytes;
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "\n      before its reference") != null);
}

test "wrapTranscriptAssistantText retains footnote indentation through character-paced markers" {
    const alloc = std.testing.allocator;
    const input =
        "Forward reference\n\n" ++
        "\x1b[2m[\x1b[0m\x1b[2m1\x1b[0m\x1b[2m]\x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22m" ++
        "The deferred body wraps through a narrow terminal.";
    try std.testing.expect(footnotePrefix(input, "Forward reference\n\n".len) != null);
    try std.testing.expect(assistantContinuation(input, "Forward reference\n\n".len) != null);
    const out = (try wrapTranscriptAssistantTextWithFinalityInterruptible(
        alloc,
        input,
        32,
        null,
        .closed,
    )).bytes;
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "\n      through a narrow terminal.") != null);
}

test "wrapAssistantText elides infeasible dim footnote markers at narrow widths" {
    const alloc = std.testing.allocator;
    const ascii = "\x1b[2m[1] \x1b[22malphabet";
    var cols: u16 = 1;
    while (cols <= 7) : (cols += 1) {
        const out = try wrapAssistantTextWithBaseGutter(alloc, ascii, cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);

        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) > 0);
        }
        if (cols <= 4) {
            try std.testing.expect(std.mem.find(u8, out, "[1]") == null);
        } else {
            try std.testing.expect(std.mem.startsWith(u8, out, "\x1b[2m[1] \x1b[22m"));
        }
    }

    const wide = "\x1b[2m[1] \x1b[22m\xe6\xbc\xa2" ++ "\xe5\xad\x97" ++ "abc";
    cols = 2;
    while (cols <= 7) : (cols += 1) {
        const out = try wrapAssistantTextWithBaseGutter(alloc, wide, cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);

        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) > 0);
        }
    }
}

test "wrapAssistantText reopens a definition link after a wrap" {
    const alloc = std.testing.allocator;
    const link_open = "\x1b]8;id=fx-definition;https://example.com\x1b\\";
    const link_close = "\x1b]8;;\x1b\\";
    const input =
        "\x1b[2m  \x1b[22m" ++
        link_open ++ "\x1b[4malpha beta\x1b[24m" ++ link_close;
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 8, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);

    // The link opens right before its first cell, after the underline.
    try std.testing.expect(std.mem.startsWith(u8, out, "\x1b[2m  \x1b[22m\x1b[4m" ++ link_open ++ "alpha"));
    try std.testing.expect(std.mem.find(
        u8,
        out,
        "\x1b[0m" ++ link_close ++ "\n  \x1b[4m" ++ link_open ++ "beta\x1b[24m" ++ link_close,
    ) != null);
}

test "wrapAssistantText indents pending and completed task list continuations" {
    const alloc = std.testing.allocator;

    const pending = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m\xe2\x98\x90 \x1b[22malpha beta gamma delta", 18, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(pending);
    try std.testing.expectEqualStrings(
        "\x1b[2m\xe2\x98\x90 \x1b[22malpha beta\n  gamma delta",
        pending,
    );

    // The space inside the marker is the marker's, so no break, and the
    // marker is no word before `alpha` that would let `beta` move down with
    // `gamma`, as for a bullet.
    const ordered = try wrapAssistantTextWithBaseGutter(alloc, "\x1b[2m12.\x1b[22m \x1b[2m\xe2\x98\x90 \x1b[22malpha beta gamma", 20, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(ordered);
    try std.testing.expectEqualStrings(
        "\x1b[2m12.\x1b[22m \x1b[2m\xe2\x98\x90 \x1b[22malpha beta\n      gamma",
        ordered,
    );

    // A completed marker drawn in either builtin keeps its width, also
    // while the other builtin is active.
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    for ([_]shared_theme.Theme{ shared_theme.fx_dark, shared_theme.fx_light }) |active| {
        shared_theme.activate(active);
        for ([_][]const u8{ shared_theme.fx_dark.task_completed_open, shared_theme.fx_light.task_completed_open }) |open| {
            const marker = try std.mem.concat(alloc, u8, &.{ open, "\xe2\x9c\x93\x1b[39m" });
            defer alloc.free(marker);

            const row = try std.mem.concat(alloc, u8, &.{ marker, " alpha beta gamma delta" });
            defer alloc.free(row);
            const completed = try wrapAssistantTextWithBaseGutter(alloc, row, 18, 0, .kept, .prose, null, null, null, .closed, null);
            defer alloc.free(completed);
            const want = try std.mem.concat(alloc, u8, &.{ marker, " alpha beta\n  gamma delta" });
            defer alloc.free(want);
            try std.testing.expectEqualStrings(want, completed);

            const nested_row = try std.mem.concat(alloc, u8, &.{ "  ", marker, " abcdefghij" });
            defer alloc.free(nested_row);
            const nested = try wrapAssistantTextWithBaseGutter(alloc, nested_row, 10, 0, .kept, .prose, null, null, null, .closed, null);
            defer alloc.free(nested);
            const nested_want = try std.mem.concat(alloc, u8, &.{ "  ", marker, " abcdef\n    ghij" });
            defer alloc.free(nested_want);
            try std.testing.expectEqualStrings(nested_want, nested);
        }
    }
}

test "wrapAssistantText keeps narrow task list rows within terminal width" {
    const alloc = std.testing.allocator;
    // The completed marker as the builtin theme draws it, so the row is a
    // task row (`taskMarkerWidth`), not plain text.
    const task_rows = [_][]const u8{
        "\x1b[2m\xe2\x98\x90 \x1b[22malphabet",
        shared_theme.fx_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m alphabet",
    };

    for (task_rows) |task_row| {
        var cols: u16 = 1;
        while (cols <= 5) : (cols += 1) {
            const out = try wrapAssistantTextWithBaseGutter(alloc, task_row, cols, 0, .kept, .prose, null, null, null, .closed, null);
            defer alloc.free(out);
            var lines = std.mem.splitScalar(u8, out, '\n');
            var first = true;
            while (lines.next()) |line| {
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
                // From three columns on, the row wraps as a task: each
                // continuation starts under the text, after the marker's
                // two cells.
                if (!first and cols >= 3) try std.testing.expect(std.mem.startsWith(u8, line, "  "));
                first = false;
            }
        }
    }
}

test "wrapAssistantText keeps styled list continuations unstyled at indentation" {
    const alloc = std.testing.allocator;
    const input = "\x1b[2m\xe2\x80\xa2 \x1b[22m\x1b[1mabcdefghij\x1b[22m";
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 7, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\x1b[2m\xe2\x80\xa2 \x1b[22m\x1b[1mabcde\x1b[0m\n  \x1b[1mfghij\x1b[22m", out);
}

test "wrapAssistantText keeps narrow list rows within terminal width" {
    const alloc = std.testing.allocator;
    const single_cell = "\x1b[2m\xe2\x80\xa2 \x1b[22mabcdefghijkl";
    const two_cell = "\x1b[2m\xe2\x80\xa2 \x1b[22m\xe6\xbc\xa2\xe5\xad\x97abcdef";

    var cols: u16 = 1;
    while (cols <= 5) : (cols += 1) {
        const out = try wrapAssistantTextWithBaseGutter(alloc, single_cell, cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
    }

    cols = 2;
    while (cols <= 5) : (cols += 1) {
        const out = try wrapAssistantTextWithBaseGutter(alloc, two_cell, cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
    }
}

test "wrapAssistantText keeps Unicode display units intact at row boundaries" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "\u{2600}\u{FE0E}",
        "\u{1F44D}\u{1F3FD}",
        "\u{1F1FA}\u{1F1F8}",
        "#\u{FE0F}\u{20E3}",
        "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
        "\u{1F469}\u{200D}\u{1F4BB}",
    };

    for (cases) |unit| {
        const input = try alloc.print("a{s}b", .{unit});
        defer alloc.free(input);
        const out = try wrapAssistantTextWithBaseGutter(alloc, input, 3, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);

        try std.testing.expect(std.mem.find(u8, out, unit) != null);
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 3);
        }
    }
}

test "wrapAssistantText keeps narrow blockquote rows within terminal width" {
    const alloc = std.testing.allocator;
    const prefix = "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22m";
    const single_cell = prefix ++ "abcdefghijkl";
    const two_cell = prefix ++ "\xe6\xbc\xa2\xe5\xad\x97abcdef";

    var cols: u16 = 1;
    while (cols <= 7) : (cols += 1) {
        const out = try wrapAssistantTextWithBaseGutter(alloc, single_cell, cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
    }

    cols = 2;
    while (cols <= 7) : (cols += 1) {
        const out = try wrapAssistantTextWithBaseGutter(alloc, two_cell, cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
    }
}

test "wrapLiteralCommandOutput repeats gutters and uses absolute tab stops" {
    const alloc = std.testing.allocator;
    const out = try wrapLiteralCommandOutputRows(alloc, "paragraph words\n\n\tvalue", 16, null);
    defer alloc.free(out);

    try std.testing.expectEqualStrings(
        "│ paragraph\n" ++
            "│ words\n" ++
            "│ \n" ++
            "│       value",
        out,
    );
}

test "wrapLiteralToolOutput indents every physical row of tool detail, with no rail" {
    const alloc = std.testing.allocator;
    const out = try wrapLiteralToolOutputInterruptible(
        alloc,
        "alpha beta gamma delta",
        16,
        null,
    );
    defer alloc.free(out);

    try std.testing.expectEqualStrings(
        "    alpha beta\n    gamma delta",
        out,
    );
}

test "wrapLiteralCommandOutputPrefix bounds oversized record work" {
    const alloc = std.testing.allocator;
    const input = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(input);
    @memset(input, 'x');

    var prefix = try wrapLiteralCommandOutputPrefix(alloc, input, 20, 5);
    defer prefix.deinit(alloc);
    try std.testing.expect(prefix.has_more);
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, prefix.bytes, "\n") + 1);
    try std.testing.expect(prefix.bytes.len < 256);
}

/// Checks that the compact prefix of `text`, `row_limit` rows at `cols`, is
/// the full wrap's first rows, and that it has more exactly when the full
/// wrap does.
fn expectPrefixOfFullWrap(alloc: Allocator, text: []const u8, cols: u16, row_limit: usize) !void {
    const full = try wrapLiteralCommandOutputRows(alloc, text, cols, null);
    defer alloc.free(full);
    var prefix = try wrapLiteralCommandOutputPrefix(alloc, text, cols, row_limit);
    defer prefix.deinit(alloc);
    errdefer std.debug.print("{d} columns, {d} rows: full {f}\nprefix {f} has_more={}\n", .{
        cols, row_limit, std.zig.fmtString(full), std.zig.fmtString(prefix.bytes), prefix.has_more,
    });
    try std.testing.expectEqualStrings(literalPhysicalRowPrefix(full, row_limit), prefix.bytes);
    try std.testing.expectEqual(literalHardLineCount(full) > row_limit, prefix.has_more);
}

test "a command output prefix is the full wrap's first rows when a ? drops its marks" {
    const alloc = std.testing.allocator;
    const marks = @import("../../core/shared/text_utils.zig").repeat("\u{301}", 1024);
    for ([_][]const u8{ "\u{65e5}" ++ marks, "\u{65e5}" ++ marks ++ "abc" }) |text| for ([_]u16{ 1, 3 }) |cols| {
        try expectPrefixOfFullWrap(alloc, text, cols, 5);
    };
}

test "a command output prefix is the full wrap's first rows at every width" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    // Mark runs around the bytes a row of only marks holds.
    const run_lengths = [_]usize{ 0, 1, 127, 128, 129, 255, 256, 257, 1024 };
    const bases = [_][]const u8{ "\u{65e5}", "e", "\u{65e5}\u{65e5}" };
    const afters = [_][]const u8{ "", "abc", " abc def ghi", "\n\u{65e5}\u{301}x", "\x1b[1mb\x1b[22mo\x1b[31mld\x1b[39m" };
    for (bases) |base| for (run_lengths) |run_length| for (afters) |after| {
        text.clearRetainingCapacity();
        try text.appendSlice(alloc, base);
        for (0..run_length) |_| try text.appendSlice(alloc, "\u{301}");
        try text.appendSlice(alloc, after);
        for (1..41) |cols_usize| for ([_]usize{ 1, 3, 5 }) |row_limit| {
            errdefer std.debug.print("base {f}, {d} marks, then {f}\n", .{ std.zig.fmtString(base), run_length, std.zig.fmtString(after) });
            try expectPrefixOfFullWrap(alloc, text.items, @intCast(cols_usize), row_limit);
        };
    };
}

test "a command output prefix counts no escape or control byte as a column" {
    // The lookahead counted each byte of a sequence after its escape as a
    // column, and a run of them or of control bytes as a row of zero-width
    // characters, which the wrap draws in no cell, so it cut the text early.
    const alloc = std.testing.allocator;
    const styled = @import("../../core/shared/text_utils.zig").repeat("\x1b[1;38;5;196mx\x1b[0m", 60);
    // A run of control bytes that holds more rows of
    // zero-width characters than the lookahead's margin, near the start of
    // the text too, where the rows before it leave that margin whole.
    const controls: [1100]u8 = @splat(0x07);
    for ([_][]const u8{ styled ++ controls ++ "tail text here", "ab" ++ controls ++ " tail text here" }) |text| {
        for ([_]u16{ 1, 3, 4, 10, 40 }) |cols| for ([_]usize{ 1, 3, 5 }) |row_limit| {
            try expectPrefixOfFullWrap(alloc, text, cols, row_limit);
        };
    }
}

test "a command output prefix counts a ? one column wide on every line" {
    const alloc = std.testing.allocator;
    const text = @import("../../core/shared/text_utils.zig").repeat("\u{65e5}\n", 16);
    for ([_]u16{ 1, 3 }) |cols| for ([_]usize{ 1, 3, 5 }) |row_limit| {
        try expectPrefixOfFullWrap(alloc, text, cols, row_limit);
    };
}

test "a command output prefix is the full wrap's first rows after wrapped spaces, full-row tabs and carriage returns" {
    const alloc = std.testing.allocator;
    const text_utils = @import("../../core/shared/text_utils.zig");
    const texts = [_][]const u8{
        "a" ++ text_utils.repeat(" ", 40) ++ "bcdefgh",
        text_utils.repeat("x\t", 20),
        "a" ++ text_utils.repeat("\r", 20) ++ "bcdefgh",
    };
    for (texts) |text| for (1..5) |cols| for ([_]usize{ 1, 2, 3, 5 }) |row_limit| {
        try expectPrefixOfFullWrap(alloc, text, @intCast(cols), row_limit);
    };
}

test "a command output prefix is the full wrap's first rows for any mix of spaces, tabs, breaks, escapes, marks and wide characters" {
    const alloc = std.testing.allocator;
    const pieces = [_][]const u8{
        "a",       "bc",                                "def",            " ",        "   ",     "\t",       "\r",              "\n",
        "\x1b[1m", "\x1b]8;;https://example.com\x1b\\", "\x1b]8;;\x1b\\", "\x1b[22m", "\u{301}", "\u{65e5}", "\u{65e5}\u{301}", "\x07",
    };
    var prng = std.Random.DefaultPrng.init(3858);
    const random = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..3000) |_| {
        text.clearRetainingCapacity();
        for (0..random.intRangeAtMost(usize, 1, 48)) |_| {
            try text.appendSlice(alloc, pieces[random.uintLessThan(usize, pieces.len)]);
        }
        for (1..5) |cols| for ([_]usize{ 1, 2, 3, 5 }) |row_limit| {
            errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(text.items)});
            try expectPrefixOfFullWrap(alloc, text.items, @intCast(cols), row_limit);
        };
    }
}

test "a command output prefix allocates for the rows it shows, not for the whole record" {
    const alloc = std.testing.allocator;
    const Shape = struct { lead: []const u8 = "", unit: []const u8, count: usize = 100_000 };
    const shapes = [_]Shape{
        .{ .unit = "x\t" },
        // The 20-column case of the sample cases below.
        .{ .lead = @import("../../core/shared/text_utils.zig").repeat("a", 18), .unit = "a\t", .count = 50_000 },
        .{ .unit = "a\n" },
        .{ .lead = "a", .unit = " ", .count = 200_000 },
        .{ .unit = "abc " },
        .{ .lead = "a", .unit = "\u{301}" },
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var buffer: [16 * 1024]u8 = undefined;
    for (shapes) |shape| {
        text.clearRetainingCapacity();
        try text.appendSlice(alloc, shape.lead);
        for (0..shape.count) |_| try text.appendSlice(alloc, shape.unit);
        for ([_]u16{ 1, 2, 3, 4, 10, 20, 80 }) |cols| {
            errdefer std.debug.print("{f} after {f}, {d} columns\n", .{ std.zig.fmtString(shape.unit), std.zig.fmtString(shape.lead), cols });
            var fixed = std.heap.FixedBufferAllocator.init(&buffer);
            var prefix = try wrapLiteralCommandOutputPrefix(fixed.allocator(), text.items, cols, 8);
            defer prefix.deinit(fixed.allocator());
            try std.testing.expect(prefix.has_more);
            try std.testing.expectEqual(@as(usize, 8), literalHardLineCount(prefix.bytes));
        }
    }
}

test "a command output prefix stops its wrap at the row after the limit at every kind of row start" {
    const alloc = std.testing.allocator;
    const text_utils = @import("../../core/shared/text_utils.zig");
    // None of them holds an escape, so each line break of a wrap starts a row.
    const texts = [_][]const u8{
        text_utils.repeat("x", 400),
        text_utils.repeat("a\n", 40),
        "a" ++ text_utils.repeat(" ", 400),
        text_utils.repeat("abc ", 100),
        text_utils.repeat("aaa bbbb cc\n", 20),
        "a" ++ text_utils.repeat("\u{301}", 1500),
    };
    for (texts) |text| for (1..41) |cols_usize| for ([_]usize{ 1, 2, 3, 5, 8 }) |row_limit| {
        const cols: u16 = @intCast(cols_usize);
        const full = try wrapLiteralCommandOutputRows(alloc, text, cols, null);
        defer alloc.free(full);
        const rows = try wrapLiteralCommandOutputRows(alloc, text, cols, row_limit);
        defer alloc.free(rows);
        errdefer std.debug.print("{d} columns, {d} rows: {f}\n", .{ cols, row_limit, std.zig.fmtString(rows) });
        if (literalHardLineCount(full) > row_limit) {
            try std.testing.expectEqual(row_limit, std.mem.count(u8, rows, "\n"));
        } else {
            try std.testing.expectEqualStrings(full, rows);
        }
    };
}

test "a literal wrap steps over a run of tabs past the row's end at once" {
    const alloc = std.testing.allocator;
    const Wrap = enum { prefix, command, tool };
    const tails = [_][]const u8{ "", "xyz", "\x1b[1mxyz\x1b[22m", "\nabc" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (std.enums.values(Wrap)) |wrap| for (tails) |tail| for ([_]u16{ 1, 2, 3, 4, 10, 20, 80 }) |cols| {
        // Enough tabs in each run to reach the row's end at every width.
        var steps: [2]usize = undefined;
        for ([_]usize{ 100, 100_000 }, 0..) |tab_count, index| {
            text.clearRetainingCapacity();
            try text.appendSlice(alloc, "abc");
            try text.appendNTimes(alloc, '\t', tab_count);
            try text.appendSlice(alloc, tail);
            const before = test_wrap_steps;
            const out = switch (wrap) {
                .prefix => (try wrapLiteralCommandOutputPrefix(alloc, text.items, cols, 5)).bytes,
                .command => try wrapLiteralCommandOutputRows(alloc, text.items, cols, null),
                .tool => try wrapLiteralToolOutputInterruptible(alloc, text.items, cols, null),
            };
            alloc.free(out);
            steps[index] = test_wrap_steps - before;
        }
        errdefer std.debug.print("{t} wrap at {d} columns, tail {f}: {d} steps for 100 tabs, {d} for 100000\n", .{ wrap, cols, std.zig.fmtString(tail), steps[0], steps[1] });
        try std.testing.expectEqual(steps[0], steps[1]);
    };
}

test "a command output prefix is the full wrap's first rows after a run of tabs past the row's end" {
    const alloc = std.testing.allocator;
    const tails = [_][]const u8{ "", "x", "xyz abc", "\u{65e5}\u{301}", "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\", "\r\tq", "\nabc\t\tdef" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for ([_][]const u8{ "", "a", "abcdefghijklmnopqrst" }) |lead| for (tails) |tail| {
        text.clearRetainingCapacity();
        try text.appendSlice(alloc, lead);
        try text.appendNTimes(alloc, '\t', 300);
        try text.appendSlice(alloc, tail);
        for (1..41) |cols| for ([_]usize{ 1, 2, 5 }) |row_limit| {
            errdefer std.debug.print("lead {f}, tail {f}\n", .{ std.zig.fmtString(lead), std.zig.fmtString(tail) });
            try expectPrefixOfFullWrap(alloc, text.items, @intCast(cols), row_limit);
        };
    };
}

// The wrap steps over the run at once, but its bytes still count as work, so
// a key pressed while it reads a long run stops it there (RULES H3).
test "a pending key stops a literal wrap in a long run of tabs past the row's end" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        polls: usize = 0,

        fn pending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return true;
        }
    };
    // More tabs than the checkpoint's work between two polls.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendSlice(alloc, "abc");
    try text.appendNTimes(alloc, '\t', 2 * build_checkpoint.work_quota);
    try text.append(alloc, 'x');
    var probe = Probe{};
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.pending);
    if (wrapLiteralToolOutputInterruptible(alloc, text.items, 10, &checkpoint)) |out| {
        alloc.free(out);
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.InputPending, err);
    try std.testing.expectEqual(@as(usize, 1), probe.polls);
}

/// Fails unless each literal wrap of `text` at `cols` columns gives the same
/// bytes, and the prefix the same `has_more`, with the tab-run skip as one
/// tab at a time.
fn expectTabRunSkipKeepsWraps(alloc: Allocator, text: []const u8, cols: u16) !void {
    const Wrap = enum { command, tool, prefix_1, prefix_2, prefix_5 };
    for (std.enums.values(Wrap)) |wrap| {
        var outputs: [2][]u8 = undefined;
        var has_more: [2]bool = .{ false, false };
        var made: usize = 0;
        defer for (outputs[0..made]) |out| alloc.free(out);
        for ([_]bool{ true, false }, 0..) |skip, index| {
            test_skip_tab_runs = skip;
            defer test_skip_tab_runs = true;
            outputs[index] = switch (wrap) {
                .command => try wrapLiteralCommandOutputRows(alloc, text, cols, null),
                .tool => try wrapLiteralToolOutputInterruptible(alloc, text, cols, null),
                .prefix_1, .prefix_2, .prefix_5 => prefix: {
                    const rows: usize = switch (wrap) {
                        .prefix_1 => 1,
                        .prefix_2 => 2,
                        else => 5,
                    };
                    const prefix = try wrapLiteralCommandOutputPrefix(alloc, text, cols, rows);
                    has_more[index] = prefix.has_more;
                    break :prefix prefix.bytes;
                },
            };
            made += 1;
        }
        errdefer std.debug.print("{t} wrap at {d} columns of {f}\nwith the skip {f}\ntab by tab    {f}\n", .{
            wrap, cols, std.zig.fmtString(text), std.zig.fmtString(outputs[0]), std.zig.fmtString(outputs[1]),
        });
        try std.testing.expectEqualStrings(outputs[1], outputs[0]);
        try std.testing.expectEqual(has_more[1], has_more[0]);
    }
}

test "a literal wrap gives the same rows with the tab-run skip as one tab at a time" {
    const alloc = std.testing.allocator;
    const tails = [_][]const u8{ "", "xyz abc", "\u{65e5}\u{301}", "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\", "\nabc\t\tdef" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    // Every width up to 18, and wider ones. A tab stop falls on the row's
    // last but one column at 2, 10, 18, 26, 34, and 82 columns.
    var widths: [22]u16 = undefined;
    for (widths[0..18], 1..) |*width, value| width.* = @intCast(value);
    widths[18..].* = .{ 26, 34, 82, 121 };
    for (widths) |cols| {
        // Leads that put the run's first tab at every column from 10 before
        // the row's end to one row on, and at the row's start.
        var lead: usize = 0;
        while (lead <= @as(usize, cols) + 2) : (lead += 1) {
            if (lead > 2 and lead + 10 < cols) continue;
            // Enough tabs to reach the row's end from the lead, and two more.
            const reach = (@as(usize, cols) -| lead) / 8 + 1;
            for (1..reach + 3) |tab_count| for (tails) |tail| {
                text.clearRetainingCapacity();
                try text.appendNTimes(alloc, 'a', lead);
                try text.appendNTimes(alloc, '\t', tab_count);
                try text.appendSlice(alloc, tail);
                try expectTabRunSkipKeepsWraps(alloc, text.items, cols);
            };
        }
    }
}

test "seeded texts with tab runs wrap the same with the tab-run skip as one tab at a time" {
    const alloc = std.testing.allocator;
    const long_run = @import("../../core/shared/text_utils.zig").repeat("\t", 12);
    const pieces = [_][]const u8{ "a", "xyz", "abcdefghijk", " ", "\t", "\t\t\t", long_run, "\n", "\r", "\u{65e5}", "\u{301}", "\x1b[31m", "\x1b[0m", "\x1b]8;;https://e.com\x1b\\", "\x1b]8;;\x1b\\", "\x07" };
    var prng = std.Random.DefaultPrng.init(0x5818);
    const random = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..2000) |_| {
        text.clearRetainingCapacity();
        for (0..random.intRangeAtMost(usize, 1, 24)) |_| try text.appendSlice(alloc, pieces[random.uintLessThan(usize, pieces.len)]);
        try expectTabRunSkipKeepsWraps(alloc, text.items, random.intRangeAtMost(u16, 1, 48));
    }
}

// The skip starts at the text's end when
// the text ends in one tab past the row's end.
test "a literal wrap that ends in one tab past the row's end gives the same rows with the skip" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (1..41) |cols| for ([_]usize{ cols - 1, cols, cols + 1, 2 * cols }) |lead| {
        text.clearRetainingCapacity();
        try text.appendNTimes(alloc, 'a', lead);
        try text.append(alloc, '\t');
        try expectTabRunSkipKeepsWraps(alloc, text.items, @intCast(cols));
    };
}

test "a prose wrap and a line's leading blanks step over a run of tabs past the row's end at once" {
    const alloc = std.testing.allocator;
    const Wrap = enum { plain, transcript, line_start };
    const tails = [_][]const u8{ "", "xyz", "\u{301}x", "\nabc" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (std.enums.values(Wrap)) |wrap| for (tails) |tail| for ([_]u16{ 1, 2, 3, 4, 10, 20, 80 }) |cols| {
        var steps: [2]usize = undefined;
        for ([_]usize{ 100, 100_000 }, 0..) |tab_count, index| {
            text.clearRetainingCapacity();
            if (wrap != .line_start) try text.appendSlice(alloc, "abc");
            try text.appendNTimes(alloc, '\t', tab_count);
            try text.appendSlice(alloc, tail);
            const before = if (wrap == .line_start) test_line_start_steps else test_wrap_steps;
            switch (wrap) {
                .plain => alloc.free(try wrapAssistantTextWithBaseGutter(alloc, text.items, cols, 0, .kept, .prose, null, null, null, .closed, null)),
                .transcript => alloc.free((try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, cols, null, .closed)).bytes),
                .line_start => _ = zeroWidthLineStartEnd(text.items, 0, 1, cols, cols, .kept),
            }
            steps[index] = (if (wrap == .line_start) test_line_start_steps else test_wrap_steps) - before;
        }
        errdefer std.debug.print("{t} at {d} columns, tail {f}: {d} steps for 100 tabs, {d} for 100000\n", .{ wrap, cols, std.zig.fmtString(tail), steps[0], steps[1] });
        try std.testing.expectEqual(steps[0], steps[1]);
    };
}

// A prose wrap with no source map steps over the blanks that a line's start
// drops at once, here tabs before a mark, spaces after one, and tabs after a
// bullet.
test "a prose wrap steps over a run of blanks that a line's start drops at once" {
    const alloc = std.testing.allocator;
    const Wrap = enum { plain, transcript };
    const Run = struct { lead: []const u8, blank: u8, tail: []const u8 };
    const runs = [_]Run{
        .{ .lead = "", .blank = '\t', .tail = "\u{301}xyz" },
        .{ .lead = "\u{301}", .blank = ' ', .tail = "xyz" },
        .{ .lead = "\x1b[2m\xe2\x80\xa2 \x1b[22m", .blank = '\t', .tail = "\u{301}x\nabc" },
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (std.enums.values(Wrap)) |wrap| for (runs) |run| for ([_]u16{ 10, 20, 80 }) |cols| {
        var steps: [2]usize = undefined;
        for ([_]usize{ 100, 100_000 }, 0..) |blank_count, index| {
            text.clearRetainingCapacity();
            try text.appendSlice(alloc, run.lead);
            try text.appendNTimes(alloc, run.blank, blank_count);
            try text.appendSlice(alloc, run.tail);
            const before = test_wrap_steps;
            switch (wrap) {
                .plain => alloc.free(try wrapAssistantTextWithBaseGutter(alloc, text.items, cols, 0, .kept, .prose, null, null, null, .closed, null)),
                .transcript => alloc.free((try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, cols, null, .closed)).bytes),
            }
            steps[index] = test_wrap_steps - before;
        }
        errdefer std.debug.print("{t} at {d} columns, run {f}: {d} steps for 100 blanks, {d} for 100000\n", .{ wrap, cols, std.zig.fmtString(run.lead), steps[0], steps[1] });
        try std.testing.expectEqual(steps[0], steps[1]);
    };
}

test "the scan of a line's rest after a wrapping space steps over a run of blanks at once" {
    const alloc = std.testing.allocator;
    const tails = [_][]const u8{ "", "x", "\u{301}", "\t\u{301}x", "\nabc" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (tails) |tail| for ([_]u16{ 10, 20, 80 }) |cols| {
        var steps: [2]usize = undefined;
        for ([_]usize{ 100, 100_000 }, 0..) |blank_count, index| {
            // The row's text ends at its last column, so the first space wraps.
            text.clearRetainingCapacity();
            try text.appendNTimes(alloc, 'a', cols - gutterWidth(cols));
            try text.appendNTimes(alloc, ' ', blank_count);
            try text.appendSlice(alloc, tail);
            const before = test_rest_of_line_steps;
            alloc.free((try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, cols, null, .closed)).bytes);
            steps[index] = test_rest_of_line_steps - before;
        }
        errdefer std.debug.print("at {d} columns, tail {f}: {d} steps for 100 blanks, {d} for 100000\n", .{ cols, std.zig.fmtString(tail), steps[0], steps[1] });
        try std.testing.expect(steps[0] > 0);
        try std.testing.expectEqual(steps[0], steps[1]);
    };
}

test "a pending key stops a prose wrap after one scan of a long marker or run of blanks at a line's start" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        fn pending(context: *anyopaque) bool {
            _ = context;
            return true;
        }
    };
    // More than the checkpoint's work between two polls.
    const run_len = 3 * build_checkpoint.work_quota;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var context: u8 = 0;

    // A footnote marker too wide for the row, which the wrap leaves out.
    try text.appendSlice(alloc, "\x1b[2m[");
    try text.appendNTimes(alloc, '1', run_len);
    try text.appendSlice(alloc, "] \x1b[22mnote");
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&context, Probe.pending);
    const digits_before = test_footnote_digit_steps;
    try std.testing.expectError(error.InputPending, wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 20, &checkpoint, .closed));
    try std.testing.expectEqual(@as(usize, run_len), test_footnote_digit_steps - digits_before);

    // A mark and a run of spaces, the line's prose indent, which the line's
    // start then drops.
    text.clearRetainingCapacity();
    try text.appendSlice(alloc, "\u{301}");
    try text.appendNTimes(alloc, ' ', run_len);
    try text.appendSlice(alloc, "word");
    checkpoint = build_checkpoint.BuildCheckpoint.init(&context, Probe.pending);
    const blanks_before = test_line_start_steps;
    try std.testing.expectError(error.InputPending, wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 20, &checkpoint, .closed));
    try std.testing.expectEqual(@as(usize, 0), test_line_start_steps - blanks_before);

    // The loop's step over a dropped run counts the run's bytes too.
    text.clearRetainingCapacity();
    try text.appendNTimes(alloc, '\t', run_len);
    checkpoint = build_checkpoint.BuildCheckpoint.init(&context, Probe.pending);
    try std.testing.expectError(error.InputPending, droppedBlanksEnd(text.items, 0, .{ .from = 0, .until = run_len }, true, .{}, &checkpoint));

    // Tabs and a mark that start a line, which its start drops, count as
    // the work of the line's start, so the wrap stops before its loop takes
    // a step.
    text.clearRetainingCapacity();
    try text.appendNTimes(alloc, '\t', run_len);
    try text.appendSlice(alloc, "\u{301}xyz");
    checkpoint = build_checkpoint.BuildCheckpoint.init(&context, Probe.pending);
    const steps_before = test_wrap_steps;
    try std.testing.expectError(error.InputPending, wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 20, &checkpoint, .closed));
    try std.testing.expectEqual(@as(usize, 0), test_wrap_steps - steps_before);
}

/// Fails unless each prose wrap of `text` at `cols` columns that has no
/// source map gives the same bytes, and the same finished prefix, with the
/// tab-run skip as one tab at a time, and so does the scan of the blanks that
/// start the text's first line.
fn expectTabRunSkipKeepsProseWraps(alloc: Allocator, text: []const u8, cols: u16) !void {
    const Wrap = enum { plain, transcript, open_line };
    for (std.enums.values(Wrap)) |wrap| {
        var outputs: [2][]u8 = undefined;
        var finalized: [2]usize = .{ 0, 0 };
        var made: usize = 0;
        defer for (outputs[0..made]) |out| alloc.free(out);
        for ([_]bool{ true, false }, 0..) |skip, index| {
            test_skip_tab_runs = skip;
            defer test_skip_tab_runs = true;
            outputs[index] = switch (wrap) {
                .plain => try wrapAssistantTextWithBaseGutter(alloc, text, cols, 0, .kept, .prose, null, null, null, .closed, null),
                .transcript => (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .closed)).bytes,
                .open_line => open_line: {
                    const wrapped = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .open);
                    finalized[index] = wrapped.finalized_prefix_bytes;
                    break :open_line wrapped.bytes;
                },
            };
            made += 1;
        }
        errdefer std.debug.print("{t} prose wrap at {d} columns of {f}\nwith the skip {f}\ntab by tab    {f}\n", .{
            wrap, cols, std.zig.fmtString(text), std.zig.fmtString(outputs[0]), std.zig.fmtString(outputs[1]),
        });
        try std.testing.expectEqualStrings(outputs[1], outputs[0]);
        try std.testing.expectEqual(finalized[1], finalized[0]);
    }
    var ends: [2]?usize = undefined;
    for ([_]bool{ true, false }, 0..) |skip, index| {
        test_skip_tab_runs = skip;
        defer test_skip_tab_runs = true;
        ends[index] = zeroWidthLineStartEnd(text, 0, 1, cols, cols, .question_mark);
    }
    errdefer std.debug.print("line start blanks at {d} columns of {f}: {?d} with the skip, {?d} tab by tab\n", .{ cols, std.zig.fmtString(text), ends[0], ends[1] });
    try std.testing.expectEqual(ends[1], ends[0]);
}

/// The markers that MarkdownProcessor writes at a line's start, as the wrap
/// reads them (`assistantContinuation`): a bullet, a nested bullet, numbers,
/// a task, a quote at depth 1 and 2, a footnote and its continuation, a
/// definition, a bullet with the pacer's reassertions inside it, and a prose
/// indent. Raw markdown such as `- ` is no marker by then.
const rendered_line_markers = [_][]const u8{
    "\x1b[2m\xe2\x80\xa2 \x1b[22m",
    "  \x1b[2m\xe2\x80\xa2 \x1b[22m",
    "\x1b[2m1.\x1b[22m ",
    "\x1b[2m12)\x1b[22m ",
    "\x1b[2m\xe2\x98\x90 \x1b[22m",
    "\x1b[2m\xe2\x94\x82 \x1b[22m",
    "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x94\x82 \x1b[22m",
    "\x1b[2m[1] \x1b[22m",
    "\x1b[2m    \x1b[22m",
    "\x1b[2m  \x1b[22m",
    "\x1b[2m\xe2\x80\xa2\x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22m",
    "  ",
    // A quoted list item, an ordered task, a quoted list item that a tick
    // ended in after its bullet, whose restore is each SGR of the line, and
    // a quoted item that a tab indents, as MarkdownProcessor writes it
    // (FXC-4308).
    "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x80\xa2 \x1b[22m",
    "\x1b[2m12.\x1b[22m \x1b[2m\xe2\x98\x90 \x1b[22m",
    "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x80\xa2\x1b[0m\x1b[2m\x1b[22m\x1b[2m \x1b[22m",
    "\x1b[2m\xe2\x94\x82 \x1b[22m    \x1b[2m\xe2\x80\xa2 \x1b[22m",
};

// The runs here start at each column near
// the row's end and reach and pass it, after text, after each rendered line
// marker, and among the blanks that start a line.
test "a prose wrap gives the same rows with the tab-run skip as one tab at a time" {
    const alloc = std.testing.allocator;
    const starts = [_][]const u8{ "", "\u{301}", " \u{301}" } ++ rendered_line_markers;
    const tails = [_][]const u8{
        "",
        "xyz abc",
        "\u{301}x",
        " \u{301}x",
        "\n\x1b[2m\xe2\x80\xa2 \x1b[22m\t\tq",
        "\n\x1b[2m\xe2\x94\x82 \x1b[22m\t\tq",
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    // Each marker is one the wrap reads, so the runs after it are on a marker's line.
    for (rendered_line_markers) |marker| {
        text.clearRetainingCapacity();
        try text.appendSlice(alloc, marker);
        try text.append(alloc, 'a');
        errdefer std.debug.print("not a line marker: {f}\n", .{std.zig.fmtString(marker)});
        try std.testing.expect(assistantContinuation(text.items, 0) != null);
    }
    var widths: [16]u16 = undefined;
    for (widths[0..12], 1..) |*width, value| width.* = @intCast(value);
    widths[12..].* = .{ 18, 26, 34, 82 };
    for (widths) |cols| for (starts) |start| {
        var lead: usize = 0;
        while (lead <= @as(usize, cols) + 2) : (lead += 1) {
            if (lead > 2 and lead + 4 < cols) continue;
            const reach = (@as(usize, cols) -| lead) / 8 + 1;
            for (1..reach + 3) |tab_count| for (tails) |tail| {
                text.clearRetainingCapacity();
                try text.appendSlice(alloc, start);
                try text.appendNTimes(alloc, 'a', lead);
                try text.appendNTimes(alloc, '\t', tab_count);
                try text.appendSlice(alloc, tail);
                try expectTabRunSkipKeepsProseWraps(alloc, text.items, cols);
            };
        }
    };
}

test "seeded prose with tab runs wraps the same with the tab-run skip as one tab at a time" {
    const alloc = std.testing.allocator;
    const long_run = @import("../../core/shared/text_utils.zig").repeat("\t", 12);
    const marker_lines = comptime marker_lines: {
        var lines: [rendered_line_markers.len][]const u8 = undefined;
        for (rendered_line_markers, 0..) |marker, index| lines[index] = "\n" ++ marker;
        break :marker_lines lines;
    };
    const pieces = [_][]const u8{ "a", "xyz", "abcdefghijk", " ", "\t", "\t\t\t", long_run, "\n", "-", "\u{65e5}", "\u{301}", "\x1b[31m", "\x1b[0m", "\x1b]8;;https://e.com\x1b\\", "\x1b]8;;\x1b\\" } ++
        rendered_line_markers ++ marker_lines;
    var prng = std.Random.DefaultPrng.init(0x4178);
    const random = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..2000) |_| {
        text.clearRetainingCapacity();
        for (0..random.intRangeAtMost(usize, 1, 24)) |_| try text.appendSlice(alloc, pieces[random.uintLessThan(usize, pieces.len)]);
        try expectTabRunSkipKeepsProseWraps(alloc, text.items, random.intRangeAtMost(u16, 1, 48));
    }
}

test "a command output prefix is the full wrap's first rows in sample cases at their own widths" {
    const alloc = std.testing.allocator;
    const text_utils = @import("../../core/shared/text_utils.zig");
    var tabs: std.ArrayList(u8) = .empty;
    defer tabs.deinit(alloc);
    try tabs.appendSlice(alloc, text_utils.repeat("a", 18));
    for (0..50_000) |_| try tabs.appendSlice(alloc, "a\t");
    const Case = struct { text: []const u8, cols: u16, row_limit: usize };
    const cases = [_]Case{
        .{ .text = "a b c d e", .cols = 1, .row_limit = 5 },
        .{ .text = "a b c d e", .cols = 3, .row_limit = 5 },
        .{ .text = "\u{65e5} \u{65e5} \u{65e5} \u{65e5} \u{65e5}", .cols = 1, .row_limit = 5 },
        .{ .text = "\u{65e5} \u{65e5} \u{65e5} \u{65e5} \u{65e5}", .cols = 3, .row_limit = 5 },
        .{ .text = text_utils.repeat(" ", 9), .cols = 1, .row_limit = 5 },
        .{ .text = text_utils.repeat(" ", 9), .cols = 3, .row_limit = 5 },
        .{ .text = "ab cd ef gh ij kl mn op qr st", .cols = 4, .row_limit = 10 },
        .{ .text = text_utils.repeat("\r", 9) ++ "abc", .cols = 10, .row_limit = 5 },
        .{ .text = tabs.items, .cols = 20, .row_limit = 5 },
    };
    for (cases) |case| try expectPrefixOfFullWrap(alloc, case.text, case.cols, case.row_limit);
}

test "wrapLiteralCommandOutput preserves and rows a pathological zero width run" {
    const alloc = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    try input.append(alloc, 'a');
    const combining_count = literal_command_zero_width_row_byte_limit + 512;
    for (0..combining_count) |_| {
        try input.appendSlice(alloc, "\xcc\x81");
    }

    const out = try wrapLiteralCommandOutputRows(alloc, input.items, 80, null);
    defer alloc.free(out);
    try std.testing.expectEqual(combining_count, std.mem.count(u8, out, "\xcc\x81"));
    try std.testing.expect(std.mem.count(u8, out, "\n") > 1);
}

test "a wrap bounds a row of tabs and zero-width characters and keeps no span for its tabs" {
    const alloc = std.testing.allocator;
    const Shape = struct { bytes: []const u8, mark: []const u8 };
    const shapes = [_]Shape{
        .{ .bytes = "\t\u{200b}", .mark = "\u{200b}" },
        .{ .bytes = "\t\u{301}", .mark = "\u{301}" },
        .{ .bytes = "\t\t\t\u{fe0f}", .mark = "\u{fe0f}" },
        .{ .bytes = "\t\u{200d}\t", .mark = "\u{200d}" },
    };
    const count = 1000;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (shapes) |shape| for ([_]u16{ 10, 80 }) |cols| {
        text.clearRetainingCapacity();
        try text.append(alloc, 'a');
        for (0..count) |_| try text.appendSlice(alloc, shape.bytes);
        errdefer std.debug.print("{d} of {f} at {d} columns\n", .{ count, std.zig.fmtString(shape.bytes), cols });
        const spans = test_tab_spans;
        const literal = try wrapLiteralCommandOutputRows(alloc, text.items, cols, null);
        defer alloc.free(literal);
        try std.testing.expectEqual(@as(usize, count), std.mem.count(u8, literal, shape.mark));
        // Each run of zero-width characters between the cells a row draws,
        // its letter and its tabs' spaces, ends its row at the bound.
        var rows = std.mem.splitScalar(u8, literal, '\n');
        while (rows.next()) |row| {
            var runs = std.mem.tokenizeAny(u8, row, " a");
            while (runs.next()) |run| {
                errdefer std.debug.print("run of {d} bytes\n", .{run.len});
                try std.testing.expect(std.mem.count(u8, run, shape.mark) * shape.mark.len <= literal_command_zero_width_row_byte_limit);
            }
        }
        const prose = try wrapAssistantTextWithBaseGutter(alloc, text.items, cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(prose);
        try std.testing.expectEqual(spans, test_tab_spans);
    };
}

test "a row that the zero-width bound starts keeps the space before the next word a break" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for ([_][]const u8{ "\t\u{200b}", "\u{200b}" }) |unit| for ([_]bool{ true, false }) |tool| for ([_]u16{ 40, 80, 100 }) |cols| {
        text.clearRetainingCapacity();
        try text.append(alloc, 'a');
        for (0..600) |_| try text.appendSlice(alloc, unit);
        try text.appendSlice(alloc, " TAILMARK\n");
        const out = if (tool) try wrapLiteralToolOutputInterruptible(alloc, text.items, cols, null) else try wrapLiteralCommandOutputRows(alloc, text.items, cols, null);
        defer alloc.free(out);
        errdefer std.debug.print("{f} at {d} columns ({s}):\n{f}\n", .{ std.zig.fmtString(unit), cols, if (tool) "tool" else "command", std.zig.fmtString(out) });
        try std.testing.expect(std.mem.find(u8, out, "TAILMARK") != null);
    };
}

test "a link opening a guttered row keeps its theme color" {
    const alloc = std.testing.allocator;
    const link_style = shared_theme.current().link_style;
    const input = try alloc.print("\x1b]8;id=fx-1;https://example.com\x1b\\{s}\x1b[4mdocs\x1b[24m\x1b[39m\x1b]8;;\x1b\\", .{link_style});
    defer alloc.free(input);
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 40, 2, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(out);
    // Pre-content escapes are not copied verbatim into a guttered row; the
    // row-start restore must re-emit the link color with the underline.
    try std.testing.expect(std.mem.find(u8, out, link_style) != null);
    try std.testing.expect(std.mem.find(u8, out, "\x1b[4m") != null);
    try std.testing.expect(std.mem.find(u8, out, "docs") != null);
}

test "a reply row that wraps inside a run of spaces starts at its next word" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, want: []const u8 };
    const cases = [_]Case{
        // The word fills the row, so the run's first space does not fit.
        .{ .text = "aaaa  bbbb", .cols = 4, .want = "aaaa\nbbbb" },
        .{ .text = "aaaa bbbb   cccc dddd", .cols = 9, .want = "aaaa bbbb\ncccc dddd" },
        // The run before the last word crosses the row's end: the orphan
        // rule wraps there and moves no word.
        .{ .text = "y   r    b   znchknbn", .cols = 12, .want = "y   r    b\nznchknbn" },
        // The orphan rule still moves a word down after such a wrap.
        .{ .text = "aaaa bbbb  cccc dddd eeee", .cols = 9, .want = "aaaa bbbb\ncccc\ndddd eeee" },
    };
    for (cases) |case| {
        const out = try wrapAssistantTextWithBaseGutter(alloc, case.text, case.cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
    // Tool output is literal: its spaces stay where they are.
    const literal = try wrapLiteralToolOutputInterruptible(alloc, "aaaa  bbbb", 4, null);
    defer alloc.free(literal);
    try std.testing.expectEqualStrings("aaaa\n bbb\nb", literal);
}

test "a reply row that wraps inside a run of spaces starts at its next word when escapes sit among the spaces" {
    // A code span's or a link's end, or the pacer's reassertion, can sit
    // between two spaces of a run. It draws nothing, so the next row still
    // starts at its word, and opens with the word's styles.
    const alloc = std.testing.allocator;
    const code_open = shared_theme.current().inline_code_open;
    const code = try std.mem.concat(alloc, u8, &.{ code_open, "aaaa \x1b[39m bbbb" });
    defer alloc.free(code);
    const code_want = try std.mem.concat(alloc, u8, &.{ code_open, "aaaa\x1b[0m\nbbbb" });
    defer alloc.free(code_want);
    const Case = struct { text: []const u8, cols: u16, want: []const u8 };
    const cases = [_]Case{
        // The pacer closes and reopens bold between two spaces.
        .{ .text = "\x1b[1maaaa \x1b[0m\x1b[1m bbbb\x1b[22m", .cols = 4, .want = "\x1b[1maaaa\x1b[0m\n\x1b[1mbbbb\x1b[22m" },
        // A link ends after the space it underlines.
        .{
            .text = "\x1b]8;;https://example.com\x1b\\\x1b[4maaaa \x1b[24m\x1b]8;;\x1b\\ bbbb",
            .cols = 4,
            .want = "\x1b[4m\x1b]8;;https://example.com\x1b\\aaaa\x1b[0m\x1b]8;;\x1b\\\nbbbb",
        },
        // A code span ends the same way.
        .{ .text = code, .cols = 4, .want = code_want },
        // An escape after the run's last space stays with the word.
        .{ .text = "aaaa  \x1b[1mbbbb\x1b[22m", .cols = 4, .want = "aaaa\n\x1b[1mbbbb\x1b[22m" },
    };
    for (cases) |case| {
        const out = try wrapAssistantTextWithBaseGutter(alloc, case.text, case.cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
    // The transcript's gutter starts the row the same way.
    const gutter = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "\x1b[1maaaa \x1b[0m\x1b[1m bbbb\x1b[22m", 6, null, .closed)).bytes;
    defer alloc.free(gutter);
    try std.testing.expectEqualStrings("  \x1b[1maaaa\x1b[0m\n  \x1b[1mbbbb\x1b[22m", gutter);
}

test "the orphan rule moves a word down only when it fits with the space before the last word" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, want: []const u8 };
    const cases = [_]Case{
        // "bbbb ccccc" needs 10 columns, so the last word stays alone.
        .{ .text = "aaaa bbbb ccccc", .cols = 9, .want = "aaaa bbbb\nccccc" },
        // "bbbbb cccc" fits in 10 exactly, so the word moves down.
        .{ .text = "aaaa bbbbb cccc", .cols = 10, .want = "aaaa\nbbbbb cccc" },
        // An escape between two spaces keeps them one run, so the rule does
        // not wrap at the run's first space and start a row with its second.
        .{ .text = "x aaaa \x1b[1m bbbb", .cols = 9, .want = "x aaaa\n\x1b[1mbbbb" },
    };
    for (cases) |case| {
        const out = try wrapAssistantTextWithBaseGutter(alloc, case.text, case.cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
    // Literal output reaches the wrap that moves no word too, and keeps the
    // space that did not fit, as it keeps every space it draws.
    const literal = try wrapLiteralToolOutputInterruptible(alloc, "y   r    b   znchknbn", 16, null);
    defer alloc.free(literal);
    try std.testing.expectEqualStrings("    y   r    b\n     znchknbn", literal);
    // So a last word as wide as the row does not fit after that space: it
    // wraps on its own, with no empty row before it.
    const full_word = try wrapLiteralToolOutputInterruptible(alloc, "y   r    b   abcdefghijkl", 16, null);
    defer alloc.free(full_word);
    try std.testing.expectEqualStrings("    y   r    b  \n    abcdefghijkl", full_word);
    const full_word_command = try wrapLiteralCommandOutputRows(alloc, "y   r    b   abcdefghijkl", 14, null);
    defer alloc.free(full_word_command);
    try std.testing.expectEqualStrings("\u{2502} y   r    b  \n\u{2502} abcdefghijkl", full_word_command);
    // One column narrower, the word and the kept space fill the row exactly,
    // so they move down together.
    const exact_word = try wrapLiteralToolOutputInterruptible(alloc, "y   r    b   abcdefghijk", 16, null);
    defer alloc.free(exact_word);
    try std.testing.expectEqualStrings("    y   r    b\n     abcdefghijk", exact_word);
    const exact_word_command = try wrapLiteralCommandOutputRows(alloc, "y   r    b   abcdefghijk", 14, null);
    defer alloc.free(exact_word_command);
    try std.testing.expectEqualStrings("\u{2502} y   r    b\n\u{2502}  abcdefghijk", exact_word_command);
    // A tab inside the last word draws to its tab stop, so the fit counts it
    // that way, and the word does not fit after the kept space: it wraps as
    // the word as wide as the row does, with no empty row.
    const tab_word = try wrapLiteralToolOutputInterruptible(alloc, "y   r    b   a\tbcdefghijk", 16, null);
    defer alloc.free(tab_word);
    try std.testing.expectEqualStrings("    y   r    b  \n    a   bcdefghi\n    jk", tab_word);
    const tab_word_command = try wrapLiteralCommandOutputRows(alloc, "y   r    b   a\tbcdefghijk", 14, null);
    defer alloc.free(tab_word_command);
    try std.testing.expectEqualStrings("\u{2502} y   r    b  \n\u{2502} a     bcdefg\n\u{2502} hijk", tab_word_command);
}

test "the orphan rule reads the tabs and marks around a line's last word as the row draws them" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, want: []const u8 };
    for ([_]Case{
        // Blanks after the last word end the line with it, as without them.
        .{ .text = "aaaa bbbb cccc dddd \t", .cols = 14, .want = "aaaa bbbb\ncccc dddd    " },
        .{ .text = "aaaa bbbb cccc dddd \t \t", .cols = 14, .want = "aaaa bbbb\ncccc dddd     " },
        .{ .text = "aaaa bbbb cccc dddd\t \t", .cols = 14, .want = "aaaa bbbb\ncccc dddd     " },
        // A mark after the space draws on it and starts no word either, also
        // in a link. A word after the mark does.
        .{ .text = "aaaa bbbb cccc dddd \u{301}", .cols = 14, .want = "aaaa bbbb\ncccc dddd \u{301}" },
        .{ .text = "aaaa bbbb cccc dddd \x1b]8;;https://a.example\x1b\\\u{301}\x1b]8;;\x1b\\", .cols = 14, .want = "aaaa bbbb\ncccc dddd \u{301}" },
        .{ .text = "aaaa bbbb cccc dddd \u{301}e", .cols = 14, .want = "aaaa bbbb cccc\ndddd \u{301}e" },
        // The tab before the last word goes to the next tab stop, so
        // `bbbbbbbbbbb \tcc` needs 18 columns and the last word stays alone.
        // The wrap at the space takes the tab after it too; a
        // control byte between them keeps the tab on the next row.
        .{ .text = "aaaa bbbbbbbbbbb \tcc", .cols = 16, .want = "aaaa bbbbbbbbbbb\ncc" },
        .{ .text = "aaaa bbbbbbbbbbb \x07\tcc", .cols = 16, .want = "aaaa bbbbbbbbbbb\n\x07        cc" },
        // `bbb \tcc` needs 10, so the word moves down.
        .{ .text = "aaaaaaaaaaaa bbb \tcc", .cols = 16, .want = "aaaaaaaaaaaa\nbbb     cc" },
        // A tab in the last word counts the same way.
        .{ .text = "aaaa bbbbbbb c\tdd", .cols = 12, .want = "aaaa bbbbbbb\nc       dd" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        const out = try wrapAssistantTextWithBaseGutter(alloc, case.text, case.cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
    // The prose wrap fuzz text, in the transcript's gutter, takes the same
    // two rows with or without the blanks at its end.
    for ([_][]const u8{ "ghij \tghij \tghijghij \tghij", "ghij \tghij \tghijghij \tghij \t" }) |text| {
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(text)});
        const out = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, 24, null, .closed)).bytes;
        defer alloc.free(out);
        try std.testing.expectEqualStrings("  ghij  ghij\n  ghijghij      ghij", std.mem.trimEnd(u8, out, " "));
    }
}

test "the orphan rule fits the last word without the tabs and marks that its wrap drops" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    const close = link_rows.link_close;
    const Case = struct { text: []const u8, cols: u16, gutter: bool, want: []const u8 };
    for ([_]Case{
        .{ .text = "a  \tcc", .cols = 4, .gutter = true, .want = "  a\n  cc" },
        .{ .text = "a  \t\u{301}cc", .cols = 4, .gutter = true, .want = "  a\n  cc" },
        .{ .text = "\x1b[41ma  \tcc\x1b[0m", .cols = 4, .gutter = true, .want = "  \x1b[41ma\x1b[0m\n  \x1b[41mcc\x1b[0m" },
        .{ .text = link ++ "a  \t" ++ close ++ "cc", .cols = 4, .gutter = true, .want = "  " ++ link ++ "a" ++ close ++ "\n  cc" },
        .{ .text = "aaaa bbbb  \tccc", .cols = 10, .gutter = false, .want = "aaaa bbbb\nccc" },
        // A tab after a style or a mark among the dropped tabs goes too.
        .{ .text = "a  \t\x1b[1m\tcc\x1b[22m", .cols = 4, .gutter = true, .want = "  a\n  \x1b[1mcc\x1b[22m" },
        .{ .text = "a  \t\u{301}\tcc", .cols = 4, .gutter = true, .want = "  a\n  cc" },
        // A wide letter after the dropped tab, under an indent that leaves
        // it one column. The row's first cell is read at the letter, not at
        // the tab, so the rule does not give up.
        .{ .text = "     \u{4e16} aa  \t\u{4e16}", .cols = 6, .gutter = false, .want = "     \n\u{4e16} aa\n\u{4e16}" },
        .{ .text = "\x1b[41m     \u{4e16} aa  \t\u{4e16}\x1b[0m", .cols = 6, .gutter = false, .want = "\x1b[41m     \x1b[0m\n\x1b[41m\u{4e16} aa\x1b[0m\n\x1b[41m\u{4e16}\x1b[0m" },
        .{ .text = "     \u{4e16} aa  \t\u{4e16}", .cols = 8, .gutter = true, .want = "       \n  \u{4e16} aa\n  \u{4e16}" },
        .{ .text = "\x1b[2m100.\x1b[22m \u{4e16} aa  \t\u{4e16}", .cols = 6, .gutter = false, .want = "\x1b[2m100.\x1b[22m \n\u{4e16} aa\n\u{4e16}" },
        .{ .text = "   \x1b[2m\u{2022} \x1b[22m\u{4e16} aa  \t\u{4e16}", .cols = 6, .gutter = false, .want = "   \x1b[2m\u{2022} \x1b[22m\n\u{4e16} aa\n\u{4e16}" },
        .{ .text = "  \x1b[2m\u{2502} \x1b[22m\x1b[2m\u{2502} \x1b[22m\u{4e16} aaa  \t\u{4e16}", .cols = 7, .gutter = false, .want = "  \x1b[2m\u{2502} \x1b[22m\x1b[2m\u{2502} \x1b[22m\n\u{4e16} aaa\n\u{4e16}" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        const out = if (case.gutter)
            (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, .closed)).bytes
        else
            try wrapAssistantTextWithBaseGutter(alloc, case.text, case.cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
        try expectRetentionMapFindsLetters(alloc, case.text, case.cols);
    }
}

test "a word that a reflow moves down draws its tab from its new column" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, want: []const u8, first_row: []const u8, moved: []const u8 };
    for ([_]Case{
        .{ .text = "aaaaa bbbbbb\tcc", .cols = 14, .want = "  aaaaa\n  bbbbbb     c\n  c", .first_row = "  aaaaa", .moved = "bbbbbb\tcc" },
        .{ .text = "aaaaa bbbbb\tcc", .cols = 14, .want = "  aaaaa\n  bbbbb cc", .first_row = "  aaaaa", .moved = "bbbbb\tcc" },
        // Each tab of a run goes to its own stop.
        .{ .text = "aaaaa bbb\t\tcc", .cols = 20, .want = "  aaaaa\n  bbb           cc", .first_row = "  aaaaa", .moved = "bbb\t\tcc" },
        // The reflow that moves the two words before the last.
        .{ .text = "x aa bb\t cc", .cols = 11, .want = "  x aa\n  bb     cc", .first_row = "  x aa", .moved = "bb\t cc" },
        // The orphan rule's reflow at a space that does not fit.
        .{ .text = "aaaaa bbbbb\t cc", .cols = 13, .want = "  aaaaa\n  bbbbb  cc", .first_row = "  aaaaa", .moved = "bbbbb\t cc" },
        // Drawn to its stop, the moved tab does not fit with the next
        // character, so the word stays, and so does the tab's one space.
        .{ .text = "aaaaa bbbbbb\tcc", .cols = 16, .want = "  aaaaa bbbbbb c\n  c", .first_row = "", .moved = "" },
        // Drawn to its stop, the moved tab leaves no room for the space and
        // the last word, so the orphan rule moves no word.
        .{ .text = "aaaaa bbbbb\t ccccc", .cols = 13, .want = "  aaaaa bbbbb\n  ccccc", .first_row = "", .moved = "" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, .closed)).bytes;
        defer alloc.free(wrapped);
        try std.testing.expectEqualStrings(case.want, wrapped);
        if (case.moved.len == 0) continue;
        // The rows after the first are the rows of the moved text alone.
        const moved = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.moved, case.cols, null, .closed)).bytes;
        defer alloc.free(moved);
        const want = try std.mem.concat(alloc, u8, &.{ case.first_row, "\n", moved });
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, wrapped);
    }
    // The source map follows the tab's new spaces: the tab's place is where
    // they start, and the next character's is after them.
    const text = "aaaaa bbbbbb\tcc";
    var map = try retentionSourceMap(alloc, text, 14);
    defer map.deinit(alloc);
    const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, 14, null, .closed)).bytes;
    defer alloc.free(wrapped);
    try std.testing.expectEqualStrings("     c", wrapped[map.boundary(.source, 12).rendered..][0..6]);
    try std.testing.expectEqualStrings("c\n", wrapped[map.boundary(.source, 13).rendered..][0..2]);
    // A character that the row drew after the tab, before the move, moves
    // past the tab's new space with it.
    const drawn = "aaaaa bbbbb\tcc";
    var drawn_map = try retentionSourceMap(alloc, drawn, 14);
    defer drawn_map.deinit(alloc);
    const drawn_rows = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, drawn, 14, null, .closed)).bytes;
    defer alloc.free(drawn_rows);
    try std.testing.expectEqualStrings(" cc", drawn_rows[drawn_map.boundary(.source, 11).rendered..]);
    try std.testing.expectEqualStrings("cc", drawn_rows[drawn_map.boundary(.source, 12).rendered..]);
    // The second tab of the moved run `\t\t` draws fewer spaces at its new
    // column than at its old one, and the place of that tab, inside the run,
    // must not go below zero.
    try expectRetentionMapFindsLetters(alloc, "ggggggg dddd\t\teeeee eeeee \t\tffffff", 27);
    // A row that drops its last space run, with the marks in it, drops the
    // tab after them that drew no space, and a reflow on the next row takes
    // no tab from that row: the text draws as it does without that tab.
    const marks = "\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}";
    const word = " x \x1b[1my\x1b[22m\x1b[1my\x1b[22mzzz";
    const with_tab = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "aaaaa " ++ marks ++ "\t" ++ word, 8, null, .closed)).bytes;
    defer alloc.free(with_tab);
    const without_tab = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "aaaaa " ++ marks ++ word, 8, null, .closed)).bytes;
    defer alloc.free(without_tab);
    try std.testing.expectEqualStrings(without_tab, with_tab);
    // A streaming line draws the moved tab the same way.
    const open = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "aaaaa bbbbbb\tcc dd", 14, null, .open);
    defer alloc.free(open.bytes);
    try std.testing.expect(std.mem.find(u8, open.bytes, "bbbbbbc") == null);
}

test "a row that a reflow moves a tab to draws what its text draws when it starts a row" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    const close = link_rows.link_close;
    const texts = [_][]const u8{
        "aaaaaaaaaaa \t cc",
        "aaaaaaaaaaa \t cccc",
        "aaaaaaaaaaa \t\x1b[41mcc\x1b[49m",
        link ++ "aaaaaaaaaaa \tcc" ++ close,
        link ++ "aaaaaaaaaaa \t" ++ close ++ "cc",
        link ++ "aaaaaaaaaaa \t\x1b[1mcc\x1b[22m" ++ close,
        "aaaaaaaaaaa " ++ link ++ "\tcc" ++ close,
        "aaaaaaaaaaa \t\x07\u{301}cc",
        // A link that opens between two such tabs takes only the second's
        // spaces.
        "aaaaaaaaaaa \t" ++ link ++ "\tc" ++ close,
        // A control byte between the space and the tab keeps the tab off
        // the break.
        "aaaaaaaaaaa \x07\t cc",
        "aaaaaaaaaaa \x07\t\x1b[41mcc\x1b[49m",
        link ++ "aaaaaaaaaaa \x07\tcc" ++ close,
        "aaaaaaaaaaa \x07" ++ link ++ "\tcc" ++ close,
    };
    for (texts) |text| {
        try expectRowsDrawAsTheirText(alloc, text, 12, 0, .prose);
        // The transcript's gutter moves the tab stops, and tool output
        // draws its tabs the same way after its own indent.
        try expectRowsDrawAsTheirText(alloc, text, 14, 2, .prose);
        try expectRowsDrawAsTheirText(alloc, text, 16, full_detail_indent, .plain);
    }
    // The row keeps the space after the tab's 8 spaces, and when the last
    // word does not fit after it, the rule moves nothing: the plain wrap
    // leaves the row's break as it is and starts the next row at the word.
    const kept = try wrapAssistantTextWithBaseGutter(alloc, "aaaaaaaaaaa \x07\t cc", 12, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("aaaaaaaaaaa\n\x07         cc", kept);
    const too_wide = try wrapAssistantTextWithBaseGutter(alloc, "aaaaaaaaaaa \x07\t cccc", 12, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(too_wide);
    try std.testing.expectEqualStrings("aaaaaaaaaaa \x07\ncccc", too_wide);
}

test "a row that a reflow moves a tab to draws its text in every shape of the bytes after the tab" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    const close = link_rows.link_close;
    const separators = [_][]const u8{ " \t", " \x07\t", " " };
    const afters = [_][]const u8{ "", "\x1b[1m", "\x1b[41m", "\u{301}", "\x07", "\x07\u{301}", "\x1b[1m\u{301}", link, close, link ++ "\x1b[1m", close ++ "\u{301}", "\x07\x1b[1m\u{301}", "\u{301}\x07\u{301}" };
    const words = [_][]const u8{ "cc", "cccc", "c d", " cc", "\u{301}cc" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for ([_]bool{ false, true }) |in_link| for (separators) |separator| for (afters) |after| for (words) |word| {
        text.clearRetainingCapacity();
        if (in_link) try text.appendSlice(alloc, link);
        try text.appendSlice(alloc, "aaaaaaaaaaa");
        try text.appendSlice(alloc, separator);
        try text.appendSlice(alloc, after);
        try text.appendSlice(alloc, word);
        if (in_link) try text.appendSlice(alloc, close);
        try expectRowsDrawAsTheirText(alloc, text.items, 12, 0, .prose);
        try expectRowsDrawAsTheirText(alloc, text.items, 14, 2, .prose);
        try expectRowsDrawAsTheirText(alloc, text.items, 16, full_detail_indent, .plain);
        try expectRetentionMapFindsLetters(alloc, text.items, 14);
    };
}

// Tabs that follow each other in the output join no span across an escape
// that writes nothing, so no span's source range holds the escape, where a
// reflow would place the escape's point and the second tab's by the first
// tab's old spaces.
test "row tabs join a span only when they follow it in the output and in the source" {
    const alloc = std.testing.allocator;
    var tabs: RowTabs = .{};
    defer tabs.deinit(alloc);
    // Two tabs at 4 and 5 in the source, with 3 and 8 spaces.
    try tabs.add(alloc, 0, 10, 3, 4, 1, null);
    try tabs.add(alloc, 0, 13, 8, 5, 1, null);
    try std.testing.expectEqual(@as(usize, 1), tabs.spans.items.len);
    try std.testing.expectEqual(@as(usize, 2), tabs.spans.items[0].count);
    try std.testing.expectEqual(@as(usize, 6), tabs.spans.items[0].source_end);
    // A link's close with no link open, 7 bytes from 6, writes nothing.
    try tabs.add(alloc, 0, 21, 8, 13, 1, null);
    try std.testing.expectEqual(@as(usize, 2), tabs.spans.items.len);
    try std.testing.expectEqual(@as(usize, 6), tabs.spans.items[0].source_end);
    try std.testing.expectEqual(@as(usize, 13), tabs.spans.items[1].source_start);
    try std.testing.expectEqual(@as(usize, 14), tabs.spans.items[1].source_end);
}

// At 65535 columns the column after a character on the row's last column is
// 65536, past u16, and the wrap must not overflow.
test "a wrap at 65535 columns draws its rows at most 65534 wide" {
    const alloc = std.testing.allocator;
    const text = try alloc.alloc(u8, 70_000);
    defer alloc.free(text);
    @memset(text, 'a');
    for ([_]u16{ 65534, 65535 }) |cols| for ([_]bool{ false, true }) |transcript| {
        const out = if (transcript)
            (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .closed)).bytes
        else
            try wrapAssistantTextWithBaseGutter(alloc, text, cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(out);
        var rows = std.mem.splitScalar(u8, out, '\n');
        var count: usize = 0;
        while (rows.next()) |row| : (count += 1) {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= 65534);
        }
        try std.testing.expectEqual(@as(usize, 2), count);
    };
}

/// Fails unless each row of `text` wrapped at `cols` after `gutter` columns,
/// after the first row, draws what the text from the row's first source byte
/// draws as its first row, after the styles and the link that the text
/// before that byte leaves on: the same cells, each in the same styles and
/// link (`drawnCells`).
fn expectRowsDrawAsTheirText(alloc: Allocator, text: []const u8, cols: u16, gutter: u16, literal: Literal) !void {
    var map: RetentionSourceMap = .{};
    defer map.deinit(alloc);
    const wrapped = try wrapAssistantTextWithBaseGutter(alloc, text, cols, gutter, .question_mark, literal, null, null, &map, .closed, null);
    defer alloc.free(wrapped);
    errdefer std.debug.print("text {f} at {d} columns ({t}) wraps to {f}\n", .{ std.zig.fmtString(text), cols, literal, std.zig.fmtString(wrapped) });
    // The map's rows start with the first row's, at the text's start.
    try std.testing.expectEqual(@as(usize, 0), map.rows.items[0]);
    var rows = std.mem.splitScalar(u8, wrapped, '\n');
    _ = rows.next();
    for (map.rows.items[1..]) |start| {
        const row = rows.next() orelse return error.TestUnexpectedResult;
        var style: assistant_pacer.SgrState = .{};
        var index: usize = 0;
        while (std.mem.findScalarPos(u8, text[0..start], index, 0x1b)) |escape| {
            const end = @max(display_width.ansiSequenceEnd(text[0..start], escape), escape + 1);
            style.apply(text[escape..end]);
            index = end;
        }
        var carried_link: ?[]const u8 = null;
        link_rows.updateLink(text[0..start], &carried_link);
        var alone: std.ArrayList(u8) = .empty;
        defer alone.deinit(alloc);
        var opens: [assistant_pacer.SgrState.max_opens_bytes]u8 = undefined;
        try alone.appendSlice(alloc, opens[0..style.writeOpens(&opens)]);
        if (carried_link) |opener| try alone.appendSlice(alloc, opener);
        try alone.appendSlice(alloc, text[start..]);
        const alone_wrapped = try wrapAssistantTextWithBaseGutter(alloc, alone.items, cols, gutter, .question_mark, literal, null, null, null, .closed, null);
        defer alloc.free(alone_wrapped);
        const first_row = alone_wrapped[0 .. std.mem.findScalar(u8, alone_wrapped, '\n') orelse alone_wrapped.len];
        const want = try drawnCells(alloc, first_row);
        defer alloc.free(want);
        const got = try drawnCells(alloc, row);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
    try std.testing.expect(rows.next() == null);
}

/// `row` as it draws: each cell, and each mark, after the styles and the
/// link it draws in, which are written again only where they change. Rows
/// whose escapes or control bytes differ but draw the same cells the same
/// way give the same text. The caller owns it.
fn drawnCells(alloc: Allocator, row: []const u8) ![]u8 {
    const max_opens_bytes = assistant_pacer.SgrState.max_opens_bytes;
    var drawn: std.ArrayList(u8) = .empty;
    errdefer drawn.deinit(alloc);
    var style: assistant_pacer.SgrState = .{};
    var link: ?[]const u8 = null;
    var drawn_opens: [max_opens_bytes]u8 = undefined;
    var drawn_opens_len: usize = 0;
    var drawn_link: ?[]const u8 = null;
    var index: usize = 0;
    while (index < row.len) {
        if (row[index] == 0x1b) {
            const end = @max(display_width.ansiSequenceEnd(row, index), index + 1);
            style.apply(row[index..end]);
            link_rows.updateLink(row[index..end], &link);
            index = end;
            continue;
        }
        if (row[index] < 0x20) {
            index += 1;
            continue;
        }
        var opens: [max_opens_bytes]u8 = undefined;
        const opens_len = style.writeOpens(&opens);
        const link_changed = if (link) |open| drawn_link == null or !std.mem.eql(u8, open, drawn_link.?) else drawn_link != null;
        if (link_changed or !std.mem.eql(u8, opens[0..opens_len], drawn_opens[0..drawn_opens_len])) {
            try drawn.appendSlice(alloc, "\x1b[0m");
            try drawn.appendSlice(alloc, opens[0..opens_len]);
            try drawn.appendSlice(alloc, link orelse link_rows.link_close);
            @memcpy(drawn_opens[0..opens_len], opens[0..opens_len]);
            drawn_opens_len = opens_len;
            drawn_link = link;
        }
        const unit_len = @max(display_width.displayUnitAt(row, index).byte_len, 1);
        try drawn.appendSlice(alloc, row[index .. index + unit_len]);
        index += unit_len;
    }
    return drawn.toOwnedSlice(alloc);
}

/// Fails unless the retention map of `text` at `cols` keeps its points in
/// order and within the wrap's bytes, and places each lowercase letter
/// outside an escape on that letter in the wrap.
fn expectRetentionMapFindsLetters(alloc: Allocator, text: []const u8, cols: u16) !void {
    var map: RetentionSourceMap = .{};
    defer map.deinit(alloc);
    const wrapped = try wrapAssistantTextWithBaseGutter(alloc, text, cols, gutterWidth(cols), .question_mark, .prose, null, null, &map, .closed, null);
    defer alloc.free(wrapped);
    errdefer std.debug.print("text {f} at {d} columns: rows {f}\n", .{ std.zig.fmtString(text), cols, std.zig.fmtString(wrapped) });
    var previous: RetentionSourceMap.Point = .{ .source = 0, .rendered = 0 };
    for (map.points.items) |point| {
        errdefer std.debug.print("point {any} after {any}\n", .{ point, previous });
        try std.testing.expect(point.source >= previous.source);
        try std.testing.expect(point.rendered >= previous.rendered);
        try std.testing.expect(point.rendered <= wrapped.len);
        previous = point;
    }
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(text, index), index + 1);
            continue;
        }
        if (std.ascii.isLower(text[index])) {
            errdefer std.debug.print("letter at {d}\n", .{index});
            const rendered = map.boundary(.source, index).rendered;
            try std.testing.expect(rendered < wrapped.len);
            try std.testing.expectEqual(text[index], wrapped[rendered]);
        }
        index += 1;
    }
}

test "the retention map places every letter where the wrap draws it in texts with tabs" {
    const alloc = std.testing.allocator;
    const pieces = [_][]const u8{
        "a",       "bc",       "defg",                            "hijklmn",        " ",  "  ", "\t", "\t\t", "\u{301}", "\u{200b}",
        "\x1b[1m", "\x1b[22m", "\x1b]8;;https://a.example\x1b\\", "\x1b]8;;\x1b\\", "\n",
    };
    var prng = std.Random.DefaultPrng.init(0x5964);
    const random = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..1500) |_| {
        text.clearRetainingCapacity();
        for (0..random.intRangeAtMost(usize, 1, 20)) |_| try text.appendSlice(alloc, pieces[random.uintLessThan(usize, pieces.len)]);
        for (6..31) |cols| try expectRetentionMapFindsLetters(alloc, text.items, @intCast(cols));
    }
}

test "a reply row holds no zero-width characters that a break left alone" {
    const alloc = std.testing.allocator;
    // `marks_row`: a line of only such characters keeps its row, and tmux
    // joins them to the gutter there.
    const Case = struct { text: []const u8, cols: u16, want: []const u8, marks_row: bool = false };
    for ([_]Case{
        .{ .text = "abc \u{200b} def", .cols = 3, .want = "  a\n  b\n  c\n  d\n  e\n  f" },
        .{ .text = "abc \u{0301} def", .cols = 1, .want = "a\nb\nc\nd\ne\nf" },
        .{ .text = "x \u{200b} \u{200b} y", .cols = 3, .want = "  x\n  y" },
        // The next row starts at its word, as after a run of spaces. A mark
        // right after the spaces marks the last of them, which the wrap
        // drops, so it goes too, also when a character follows it.
        .{ .text = "abc \u{200b} def", .cols = 5, .want = "  abc\n  def" },
        .{ .text = "abc \u{0301}def", .cols = 5, .want = "  abc\n  def" },
        // After the line's last break, and at its start.
        .{ .text = "abc \u{200b}", .cols = 5, .want = "  abc" },
        .{ .text = "abc \u{200b}\ndef \u{0301}", .cols = 3, .want = "  a\n  b\n  c\n  d\n  e\n  f" },
        .{ .text = "\u{200b}  abc def", .cols = 4, .want = "  ab\n  c\n  de\n  f" },
        // A line of only such characters keeps its row, as an empty line
        // does, and so does one that draws a cell on its row. The
        // characters that start it have no cell of the line's own to mark,
        // so they go.
        .{ .text = "abc\n\u{200b}\ndef", .cols = 3, .want = "  a\n  b\n  c\n  \u{200b}\n  d\n  e\n  f", .marks_row = true },
        .{ .text = "\u{200b} abc", .cols = 6, .want = "   abc" },
        .{ .text = "abc \u{200b}", .cols = 4, .want = "  ab\n  c \u{200b}" },
        // A mark right after a character marks that character.
        .{ .text = "abc\u{200b} def", .cols = 3, .want = "  a\n  b\n  c\u{200b}\n  d\n  e\n  f" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, .closed)).bytes;
        defer alloc.free(wrapped);
        try std.testing.expectEqualStrings(case.want, wrapped);
        // The terminal's cells, not
        // only the bytes.
        if (!case.marks_row) try expectNoMarkOnRowBlanks(wrapped, case.cols);
    }
}

test "a reply line's last blanks that do not fit its row start no row" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, want: []const u8 };
    for ([_]Case{
        .{ .text = "abc ", .cols = 5, .want = "  abc" },
        .{ .text = "abc \nx", .cols = 5, .want = "  abc\n  x" },
        .{ .text = "abc  \t \nx", .cols = 5, .want = "  abc\n  x" },
        .{ .text = "ab cd ", .cols = 4, .want = "  ab\n  cd" },
        // A space that fits stays on its row.
        .{ .text = "abc  ", .cols = 6, .want = "  abc " },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, .closed)).bytes;
        defer alloc.free(wrapped);
        try std.testing.expectEqualStrings(case.want, wrapped);
    }
    // After styles, a quote's rail, or a bullet, the line takes the rows of
    // the same line without its last blanks.
    const rail = "\x1b[2m\u{2502} \x1b[22m";
    const bullet = "\x1b[2m\u{2022} \x1b[22m";
    for ([_][2][]const u8{
        .{ "abc \x1b[1m \x1b[22m", "abc\x1b[1m\x1b[22m" },
        .{ rail, "\x1b[2m\u{2502}\x1b[22m" },
        .{ rail ++ "abc  ", rail ++ "abc" },
        .{ bullet ++ "abc \t", bullet ++ "abc" },
        .{ "abc \t \ndef ghi", "abc\ndef ghi" },
    }) |pair| for (1..13) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(pair[0]), cols });
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, pair[0], cols, null, .closed)).bytes;
        defer alloc.free(wrapped);
        const trimmed = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, pair[1], cols, null, .closed)).bytes;
        defer alloc.free(trimmed);
        errdefer std.debug.print("rows {f}, without the blanks {f}\n", .{ std.zig.fmtString(wrapped), std.zig.fmtString(trimmed) });
        try std.testing.expectEqual(std.mem.count(u8, trimmed, "\n"), std.mem.count(u8, wrapped, "\n"));
    };
    // An open line can still go on, so it keeps the row where its next word
    // goes.
    const open = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "abc ", 5, null, .open);
    defer alloc.free(open.bytes);
    try std.testing.expectEqualStrings("  abc\n  ", open.bytes);
}

test "no reply row draws only zero-width characters, at every width" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    const texts = [_][]const u8{
        "abc \u{200b} def ghi \u{0301} jkl",
        "a \u{200d} b \u{fe0f} c \u{200b}\u{0301} d",
        "\u{200b}  abc \u{200b}",
        "abc  \u{200b}  \u{200b}  def",
        "\x1b[1mabc \u{200b}\x1b[22m def",
        link ++ "abc \u{200b} def\x1b]8;;\x1b\\ ghi",
        "- item \u{200b} text",
        "> quote \u{0301} text",
        "abc \u{200b}\nde \u{200b} f\n\u{0301}ghi",
    };
    for (texts) |text| for (1..41) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .closed)).bytes;
        defer alloc.free(wrapped);
        errdefer std.debug.print("text {f} at {d} columns: {f}\n", .{ std.zig.fmtString(text), cols, std.zig.fmtString(wrapped) });
        var rows = std.mem.splitScalar(u8, wrapped, '\n');
        while (rows.next()) |row| {
            const rest = scanRestOfLine(row, 0);
            try std.testing.expect(!(rest.no_cell and rest.marks));
        }
        try expectNoMarkOnRowBlanks(wrapped, cols);
    };
}

// The wraps count as work the marks they drop after a `?`, as the Ctrl+O
// rows do, so a key pressed while they drop a long run stops them (RULES H3).
test "a pending key stops the reply and tool wraps while they drop the marks after a ?" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        polls: usize = 0,

        fn pending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return true;
        }
    };
    // More marks than the checkpoint's work between two polls.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendSlice(alloc, "\u{65e5}");
    for (0..2 * build_checkpoint.work_quota) |_| try text.appendSlice(alloc, "\t\u{301}");
    try text.append(alloc, 'x');
    const Wrap = enum { reply, open_reply, tool };
    for (std.enums.values(Wrap)) |wrap| {
        errdefer std.debug.print("wrap {t}\n", .{wrap});
        var probe = Probe{};
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.pending);
        // Each wrap has one column for text here, so it draws the
        // character as `?`.
        const result = switch (wrap) {
            .reply => if (wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 3, &checkpoint, .closed)) |closed| closed.bytes else |err| err,
            .open_reply => if (wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 3, &checkpoint, .open)) |open| open.bytes else |err| err,
            .tool => wrapLiteralToolOutputInterruptible(alloc, text.items, 1, &checkpoint),
        };
        if (result) |out| {
            alloc.free(out);
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(error.InputPending, err);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

// The plain wrap drops the spaces, escapes, and marks after a space that
// does not fit in one step. On a closed line the rest-of-line scan at that
// break counts those bytes, but an open line makes no such scan, so the wrap
// counts them itself, and a key pressed while a streaming reply drops a long
// run stops it (RULES H3).
test "a pending key stops the reply wrap while it drops a long run of spaces and marks at a break" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        pending: bool,
        polls: usize = 0,

        fn inputPending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return self.pending;
        }
    };
    // More bytes in the run than the checkpoint's work between two polls.
    // At 4 columns `ab` fills the row, so the space after it wraps.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendSlice(alloc, "ab ");
    for (0..2 * build_checkpoint.work_quota) |_| try text.appendSlice(alloc, " \u{301}");
    try text.append(alloc, 'z');
    for ([_]LastLine{ .closed, .open, .live }) |last_line| {
        errdefer std.debug.print("{t} line\n", .{last_line});
        var probe = Probe{ .pending = true };
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.inputPending);
        if (wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 4, &checkpoint, last_line)) |wrapped| {
            alloc.free(wrapped.bytes);
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(error.InputPending, err);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
    // The closed line counts the run's bytes once, in its scan's one step,
    // which polls once; a second count of them would poll again.
    var probe = Probe{ .pending = false };
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.inputPending);
    const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 4, &checkpoint, .closed)).bytes;
    defer alloc.free(wrapped);
    try std.testing.expectEqualStrings("  ab\n  z", wrapped);
    try std.testing.expectEqual(@as(usize, 1), probe.polls);
}

// The wrap steps over a footnote marker that does not fit, and over each
// escape sequence, in one step that counts all of its bytes as work, so a
// long marker, a long link, a long run of escapes after a wrapped space on a
// streaming line, or a long escape cut short at a streaming line's end stops
// for a key (RULES H3).
test "a pending key stops the reply wrap in a long marker or escape that it steps over at once" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        pending: bool,
        polls: usize = 0,

        fn inputPending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return self.pending;
        }
    };
    // Each holds more bytes than the checkpoint's work between two polls,
    // but fewer than two quotas of them.
    const run_len = build_checkpoint.work_quota * 3 / 2;
    var marker: std.ArrayList(u8) = .empty;
    defer marker.deinit(alloc);
    try marker.appendSlice(alloc, "\x1b[2m[");
    try marker.appendNTimes(alloc, '0', run_len);
    try marker.appendSlice(alloc, "] \x1b[22mx");
    var link: std.ArrayList(u8) = .empty;
    defer link.deinit(alloc);
    try link.appendSlice(alloc, "\x1b]8;;https://e.x/");
    try link.appendNTimes(alloc, 'a', run_len);
    try link.appendSlice(alloc, "\x1b\\text\x1b]8;;\x1b\\");
    // At 4 columns `ab` fills the row, so the space after it wraps. The
    // rest-of-line scan there counts the escapes' bytes in one poll and
    // leaves a quarter of a quota, less 4, so the escapes' ticks poll once
    // more; a second count of their bytes would poll a third time.
    var escapes: std.ArrayList(u8) = .empty;
    defer escapes.deinit(alloc);
    try escapes.appendSlice(alloc, "ab ");
    for (0..build_checkpoint.work_quota * 7 / 16) |_| try escapes.appendSlice(alloc, "\x1b[1m");
    try escapes.append(alloc, 'z');
    var cut_short: std.ArrayList(u8) = .empty;
    defer cut_short.deinit(alloc);
    try cut_short.appendSlice(alloc, "ab \x1b]8;;https://e.x/");
    try cut_short.appendNTimes(alloc, 'a', run_len);
    const Case = struct { text: []const u8, cols: u16 };
    const cases = [_]Case{
        .{ .text = marker.items, .cols = 4 },
        .{ .text = link.items, .cols = 80 },
        .{ .text = escapes.items, .cols = 4 },
        .{ .text = cut_short.items, .cols = 80 },
    };
    for (cases) |case| for ([_]LastLine{ .closed, .open, .live }) |last_line| {
        errdefer std.debug.print("{t} line of {d} bytes at {d} columns\n", .{ last_line, case.text.len, case.cols });
        var probe = Probe{ .pending = true };
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.inputPending);
        if (wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, &checkpoint, last_line)) |wrapped| {
            alloc.free(wrapped.bytes);
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(error.InputPending, err);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
        // A checkpoint that never stops changes no byte of the rows.
        var idle = Probe{ .pending = false };
        var idle_checkpoint = build_checkpoint.BuildCheckpoint.init(&idle, Probe.inputPending);
        const checked = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, &idle_checkpoint, last_line);
        defer alloc.free(checked.bytes);
        const plain = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, last_line);
        defer alloc.free(plain.bytes);
        try std.testing.expectEqualStrings(plain.bytes, checked.bytes);
    };
    // On a closed line the rest-of-line scan at the wrapped space counted the
    // escapes, so the steps over them count none of their bytes again: the
    // wrap polls twice, as it did before they counted any.
    var probe = Probe{ .pending = false };
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.inputPending);
    const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, escapes.items, 4, &checkpoint, .closed)).bytes;
    defer alloc.free(wrapped);
    try std.testing.expectEqual(@as(usize, 2), probe.polls);
}

test "the zero-width characters and the tab that start a line make no row when the text after them does not fit" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, same_as: []const u8 };
    for ([_]Case{
        .{ .text = "\u{200b}\u{301}  \tstatus", .cols = 4, .same_as = "status" },
        .{ .text = "\u{200b}\u{301}  \tstatus", .cols = 1, .same_as = "status" },
        .{ .text = "ab\n\u{301} \tstatus", .cols = 3, .same_as = "ab\nstatus" },
        .{ .text = "\t\u{301} status", .cols = 4, .same_as = "status" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, .closed)).bytes;
        defer alloc.free(wrapped);
        const want = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.same_as, case.cols, null, .closed)).bytes;
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, wrapped);
    }
    // When the text fits after the tab, the row draws it, and the tab stays.
    // The mark before it has no cell of the line's own to mark, so it goes.
    const fits = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "\u{301}\tstatus word", 10, null, .closed)).bytes;
    defer alloc.free(fits);
    try std.testing.expectEqualStrings("        st\n  atus\n  word", fits);
}

test "zero-width characters before a wide character at one column give the rows the text has without them" {
    const alloc = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "\u{301} \u{65e5}x", "\u{65e5}x" },
        .{ "ab \u{301} \u{65e5}x", "ab \u{65e5}x" },
    }) |pair| for ([_]u16{ 1, 2 }) |cols| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(pair[0]), cols });
        const with_marks = try wrapAssistantTextWithBaseGutter(alloc, pair[0], cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(with_marks);
        const without = try wrapAssistantTextWithBaseGutter(alloc, pair[1], cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(without);
        try std.testing.expectEqualStrings(without, with_marks);
    };
}

// An open line can still go on after the
// zero-width characters past its last break, so it keeps that break, as it
// does after a space, and the rows above stay when the next word comes.
test "an open last line keeps the break before the zero-width characters at its end" {
    const alloc = std.testing.allocator;
    const marks = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "aaaa \u{301}", 6, null, .open);
    defer alloc.free(marks.bytes);
    const space = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "aaaa ", 6, null, .open);
    defer alloc.free(space.bytes);
    try std.testing.expectEqualStrings("  aaaa\n  ", marks.bytes);
    try std.testing.expectEqualStrings(space.bytes, marks.bytes);
    // A finished line drops them with the break.
    const closed = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "aaaa \u{301}", 6, null, .closed)).bytes;
    defer alloc.free(closed);
    try std.testing.expectEqualStrings("  aaaa", closed);
}

test "a break keeps a control byte after the zero-width characters it drops" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .text = "aaaa \u{301}\x07bbbb", .want = "  aaaa\n  \x07bbbb" },
        .{ .text = "aaaa \u{301}\x07", .want = "  aaaa\n  \x07" },
    }) |case| {
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(case.text)});
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, 6, null, .closed)).bytes;
        defer alloc.free(wrapped);
        try std.testing.expectEqualStrings(case.want, wrapped);
    }
}

/// Fails when a row of `wrapped` puts a zero-width character on a blank
/// before its text, such as the gutter, since tmux joins it to that blank.
/// The Markdown rows' tests use it too.
pub fn expectNoMarkOnRowBlanks(wrapped: []const u8, cols: u16) !void {
    const vt_emulator = @import("../../core/terminal/engine.zig");
    var rows = std.mem.splitScalar(u8, wrapped, '\n');
    while (rows.next()) |row| {
        var grid = try vt_emulator.Grid.init(std.testing.allocator, cols, 1);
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

/// Fails when `text` as an open last line draws other rows than once it is
/// closed. An open row can keep the spaces at its end, which draw nothing.
fn expectOpenDrawsAsClosed(text: []const u8, cols: u16) !void {
    const alloc = std.testing.allocator;
    const closed = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .closed)).bytes;
    defer alloc.free(closed);
    const open = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .open);
    defer alloc.free(open.bytes);
    var closed_rows = std.mem.splitScalar(u8, closed, '\n');
    var open_rows = std.mem.splitScalar(u8, open.bytes, '\n');
    while (closed_rows.next()) |closed_row| {
        const open_row = open_rows.next() orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(std.mem.trimEnd(u8, closed_row, " "), std.mem.trimEnd(u8, open_row, " "));
    }
    try std.testing.expectEqual(@as(?[]const u8, null), open_rows.next());
}

// Hand-written cases miss bugs that a seeded sweep of generated texts finds
// at once, so these checks run on generated texts at small widths, in a
// seeded test and in the `prose_wrap` fuzz target (RULES H8).

/// What a piece of a generated text draws: cells of its own, only blanks,
/// marks, only escapes, or a line break, with the marker the next line
/// starts with.
const ProseWrapPieceKind = enum { cells, blank, mark, escape, line_break };

/// The pieces that the prose wrap's generated texts are made of, one for
/// each choice: words, wide characters, blanks, marks, styles, links, a link
/// of only a mark, line breaks, and the markers a line can start with, as
/// Markdown writes them.
const prose_wrap_pieces = [_]struct { bytes: []const u8, kind: ProseWrapPieceKind }{
    .{ .bytes = "a", .kind = .cells },
    .{ .bytes = "bc", .kind = .cells },
    .{ .bytes = "def", .kind = .cells },
    .{ .bytes = "ghij", .kind = .cells },
    .{ .bytes = "klmnopq", .kind = .cells },
    .{ .bytes = "\u{65e5}", .kind = .cells },
    .{ .bytes = "\u{6f22}x", .kind = .cells },
    .{ .bytes = "\x1b[1mbc\x1b[22m", .kind = .cells },
    .{ .bytes = "\x1b]8;;https://a.example\x1b\\def\x1b]8;;\x1b\\", .kind = .cells },
    .{ .bytes = " ", .kind = .blank },
    .{ .bytes = "  ", .kind = .blank },
    .{ .bytes = "\t", .kind = .blank },
    .{ .bytes = "\u{301}", .kind = .mark },
    .{ .bytes = "\u{302}", .kind = .mark },
    .{ .bytes = "\u{200b}", .kind = .mark },
    .{ .bytes = "\x1b]8;;https://a.example\x1b\\\u{301}\x1b]8;;\x1b\\", .kind = .mark },
    .{ .bytes = "\x1b[1m", .kind = .escape },
    .{ .bytes = "\x1b[22m", .kind = .escape },
    .{ .bytes = "\x1b[31m", .kind = .escape },
    .{ .bytes = "\x1b[39m", .kind = .escape },
    .{ .bytes = "\x1b[0m", .kind = .escape },
    .{ .bytes = "\x1b]8;;https://a.example\x1b\\", .kind = .escape },
    .{ .bytes = "\x1b]8;;\x1b\\", .kind = .escape },
    .{ .bytes = "\n", .kind = .line_break },
    .{ .bytes = "\n\x1b[2m\u{2022} \x1b[22m", .kind = .line_break },
    .{ .bytes = "\n\x1b[2m\u{2502} \x1b[22m", .kind = .line_break },
    .{ .bytes = "\n\x1b[2m\u{2502} \x1b[22m\x1b[2m\u{2502} \x1b[22m", .kind = .line_break },
    .{ .bytes = "\n\x1b[2m[1] \x1b[22m", .kind = .line_break },
    .{ .bytes = "\n  ", .kind = .line_break },
    // The quote and list markers together, an ordered task, and a quoted
    // list item that a tick ended in after its bullet, whose restore is
    // each SGR of the line (FXC-4308).
    .{ .bytes = "\n\x1b[2m\u{2502} \x1b[22m\x1b[2m\u{2022} \x1b[22m", .kind = .line_break },
    .{ .bytes = "\n\x1b[2m\u{2502} \x1b[22m    \x1b[2m\u{2022} \x1b[22m", .kind = .line_break },
    .{ .bytes = "\n\x1b[2m12.\x1b[22m \x1b[2m\u{2610} \x1b[22m", .kind = .line_break },
    .{ .bytes = "\n\x1b[2m\u{2502} \x1b[22m\x1b[2m\u{2022}\x1b[0m\x1b[2m\x1b[22m\x1b[2m \x1b[22m", .kind = .line_break },
};

/// The marks in `prose_wrap_pieces`, which the text without marks leaves out.
const prose_wrap_marks = [_][]const u8{ "\u{301}", "\u{302}", "\u{200b}" };

/// The length of the mark of `prose_wrap_marks` that `bytes` starts with,
/// or 0 when it starts with none.
fn proseWrapMarkLen(bytes: []const u8) usize {
    for (prose_wrap_marks) |mark| if (std.mem.startsWith(u8, bytes, mark)) return mark.len;
    return 0;
}

/// The texts that one list of choices picks: `text`, one piece for each
/// choice; `markless`, the same without its marks; and `trimmed`, the same
/// without the blanks and marks that end each line. Each text ends with a
/// reset and a link's close, so none leaves a style or a link open.
const ProseWrapTexts = struct {
    text: std.ArrayList(u8) = .empty,
    markless: std.ArrayList(u8) = .empty,
    trimmed: std.ArrayList(u8) = .empty,
    /// Whether the text's last line has a tab after a space that follows a
    /// drawn character.
    last_line_tab_after_break: bool = false,

    fn deinit(self: *ProseWrapTexts, alloc: Allocator) void {
        self.text.deinit(alloc);
        self.markless.deinit(alloc);
        self.trimmed.deinit(alloc);
    }

    fn build(self: *ProseWrapTexts, alloc: Allocator, choices: []const u8) !void {
        // The pieces after a line's last cell, and their escapes alone,
        // which the trimmed text keeps when the line ends there.
        var held: std.ArrayList(u8) = .empty;
        defer held.deinit(alloc);
        var held_escapes: std.ArrayList(u8) = .empty;
        defer held_escapes.deinit(alloc);
        // Whether the line drew a character yet, and a space after one,
        // where the wrap can break. An open line ends a word at a tab where
        // the orphan rule does not, so the open line's rule
        // leaves out a text whose last line has a tab after such a space
        // until that is fixed. A marker's own space is no break.
        var line_draws = false;
        var line_breaks = false;
        for (choices) |choice| {
            const piece = prose_wrap_pieces[choice % prose_wrap_pieces.len];
            switch (piece.kind) {
                .cells => {
                    line_draws = true;
                },
                .blank => if (piece.bytes[0] == '\t') {
                    if (line_breaks) self.last_line_tab_after_break = true;
                } else {
                    if (line_draws) line_breaks = true;
                },
                .mark, .escape => {},
                .line_break => {
                    const marker = piece.bytes[1..];
                    const marker_draws = std.mem.trim(u8, marker, " ").len > 0;
                    line_draws = marker_draws;
                    line_breaks = false;
                    self.last_line_tab_after_break = false;
                },
            }
            try self.text.appendSlice(alloc, piece.bytes);
            var rest = piece.bytes;
            while (rest.len > 0) {
                const mark_len = proseWrapMarkLen(rest);
                if (mark_len == 0) try self.markless.append(alloc, rest[0]);
                rest = rest[@max(mark_len, 1)..];
            }
            switch (piece.kind) {
                .cells => {
                    try self.trimmed.appendSlice(alloc, held.items);
                    try self.trimmed.appendSlice(alloc, piece.bytes);
                    held.clearRetainingCapacity();
                    held_escapes.clearRetainingCapacity();
                },
                .blank, .mark => try held.appendSlice(alloc, piece.bytes),
                .escape => {
                    try held.appendSlice(alloc, piece.bytes);
                    try held_escapes.appendSlice(alloc, piece.bytes);
                },
                .line_break => {
                    try self.trimmed.appendSlice(alloc, held_escapes.items);
                    try self.trimmed.appendSlice(alloc, piece.bytes);
                    held.clearRetainingCapacity();
                    held_escapes.clearRetainingCapacity();
                },
            }
        }
        try self.trimmed.appendSlice(alloc, held_escapes.items);
        const end = "\x1b[0m\x1b]8;;\x1b\\";
        try self.text.appendSlice(alloc, end);
        try self.markless.appendSlice(alloc, end);
        try self.trimmed.appendSlice(alloc, end);
    }
};

/// The letters of `text` outside its escapes, in order.
fn proseWrapLetters(alloc: Allocator, text: []const u8) ![]u8 {
    var letters: std.ArrayList(u8) = .empty;
    errdefer letters.deinit(alloc);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(text, index), index + 1);
            continue;
        }
        if (std.ascii.isLower(text[index])) try letters.append(alloc, text[index]);
        index += 1;
    }
    return letters.toOwnedSlice(alloc);
}

/// Fails unless `text` as an open last line draws what it draws once closed,
/// which is `closed`: the rows before its last line byte for byte, and on
/// each row of its last line the start of the closed row's cells, since an
/// open line leaves out the words that a later word could still move. Past
/// the closed rows, it can draw only rows of an indent and a rail.
fn expectOpenDrawsClosedRows(alloc: Allocator, text: []const u8, cols: u16, closed: []const u8) !void {
    const open = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .open);
    defer alloc.free(open.bytes);
    errdefer std.debug.print("open rows {f}\n", .{std.zig.fmtString(open.bytes)});
    const finalized = open.finalized_prefix_bytes;
    try std.testing.expect(finalized <= closed.len);
    try std.testing.expectEqualStrings(closed[0..finalized], open.bytes[0..finalized]);
    var closed_rows = std.mem.splitScalar(u8, closed[finalized..], '\n');
    var open_rows = std.mem.splitScalar(u8, open.bytes[finalized..], '\n');
    while (open_rows.next()) |open_row| {
        const open_cells = try proseWrapCells(alloc, open_row);
        defer alloc.free(open_cells);
        const closed_row = closed_rows.next() orelse {
            // A space that ends an open row starts the row where the line's
            // next word goes, which draws only the row's indent and rail yet,
            // and the marks after that space, which the closed line drops.
            var rest = open_cells;
            while (rest.len > 0) {
                const drawn_len = if (std.mem.startsWith(u8, rest, "\u{2502}")) "\u{2502}".len else if (rest[0] == ' ') 1 else proseWrapMarkLen(rest);
                if (drawn_len == 0) return error.TestUnexpectedResult;
                rest = rest[drawn_len..];
            }
            continue;
        };
        const closed_cells = try proseWrapCells(alloc, closed_row);
        defer alloc.free(closed_cells);
        try std.testing.expect(std.mem.startsWith(u8, closed_cells, std.mem.trimEnd(u8, open_cells, " ")));
    }
}

/// `row` without its escapes.
fn proseWrapCells(alloc: Allocator, row: []const u8) ![]u8 {
    var cells: std.ArrayList(u8) = .empty;
    errdefer cells.deinit(alloc);
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, row, index, 0x1b)) |escape| {
        try cells.appendSlice(alloc, row[index..escape]);
        index = @max(display_width.ansiSequenceEnd(row, escape), escape + 1);
    }
    try cells.appendSlice(alloc, row[index..]);
    return cells.toOwnedSlice(alloc);
}

/// Fails unless the wrap of the text that `choices` pick, at `cols`, keeps
/// the prose wrap's rules: no row is wider than `cols`, no letter is lost,
/// each row closes the links it opens and, after a gutter, its styles, the
/// text as an open last line draws the closed rows (unless its last line has
/// a tab after a break), the marks make no row that the text
/// without them does not have, and the blanks and marks that end a line make
/// no row: the text takes the rows of the text without them.
fn expectProseWrapRules(alloc: Allocator, choices: []const u8, cols: u16) !void {
    var texts: ProseWrapTexts = .{};
    defer texts.deinit(alloc);
    try texts.build(alloc, choices);
    const text = texts.text.items;
    errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(text), cols });
    errdefer std.debug.print("choices {any}\n", .{choices});

    const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .closed)).bytes;
    defer alloc.free(wrapped);
    errdefer std.debug.print("rows {f}\n", .{std.zig.fmtString(wrapped)});
    var rows = std.mem.splitScalar(u8, wrapped, '\n');
    while (rows.next()) |row| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= cols);
        if (gutterWidth(cols) > 0) {
            var style: assistant_pacer.SgrState = .{};
            var index: usize = 0;
            while (std.mem.findScalarPos(u8, row, index, 0x1b)) |escape| {
                const end = @max(display_width.ansiSequenceEnd(row, escape), escape + 1);
                const sequence = row[escape..end];
                if (sequence.len > 2 and sequence[1] == '[' and sequence[sequence.len - 1] == 'm') style.apply(sequence);
                index = end;
            }
            try std.testing.expect(!style.isActive());
        }
    }
    try expectRowsCloseLinks(wrapped);

    const letters = try proseWrapLetters(alloc, text);
    defer alloc.free(letters);
    const drawn_letters = try proseWrapLetters(alloc, wrapped);
    defer alloc.free(drawn_letters);
    try std.testing.expectEqualStrings(letters, drawn_letters);

    if (!texts.last_line_tab_after_break) try expectOpenDrawsClosedRows(alloc, text, cols, wrapped);

    const markless_wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, texts.markless.items, cols, null, .closed)).bytes;
    defer alloc.free(markless_wrapped);
    errdefer std.debug.print("rows without marks {f}\n", .{std.zig.fmtString(markless_wrapped)});
    try std.testing.expect(std.mem.count(u8, wrapped, "\n") <= std.mem.count(u8, markless_wrapped, "\n"));

    const trimmed_wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, texts.trimmed.items, cols, null, .closed)).bytes;
    defer alloc.free(trimmed_wrapped);
    errdefer std.debug.print("rows without the blanks and marks that end lines {f}\n", .{std.zig.fmtString(trimmed_wrapped)});
    try std.testing.expectEqual(std.mem.count(u8, trimmed_wrapped, "\n"), std.mem.count(u8, wrapped, "\n"));
}

test "the prose wrap keeps its rules for seeded texts of words, blanks, marks, styles, and links" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5687);
    const random = prng.random();
    var choices: [40]u8 = undefined;
    for (0..600) |_| {
        const len = random.intRangeAtMost(usize, 1, choices.len);
        random.bytes(choices[0..len]);
        for ([_]u16{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 16, 20, 24 }) |cols| try expectProseWrapRules(alloc, choices[0..len], cols);
    }
}

/// The most bytes the `prose_wrap` fuzz target reads: a width, then the
/// choices of the text's pieces.
const max_prose_wrap_fuzz_bytes = 64;

test "the prose wrap keeps its rules on fuzzed texts of words, blanks, marks, styles, and links" {
    try std.testing.fuzz({}, fuzzProseWrap, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x03\x08\x00\x04",
            "\x04\x15\x0a\x00\x05\x08\x06",
            "\x05\x16\x0a\x08\x01\x03\x08\x04",
            "\x02\x12\x03\x00\x13\x08\x04\x11",
            "\x07\x03\x0d\x04\x0e\x08\x05\x0b\x01\x08\x06",
            "\x01\x18\x0a\x02\x03\x14\x09\x04",
            // `ghij ghij def` at 11 columns: the closed line moves its second
            // to last word down with its last (`orphanWrapAtSpace`), so the
            // open line holds that word back.
            "\x0a\x03\x09\x03\x09\x02",
            // At 16 columns a reflow moved `defbc` and the tab after it down
            // with the tab's old width, but only in the text without marks,
            // so that text took fewer rows.
            "\x0f\x0a\x4f\x51\xce\xf6\x46\x28\x1d\xb8\x75\x27\x63\x42\x34\x42\xf2\x04\x51\x3c\x19\x9c\x0e\x7d\xcd\xcc\xd6\x2a\x25\xd1\x8c\xe1\x5f\x85",
            // At 24 columns a line starts with marks, then a space and `bc`,
            // so it took no prose indent where the text without marks took
            // one, and its tab stops moved.
            "\x17\x15\xaf\xfa\xfb\xbf\x1e\xa1\x59\x5e\xf1\xab\xe2\x5a\x1e\xbd\xe7\xa2\x30\x57\x12\x64\xd2\xe7\x51\x0f\x87\xd9\xd7\x9a\x1e\x8a\xd5\xa7\x7c\xb2\xea\x0b\x3a\x92\x12\x61\xa7\x78\x50\x45\xec\x28\xe3\x43\x39\x1c",
            // At 9 columns a line starts with four spaces, a mark, and two
            // spaces, so it took a prose indent of 4 where the text without
            // marks took 6. That leaves no room for a wide character, so the
            // text without marks dropped its indent there and took fewer
            // rows.
            "\x08\x44\xf1\xf1\x68\xe0\xf7\x61\xc1\x08\x05\x68\xe0\xf7\x61\xc1\x08\x05\x4a\x58\x26\x4f\x57\x56\x28\x50\x1a\xc9\x37\x44\x67\x58\xd9\x9b\x0d\xd5\x7e\xd9\x48\x21\x9a\x84\xc6\x4f\x13\xc0\x44\xce\x98\xf3\xc8\x4c\xe4\xbd\xfa\x3f\x45\xb9\xfb\xde",
            // At 8 columns a quote line's text is spaces, a tab that draws
            // no space, a mark, and a word that does not fit. The reflow at
            // the spaces took the mark but not the tab before it, so the text
            // with marks and the text without them broke the row in other
            // places.
            "\x07\xb7\x86\xe3\x92\x09\x25\xba\x0a\xb5\xa0\x49\xb5\x32\xb8\xd8\x89\xee\xe0\x61\x67\x19\x43\xf2\xb9\xf7\x04\x97\x82\x14\x5e\x12\x61\xb1\xb2\x28\xed\x7b\x36\x91",
            // At 24 columns a line ends with a space and a tab after its last
            // word. The orphan rule reads no such tab as one more word, so it
            // moves a word where the text without them moves one.
            "\x17\x03\x09\xf3\x03\x09\xf3\x77\x03\x09\xf3\x03\x09\xf3",
            // At 21 columns the text without marks moved a word down with the
            // line's last word, a tab and `\u{6f22}x`, which then did not fit
            // after all. The text read a mark after the last space as one
            // more word and moved none, so it took one row fewer.
            "\xec\xcb\x94\xf1\x00\x63\xec\xcb\x94\xf1\xd6\x40\x7d\x83\xad\x93",
            // At 8 columns a line starts with blanks that give it a prose
            // indent too wide for the row, so its rows after the first draw
            // none, but the reflows measured them with it and moved no word.
            // The text with marks among the blanks takes no indent, so the
            // two broke their rows in other places.
            "\xf7\x0a\x27\x2d\x27\x66\x43\x40\x43\x8a\x47\xb0\xda\x04\xd5\x40\x43\x8a\x47\xb0\xda\x04\x15\xb0\xda\x04\x15\x84\x40\x2e\x40\x43\x8a\x47\xb0\xda\x04\xd5\x40\x43\x8a\x47\xb0\xda\x04\x15\x84\x40\x2e\xb8\x12\x95\x31\x3d\x93\x15\x81\x42\x95\xf7\x0a",
            // At 5 columns a list item's text is two spaces, a mark, and a
            // wide character. Once the orphan rule measured the row by that
            // character, the closed line drew it right after the gutter, but
            // the open line's wrap at the second space still drew the item's
            // indent first and then moved the character on.
            "\x04\x15\x0a\x00\x05\x08\x06\x6b\xa9\xb8\xd8\xd0",
        }) ++ @import("fuzz_corpus").prose_wrap.*),
    });
}

test "every saved input of the prose_wrap fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").prose_wrap, max_prose_wrap_fuzz_bytes);
}

/// Reads fuzzed bytes as a width from 1 to 24 columns and the choices of a
/// text's pieces, and checks the prose wrap's rules on that text.
fn fuzzProseWrap(_: void, smith: *std.testing.Smith) !void {
    var input: [max_prose_wrap_fuzz_bytes]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    if (bytes.len == 0) return;
    try expectProseWrapRules(std.testing.allocator, bytes[1..], 1 + bytes[0] % 24);
}

const MarksCase = struct { text: []const u8, cols: u16, want: []const u8 };

fn expectMarksCase(case: MarksCase) !void {
    const alloc = std.testing.allocator;
    const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, .closed)).bytes;
    defer alloc.free(wrapped);
    try std.testing.expectEqualStrings(case.want, wrapped);
    try expectNoMarkOnRowBlanks(wrapped, case.cols);
    try expectOpenDrawsAsClosed(case.text, case.cols);
}

test "a line whose marker does not fit makes no row of only the zero-width characters after it" {
    for ([_]MarksCase{
        .{ .text = "\x1b[2m[1] \x1b[22m\u{200b}  abc", .cols = 4, .want = "  ab\n  c" },
        .{ .text = "\x1b[2m  \x1b[22m\u{301}  abc", .cols = 4, .want = "  ab\n  c" },
        // The blanks found again after the marker are none, since the tab
        // fits the row, and they do not take the place of the tab and the
        // mark that the line's start found, so the mark draws on no blank
        // cell of the tab and starts no row.
        .{ .text = "\x1b[2m[1] \x1b[22m\t\u{301}abc", .cols = 1, .want = "a\nb\nc" },
        .{ .text = "\x1b[2m[1] \x1b[22m\t\u{301}abc", .cols = 2, .want = " a\n b\n c" },
        .{ .text = "\x1b[2m[1] \x1b[22m\t\u{301}abc", .cols = 3, .want = "  a\n  b\n  c" },
        .{ .text = "\x1b[2m[1] \x1b[22m\t\u{301}abc", .cols = 4, .want = "  ab\n  c" },
        .{ .text = "\x1b[2m[1] \x1b[22m\t\u{301}abc", .cols = 5, .want = "  abc" },
        .{ .text = "\x1b[2m[1] \x1b[22m\t\u{301}abc", .cols = 6, .want = "  abc" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        try expectMarksCase(case);
    }
}

test "a wrap at a break drops the zero-width characters after its spaces with them" {
    for ([_]MarksCase{
        .{ .text = "ab \u{301} c", .cols = 5, .want = "  ab\n  c" },
        .{ .text = "a  \u{301}c", .cols = 4, .want = "  a\n  c" },
        .{ .text = "ab \u{301}c", .cols = 5, .want = "  ab\n  c" },
        .{ .text = "ab \x1b[1m\u{301}c\x1b[22m", .cols = 5, .want = "  ab\n  \x1b[1mc\x1b[22m" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        try expectMarksCase(case);
    }
    // While the line is open its last words wait, so only the closed rows.
    const alloc = std.testing.allocator;
    const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "x a \u{200b} bc", 8, null, .closed)).bytes;
    defer alloc.free(wrapped);
    try std.testing.expectEqualStrings("  x a\n  bc", wrapped);
    try expectNoMarkOnRowBlanks(wrapped, 8);
}

test "a wrap at a break drops the tabs after its spaces and the marks after them" {
    for ([_]MarksCase{
        // The wrap at a space that does not fit.
        .{ .text = "a \t\u{301}b", .cols = 3, .want = "  a\n  b" },
        .{ .text = "a \t\t\u{301}b", .cols = 3, .want = "  a\n  b" },
        .{ .text = "a \t \u{301}b", .cols = 3, .want = "  a\n  b" },
        .{ .text = "a \t\x1b[1m\u{301}b\x1b[22m", .cols = 3, .want = "  a\n  \x1b[1mb\x1b[22m" },
        // The orphan rule's wrap that keeps no space.
        .{ .text = "a  \t\u{301}c", .cols = 4, .want = "  a\n  c" },
        // The reflow at a break when the word after the tab does not fit.
        .{ .text = "ab \t\u{301}cd", .cols = 7, .want = "  ab\n  cd" },
        .{ .text = "ab \t\u{301}cd", .cols = 9, .want = "  ab\n  cd" },
        .{ .text = "aaaa \t\u{301}bbbb", .cols = 10, .want = "  aaaa\n  bbbb" },
        // A tab at the row's last column draws no space, and still goes
        // with the break: the reflow does not draw it again.
        .{ .text = "aaaaaa \tbb", .cols = 10, .want = "  aaaaaa\n  bb" },
        .{ .text = "aaaaaa \t\u{301}bb", .cols = 10, .want = "  aaaaaa\n  bb" },
        // A tab with no mark after it goes too, so the row starts at the word.
        .{ .text = "a  \tc", .cols = 4, .want = "  a\n  c" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        try expectMarksCase(case);
    }
    // While the line is open its last words wait, so only the closed rows.
    const alloc = std.testing.allocator;
    const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "x a \t\u{200b}bc", 8, null, .closed)).bytes;
    defer alloc.free(wrapped);
    try std.testing.expectEqualStrings("  x a\n  bc", wrapped);
    try expectNoMarkOnRowBlanks(wrapped, 8);
}

test "the zero-width characters after the blanks that start a line go with them" {
    for ([_]MarksCase{
        .{ .text = "  \u{301}def", .cols = 4, .want = "  de\n  f" },
        .{ .text = "\u{200b} \u{301}abc", .cols = 3, .want = "  a\n  b\n  c" },
        .{ .text = "\u{301}def", .cols = 4, .want = "  de\n  f" },
        .{ .text = "\u{301}def", .cols = 20, .want = "  def" },
        .{ .text = "\u{200b}  abc", .cols = 20, .want = "    abc" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        try expectMarksCase(case);
    }
    // A mark on a space of the line's own stays, and a line of only marks
    // keeps its row and them.
    const alloc = std.testing.allocator;
    const kept = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "  \u{301}def\n\u{200b}\nx", 20, null, .closed)).bytes;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("    \u{301}def\n  \u{200b}\n  x", kept);
}

test "a line whose start drops its indent gives no row an indent" {
    for ([_]MarksCase{
        .{ .text = "  \u{200b}   abcdef", .cols = 7, .want = "  abcde\n  f" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        try expectMarksCase(case);
    }
    // A line that keeps its indent's spaces keeps the indent on every row.
    const alloc = std.testing.allocator;
    const kept = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "  ab cdefg", 9, null, .closed)).bytes;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("    ab\n    cdefg", kept);
}

test "the marks after a character read the escapes before it once" {
    const alloc = std.testing.allocator;
    var checks: [2]usize = undefined;
    for ([_]usize{ 100, 1000 }, 0..) |marks, index| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try text.appendSlice(alloc, "word ");
        for (0..200) |_| try text.appendSlice(alloc, "\x1b[3m");
        try text.append(alloc, 'x');
        for (0..marks) |_| try text.appendSlice(alloc, "\u{301}");
        const before = test_escape_checks;
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 80, null, .closed)).bytes;
        alloc.free(wrapped);
        checks[index] = test_escape_checks - before;
    }
    errdefer std.debug.print("{d} escape checks for 100 marks, {d} for 1000\n", .{ checks[0], checks[1] });
    try std.testing.expectEqual(checks[0], checks[1]);
}

test "the zero-width characters after a line's last break go with it past a tab" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, want: []const u8 };
    for ([_]Case{
        .{ .text = "abc \t\u{200b}", .cols = 5, .want = "  abc" },
        .{ .text = "abc   \t\u{200b}\t", .cols = 5, .want = "  abc" },
        .{ .text = "abc \t\u{301} \t\u{200b}\ndef", .cols = 5, .want = "  abc\n  def" },
        .{ .text = "abcd \t\u{200b}", .cols = 3, .want = "  a\n  b\n  c\n  d" },
        // A rest of only blanks goes too.
        .{ .text = "abc \t ", .cols = 5, .want = "  abc" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, .closed)).bytes;
        defer alloc.free(wrapped);
        try std.testing.expectEqualStrings(case.want, wrapped);
        try expectNoMarkOnRowBlanks(wrapped, case.cols);
    }
    // A tab that a character follows starts the next row, as before.
    const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "abc \tx", 5, null, .closed)).bytes;
    defer alloc.free(wrapped);
    try std.testing.expect(std.mem.findScalar(u8, wrapped, '\n') != null);
}

test "the rest-of-line scans read a long run of spaces and tabs once" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ " \t", " \t\x1b[3m", " \t\u{301}" }) |unit| {
        for ([_]u16{ 12, 40 }) |cols| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(alloc);
            try text.appendSlice(alloc, "word");
            for (0..4000) |_| try text.appendSlice(alloc, unit);
            try text.append(alloc, 'x');
            const before = test_rest_of_line_steps;
            const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, cols, null, .closed)).bytes;
            defer alloc.free(wrapped);
            const steps = test_rest_of_line_steps - before;
            errdefer std.debug.print("unit {f} at {d} columns: {d} steps for {d} bytes\n", .{ std.zig.fmtString(unit), cols, steps, text.items.len });
            try std.testing.expect(std.mem.endsWith(u8, wrapped, "x"));
            try std.testing.expect(steps <= 2 * text.items.len);
        }
    }
}

// The bytes that a rest-of-line scan reads count
// as work, so a key pressed during a long scan stops the wrap there, not
// after the wrap has read the run again on later rows (RULES H3).
test "a pending key stops the wrap at a long rest-of-line scan" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        unit_reads_at_poll: ?usize = null,

        fn pending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.unit_reads_at_poll == null) self.unit_reads_at_poll = display_width.unitReadsForTest();
            return true;
        }
    };
    // More blanks than the checkpoint's work between two polls, after the
    // first space that does not fit.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendSlice(alloc, "abcdefghij");
    for (0..2 * build_checkpoint.work_quota) |_| try text.appendSlice(alloc, " \t");
    try text.append(alloc, 'x');
    var probe = Probe{};
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.pending);
    const before = display_width.unitReadsForTest();
    if (wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, 12, &checkpoint, .closed)) |out| {
        alloc.free(out.bytes);
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.InputPending, err);
    const reads = probe.unit_reads_at_poll.? - before;
    errdefer std.debug.print("the first poll came after {d} unit reads\n", .{reads});
    // The row's own characters and the space that does not fit.
    try std.testing.expect(reads < 64);
}

/// Fails when a row of `wrapped` ends inside a link: each row closes the
/// links it opens, so no text on the next row joins them.
fn expectRowsCloseLinks(wrapped: []const u8) !void {
    var rows = std.mem.splitScalar(u8, wrapped, '\n');
    while (rows.next()) |row| {
        var link: ?[]const u8 = null;
        link_rows.updateLink(row, &link);
        try std.testing.expect(link == null);
    }
}

// The check reads OSC 8 with `link_rows`, the one parser (RULES A4), so it reads
// a link to `\` as a link, not as a close.
test "the check that each row closes its links fails on a row that ends inside a link" {
    for ([_][]const u8{
        "a\x1b]8;;https://e.x\x1b\\b",
        "a\x1b]8;;https://e.x\x07b",
        "a\x1b]8;id=1;https://e.x\x1b\\b\x1b]8;id=1;\x1b\\\nc\x1b]8;;https://e.x\x07d",
        "a\x1b]8;;\\\x1b\\b",
    }) |wrapped| {
        errdefer std.debug.print("rows {f}\n", .{std.zig.fmtString(wrapped)});
        try std.testing.expectError(error.TestUnexpectedResult, expectRowsCloseLinks(wrapped));
    }
    for ([_][]const u8{
        "a\x1b]8;;https://e.x\x1b\\b\x1b]8;;\x1b\\",
        "a\x1b]8;;https://e.x\x07b\x1b]8;;\x07\nc",
        "a\x1b]8;id=1;https://e.x\x1b\\b\x1b]8;id=1;\x1b\\\n\x1b]8;;\\\x1b\\c\x1b]8;;\x1b\\",
    }) |wrapped| {
        errdefer std.debug.print("rows {f}\n", .{std.zig.fmtString(wrapped)});
        try expectRowsCloseLinks(wrapped);
    }
}

test "a link of only zero-width characters after a space opens on no row" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "\u{301}", "\u{200b}" }) |mark| {
        const text = try std.mem.concat(alloc, u8, &.{ "aaa \x1b]8;;https://e.x\x1b\\", mark, "\x1b]8;;\x1b\\bbbbbb ccc ddd eee" });
        defer alloc.free(text);
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(text)});
        const at8 = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, 8, null, .closed)).bytes;
        defer alloc.free(at8);
        try std.testing.expectEqualStrings("  aaa\n  bbbbbb\n  ccc\n  ddd\n  eee", at8);
        for (1..21) |cols_usize| {
            const cols: u16 = @intCast(cols_usize);
            errdefer std.debug.print("at {d} columns\n", .{cols});
            const closed = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .closed)).bytes;
            defer alloc.free(closed);
            const open = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .open);
            defer alloc.free(open.bytes);
            const plain = try wrapAssistantTextWithBaseGutter(alloc, text, cols, 0, .kept, .prose, null, null, null, .closed, null);
            defer alloc.free(plain);
            for ([_][]const u8{ closed, open.bytes, plain }) |wrapped| {
                errdefer std.debug.print("rows {f}\n", .{std.zig.fmtString(wrapped)});
                try expectRowsCloseLinks(wrapped);
                // The link draws no cell, so no row opens it.
                try std.testing.expect(std.mem.find(u8, wrapped, "https://e.x") == null);
            }
        }
    }
}

test "a mark that only tabs come before at a line's text start goes with them" {
    for ([_]MarksCase{
        .{ .text = "\t\u{301}abc", .cols = 4, .want = "  ab\n  c" },
        .{ .text = "\t\u{301}abc", .cols = 12, .want = "  abc" },
        .{ .text = "\t\t\u{301}abc", .cols = 12, .want = "  abc" },
        // At the row's last column the tab moves no column, so the mark
        // after it would join the gutter. No style
        // is open, so the row writes no close either.
        .{ .text = "\u{200b}\t\u{301}\x1b[22mx", .cols = 3, .want = "  x" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        const alloc = std.testing.allocator;
        const wrapped = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, .closed)).bytes;
        defer alloc.free(wrapped);
        try std.testing.expectEqualStrings(case.want, wrapped);
        try expectNoMarkOnRowBlanks(wrapped, case.cols);
    }
    // A mark after a space of the line's own marks that space and stays, and
    // a tab with no mark after it keeps its columns.
    const alloc = std.testing.allocator;
    const kept = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "\t \u{301}abc", 12, null, .closed)).bytes;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("         \u{301}abc", kept);
    const tab = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, "\tabc", 12, null, .closed)).bytes;
    defer alloc.free(tab);
    try std.testing.expectEqualStrings("        abc", tab);
}

test "a mark that only tabs come before at a wrapped marker's text start goes with them" {
    const alloc = std.testing.allocator;
    const rail = "\x1b[2m\u{2502} \x1b[22m";
    for ([_][]const u8{
        rail ++ rail,
        rail,
        "\x1b[2m\u{2022} \x1b[22m",
        // A footnote's continuation indent.
        "\x1b[2m    \x1b[22m",
    }) |marker| for ([_][]const u8{ "\u{301}", "\u{200b}" }) |mark| {
        const text = try std.mem.concat(alloc, u8, &.{ marker, "\t", mark, "abc" });
        defer alloc.free(text);
        const without = try std.mem.concat(alloc, u8, &.{ marker, "abc" });
        defer alloc.free(without);
        for (1..9) |cols_usize| {
            const cols: u16 = @intCast(cols_usize);
            errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(text), cols });
            const closed = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .closed)).bytes;
            defer alloc.free(closed);
            errdefer std.debug.print("rows {f}\n", .{std.zig.fmtString(closed)});
            try expectNoMarkOnRowBlanks(closed, cols);
            const want = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, without, cols, null, .closed)).bytes;
            defer alloc.free(want);
            try std.testing.expect(std.mem.count(u8, closed, "\n") <= std.mem.count(u8, want, "\n"));
            const open = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, null, .open);
            defer alloc.free(open.bytes);
            errdefer std.debug.print("open rows {f}\n", .{std.zig.fmtString(open.bytes)});
            try expectNoMarkOnRowBlanks(open.bytes, cols);
        }
    };
}

// The scan that drops the marks after an orphan wrap's space steps over an
// escape among them, so the marks after it do not stay and start the next
// row on its gutter.
test "an orphan wrap drops the marks after its space past an escape among them" {
    try expectMarksCase(.{ .text = "a  \u{301}\x1b[1m\u{302}c\x1b[22m", .cols = 4, .want = "  a\n  \x1b[1mc\x1b[22m" });
}

test "the retention map's points stay in order when a row's last run with marks is cut" {
    const alloc = std.testing.allocator;
    // The word after the space is not the line's last, so no orphan rule
    // moves a word, and the plain wrap cuts the run. The run, a space and
    // three marks, is longer than the line break and the gutter that start
    // the next row, so a point left in it would come after that row's first
    // points.
    var map = try retentionSourceMap(alloc, "ab \u{301}\u{302}\u{303} cd ef", 5);
    defer map.deinit(alloc);
    var previous: RetentionSourceMap.Point = .{ .source = 0, .rendered = 0 };
    for (map.points.items) |point| {
        errdefer std.debug.print("point {any} after {any}\n", .{ point, previous });
        try std.testing.expect(point.source >= previous.source);
        try std.testing.expect(point.rendered >= previous.rendered);
        previous = point;
    }
}

/// Fails unless the characters that `wrapped` draws, other than spaces and
/// line breaks, are `want`.
fn expectDrawsText(wrapped: []const u8, want: []const u8) !void {
    const alloc = std.testing.allocator;
    var drawn: std.ArrayList(u8) = .empty;
    defer drawn.deinit(alloc);
    var i: usize = 0;
    while (i < wrapped.len) {
        if (wrapped[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(wrapped, i);
            if (end <= i) return error.TestUnexpectedResult;
            i = end;
            continue;
        }
        if (wrapped[i] != ' ' and wrapped[i] != '\n') try drawn.append(alloc, wrapped[i]);
        i += 1;
    }
    try std.testing.expectEqualStrings(want, drawn.items);
}

test "a footnote or definition prefix after a line's own blanks, marks, or text keeps its text" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, plain: []const u8, prose: []const u8 };
    for ([_]Case{
        // The tab and the mark still go, so no mark draws on a blank. The
        // prefix's last space, which does not fit, goes with the break, and
        // the escape after it makes no row either.
        .{ .text = "\t\u{301}\x1b[2m[1] \x1b[22m", .cols = 2, .plain = "\x1b[2m[1\x1b[0m\n\x1b[2m] \x1b[22m", .prose = " \x1b[2m[\x1b[0m\n \x1b[2m1\x1b[0m\n \x1b[2m]\x1b[22m" },
        .{ .text = "\t\u{301}\x1b[2m[1] \x1b[22m", .cols = 3, .plain = "\x1b[2m[1]\x1b[22m", .prose = "  \x1b[2m[\x1b[0m\n  \x1b[2m1\x1b[0m\n  \x1b[2m]\x1b[22m" },
        .{ .text = "\t\u{301}\x1b[2m[1] \x1b[22m", .cols = 4, .plain = "\x1b[2m[1] \x1b[22m", .prose = "  \x1b[2m[1\x1b[0m\n  \x1b[2m] \x1b[22m" },
        .{ .text = "a\n\t\u{301}\x1b[2m[1] \x1b[22m", .cols = 4, .plain = "a\n\x1b[2m[1] \x1b[22m", .prose = "  a\n  \x1b[2m[1\x1b[0m\n  \x1b[2m] \x1b[22m" },
        // Escapes alone before a marker leave it at the line's start, and a
        // marker at the next line's start still goes when it does not fit.
        .{ .text = "\x1b[1m\x1b[2m[1] \x1b[22mab", .cols = 4, .plain = "\x1b[1mab", .prose = "  \x1b[1mab" },
        .{ .text = "a\n\x1b[2m[1] \x1b[22mbc", .cols = 4, .plain = "a\nbc", .prose = "  a\n  bc" },
        // A line has one marker: after the wrap leaves one out, the same
        // bytes again are the line's text.
        .{ .text = "\x1b[2m[1] \x1b[22m\x1b[2m[2] \x1b[22m", .cols = 4, .plain = "\x1b[2m[2] \x1b[22m", .prose = "  \x1b[2m[2\x1b[0m\n  \x1b[2m] \x1b[22m" },
        // A definition's prefix after a tab, after text, or after a prefix
        // that the wrap left out is the line's text too. Its spaces draw, or
        // go with a break, and the words on each side of it stay apart.
        .{ .text = "\t\x1b[2m  \x1b[22mbc", .cols = 2, .plain = " \x1b[2m \x1b[0m\n\x1b[2m\x1b[22mbc", .prose = " \x1b[2m \x1b[0m\n \x1b[2m\x1b[22mb\n c" },
        .{ .text = "a\x1b[2m  \x1b[22mbc", .cols = 2, .plain = "a\x1b[2m\x1b[0m\n\x1b[2m\x1b[22mbc", .prose = " a\x1b[2m\x1b[0m\n \x1b[2m\x1b[22mb\n c" },
        .{ .text = "\x1b[2m  \x1b[22m\x1b[2m  \x1b[22mbc", .cols = 4, .plain = "\x1b[2m  \x1b[22m\x1b[2m  \x1b[22m\n  bc", .prose = "  \x1b[2m  \x1b[22m\n  bc" },
        // A control byte of the line's own is not an escape, so a prefix
        // after it is text.
        .{ .text = "\x07\x1b[2m[1] \x1b[22mbc", .cols = 4, .plain = "\x07\x1b[2m[1]\x1b[0m\n\x1b[2m\x1b[22mbc", .prose = "  \x1b[2m[1\x1b[0m\n  \x1b[2m]\x1b[0m\n  \x1b[2m\x1b[22mbc" },
        // A carriage return starts a line, as a line feed does, so a marker
        // after it that does not fit still goes.
        .{ .text = "a\r\x1b[2m[1] \x1b[22mbc", .cols = 4, .plain = "a\rbc", .prose = "  a\r  bc" },
    }) |case| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), case.cols });
        const plain = try wrapAssistantTextWithBaseGutter(alloc, case.text, case.cols, 0, .kept, .prose, null, null, null, .closed, null);
        defer alloc.free(plain);
        try std.testing.expectEqualStrings(case.plain, plain);
        const prose = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, case.cols, null, .closed)).bytes;
        defer alloc.free(prose);
        try std.testing.expectEqualStrings(case.prose, prose);
    }
    // No visible character goes, in either wrap, at any width. An open line
    // holds back its last word, which a later byte could still change, and
    // after the prefix's last space, when it does not fit, starts the row
    // where a next word would go, which the closed line does not draw, so
    // the open line draws the start of each closed row.
    for ([_]struct { text: []const u8, want: []const u8 }{
        .{ .text = "\t\u{301}\x1b[2m[1] \x1b[22m", .want = "[1]" },
        .{ .text = "a\n\t\u{301}\x1b[2m[1] \x1b[22m", .want = "a[1]" },
        .{ .text = "\t\u{301}\x1b[2m[1] \x1b[22mab", .want = "[1]ab" },
        .{ .text = "\u{301}   \x1b[2m[1] \x1b[22m", .want = "[1]" },
        .{ .text = "\t\x1b[2m[1] \x1b[22m", .want = "[1]" },
        .{ .text = "   \x1b[2m[1] \x1b[22m", .want = "[1]" },
        // The plain wrap starts no row with a gutter, so its row counts no
        // cell after visible text, and only the line's start tells the
        // prefix after the text from a marker.
        .{ .text = "a\x1b[2m[1] \x1b[22m", .want = "a[1]" },
    }) |case| {
        var cols: u16 = 1;
        while (cols <= 12) : (cols += 1) {
            errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(case.text), cols });
            const plain = try wrapAssistantTextWithBaseGutter(alloc, case.text, cols, 0, .kept, .prose, null, null, null, .closed, null);
            defer alloc.free(plain);
            try expectDrawsText(plain, case.want);
            const prose = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.text, cols, null, .closed)).bytes;
            defer alloc.free(prose);
            try expectDrawsText(prose, case.want);
            try expectNoMarkOnRowBlanks(prose, cols);
            try expectOpenDrawsClosedRows(alloc, case.text, cols, prose);
        }
    }
}

test "long reply burst: bulk ASCII wrap matches per-unit wrap byte-for-byte on seeded texts" {
    const alloc = std.testing.allocator;
    const pieces = [_][]const u8{
        "Line 0: the quick brown fox jumps over the lazy dog",
        "word",
        "superlongunbreakableword1234567890",
        " ",
        "  ",
        "\n",
        "\t",
        "- item ",
        "\x1b[1mbold\x1b[0m",
        "\x1b[36mcode\x1b[0m",
        "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\",
        "#\u{fe0f}\u{20e3}",
        "\u{65e5}\u{301}",
        "• ",
    };
    var prng = std.Random.DefaultPrng.init(0x51a7_2424);
    const random = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);

    for (0..1000) |_| {
        text.clearRetainingCapacity();
        for (0..random.intRangeAtMost(usize, 1, 20)) |_| {
            try text.appendSlice(alloc, pieces[random.uintLessThan(usize, pieces.len)]);
        }
        const cols = random.intRangeAtMost(u16, 4, 80);

        test_ascii_bulk_wrap = false;
        const slow = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, cols, null, .closed)).bytes;
        defer alloc.free(slow);

        test_ascii_bulk_wrap = true;
        const fast = (try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text.items, cols, null, .closed)).bytes;
        defer alloc.free(fast);

        errdefer std.debug.print("mismatch at cols={d} text={f}\n", .{ cols, std.zig.fmtString(text.items) });
        try std.testing.expectEqualStrings(slow, fast);
    }
}
