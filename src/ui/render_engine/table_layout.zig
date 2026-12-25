//! Chooses how a table fits a width, and the column widths of a grid: a boxed
//! grid when every column can keep its words whole inside the frame, then a
//! borderless grid, then cards. It reads only its arguments, so the same table
//! and width always give the same layout.
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const build_checkpoint = @import("build_checkpoint.zig");
const line_break = @import("../../core/agent/presentation/payload.zig").table_cell_line_break;

/// A word up to this many cells is never split: no column's kept word is
/// capped below it, and a path, URL, or hash column keeps at least this many
/// cells. A longer token may break at its marks, then anywhere.
pub const whole_word_cells: usize = 16;

/// A column never gets fewer cells than this unless its widest cell is
/// narrower, so one row of a cell shows at least this much of a token
/// (`text_utils.min_secret_cell_piece_bytes` relies on it).
pub const min_column_cells: usize = 3;

/// A token at least this many cells wide reads as a path, URL, or hash.
const long_token_cells: usize = 20;

/// Marks a word may break after, so `src/ui/`, `github-`, `not_`, and `a,`
/// end a line instead of a cut inside a name.
pub const token_break_marks = "/-_,";

/// Marks that stay with the word they close instead of starting a line alone.
pub const closing_punctuation = ",.;:)]}!?";

pub const Layout = enum {
    /// `│ a │ b │` inside a frame.
    boxed,
    /// Columns two cells apart, with a rule under the header.
    borderless,
    /// Each row as `Label: value` fields.
    cards,
};

pub const Column = struct {
    /// Width of the widest cell on one line.
    natural: usize = 0,
    /// Width of the widest run between spaces.
    word: usize = 0,
    /// Width of the widest run that may not break (`longestPiece`).
    piece: usize = 0,
    /// Words in body cells, and how many of them are at least `long_token_cells` wide.
    body_words: usize = 0,
    long_words: usize = 0,

    /// `cell` starts a new line at each `line_break`. The bytes each step of
    /// its passes over the cell reads, and each line, count as work for
    /// `checkpoint`, so a pending key stops a huge cell (RULES H3).
    pub fn addCell(column: *Column, cell: []const u8, is_body: bool, checkpoint: ?*build_checkpoint.BuildCheckpoint) !void {
        const words = try countedCellWords(cell, checkpoint);
        var lines = std.mem.splitScalar(u8, cell, line_break);
        while (lines.next()) |line| {
            // A line counts also when it is empty, so a cell of many line
            // breaks counts each of them.
            try build_checkpoint.tick(checkpoint);
            column.natural = @max(column.natural, try countedVisibleWidth(line, checkpoint));
        }
        column.word = @max(column.word, words.longest);
        column.piece = @max(column.piece, words.longest_piece);
        if (is_body) {
            column.body_words += words.count;
            column.long_words += words.long;
        }
    }

    /// The narrowest width that keeps every piece up to `whole_word_cells`
    /// whole, and never below `min_column_cells` unless the column is narrower.
    pub fn need(column: Column) usize {
        const kept = @max(@min(column.piece, whole_word_cells), min_column_cells);
        return @min(kept, column.natural);
    }

    /// Paths, URLs, and hashes make up at least half of the body words.
    fn tokenHeavy(column: Column) bool {
        return column.long_words > 0 and column.long_words * 2 >= column.body_words;
    }
};

/// Cells between two columns of a borderless grid. `/trace` finds the pieces of
/// a secret that a column wraps by splitting a row at every gap of
/// `text_utils.column_gap_spaces` or more spaces, so this gap is at least that.
pub const borderless_gap_cells: usize = 2;

/// Cells the boxed frame takes around `count` columns: `│ ` before each, and
/// ` │` after the last, so three per column and one more.
fn boxedFrameCells(count: usize) usize {
    return count * 3 + 1;
}

/// Cells between `count` borderless columns.
fn borderlessGapCells(count: usize) usize {
    return borderless_gap_cells * (count -| 1);
}

/// The first layout that keeps every column at its need within `cols`. Fills
/// `widths` for a grid; for cards it leaves `widths` unspecified.
pub fn choose(columns: []const Column, cols: usize, widths: []usize) Layout {
    std.debug.assert(columns.len > 0 and columns.len == widths.len);
    if (fitWidths(columns, cols, boxedFrameCells(columns.len), widths)) return .boxed;
    if (fitWidths(columns, cols, borderlessGapCells(columns.len), widths)) return .borderless;
    return .cards;
}

/// Marks a column whose width is still being chosen.
const column_open = std.math.maxInt(usize);

/// Fractional bits of the shared scale applied to natural widths.
const scale_bits = 16;

/// Chooses widths that fill `cols - frame`, each between the column's need
/// and its natural width. Token-heavy columns settle first at their longest
/// token, up to an even share and never below `whole_word_cells`, and prose
/// wraps around them. Columns that fit within an even share keep their natural
/// width. The rest grow by one shared factor of their natural width, keeping
/// their longest word whole up to an even share of the open width. Returns
/// false when the needs do not fit.
fn fitWidths(columns: []const Column, cols: usize, frame: usize, widths: []usize) bool {
    if (cols <= frame) return false;
    const available = cols - frame;

    var natural_total: usize = 0;
    var need_total: usize = 0;
    for (columns, widths) |column, *width| {
        width.* = column.natural;
        natural_total += column.natural;
        need_total += column.need();
    }
    if (natural_total <= available) return true;
    if (need_total > available) return false;

    @memset(widths, column_open);
    var open: OpenColumns = .{ .count = columns.len, .need_total = need_total };
    const heavy_settled = settleTokenHeavyColumns(columns, available, widths, &open);
    settleColumnsWithinShare(columns, available, widths, &open);
    const word_cap = @max(whole_word_cells, (available - open.settled_total) / @max(open.count, 1));

    var word_total = open.settled_total;
    for (columns, widths) |column, width| {
        if (width == column_open) word_total += columnSpan(column, false, word_cap).base;
    }
    const break_words = word_total > available;

    // At `low` the open columns fit, and at `high` each reaches its target,
    // which overflows `available`, so the answer is lower.
    var low: u64 = 0;
    var high: u64 = (@as(u64, available) + 1) << scale_bits;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (open.settled_total + openColumnsWidth(columns, widths, break_words, middle, word_cap) <= available) {
            low = middle;
        } else {
            high = middle;
        }
    }
    var assigned = open.settled_total;
    for (columns, widths) |column, *width| {
        if (width.* != column_open) continue;
        width.* = scaledColumnWidth(column, break_words, low, word_cap);
        assigned += width.*;
    }
    // Settled columns sit at their natural or kept token width, and the open
    // targets sum above `available`, so each pass finds room.
    while (assigned < available) {
        const before = assigned;
        for (columns, widths) |column, *width| {
            if (assigned == available) break;
            if (heavy_settled and column.tokenHeavy()) continue;
            if (width.* >= columnSpan(column, break_words, word_cap).target) continue;
            width.* += 1;
            assigned += 1;
        }
        if (assigned == before) break;
    }
    return true;
}

/// What the columns still being chosen hold, as settling takes some away.
const OpenColumns = struct {
    count: usize,
    need_total: usize,
    settled_total: usize = 0,

    /// Whether settling a column at `width` leaves room for the needs of the
    /// other open columns.
    fn canSettle(open: OpenColumns, available: usize, column: Column, width: usize) bool {
        return open.settled_total + width + (open.need_total - column.need()) <= available;
    }

    fn settle(open: *OpenColumns, column: Column, width: usize) void {
        open.settled_total += width;
        open.need_total -= column.need();
        open.count -= 1;
    }
};

/// Token-heavy columns settle before the others, so prose wraps at its spaces
/// instead of paths breaking. When every other column fits on one line beside
/// token-heavy columns at their kept width, the others settle at their natural
/// width; otherwise token-heavy columns settle at their kept width while the
/// others' needs still fit. Returns whether the token-heavy columns settled.
fn settleTokenHeavyColumns(columns: []const Column, available: usize, widths: []usize, open: *OpenColumns) bool {
    const token_cap = available / columns.len;
    var heavy_count: usize = 0;
    var heavy_kept_total: usize = 0;
    var other_natural_total: usize = 0;
    var other_need_total: usize = 0;
    for (columns) |column| {
        if (column.tokenHeavy()) {
            heavy_count += 1;
            heavy_kept_total += keptTokenWidth(column, token_cap);
        } else {
            other_natural_total += column.natural;
            other_need_total += column.need();
        }
    }
    if (heavy_count == 0 or heavy_count == columns.len) return false;
    const settle_heavy = heavy_kept_total + other_natural_total > available;
    if (settle_heavy and heavy_kept_total + other_need_total > available) return false;
    for (columns, widths) |column, *width| {
        if (column.tokenHeavy() != settle_heavy) continue;
        width.* = if (settle_heavy) keptTokenWidth(column, token_cap) else column.natural;
        open.settle(column, width.*);
    }
    return settle_heavy;
}

/// A token-heavy column keeps its longest token whole up to `token_cap`, an
/// even share of the width, and never drops below `whole_word_cells`.
fn keptTokenWidth(column: Column, token_cap: usize) usize {
    const kept = @max(whole_word_cells, @min(column.word, token_cap));
    return @min(column.natural, kept);
}

/// Settles every column that fits on one line within an even share of what
/// remains, while the other open columns' needs still fit. A settled column
/// takes no more than that share, so the share only grows for the rest.
fn settleColumnsWithinShare(columns: []const Column, available: usize, widths: []usize, open: *OpenColumns) void {
    var settled_any = true;
    while (settled_any and open.count > 0) {
        settled_any = false;
        const share = (available - open.settled_total) / open.count;
        for (columns, widths) |column, *width| {
            if (width.* != column_open or column.natural > share) continue;
            if (!open.canSettle(available, column, column.natural)) continue;
            width.* = column.natural;
            open.settle(column, column.natural);
            settled_any = true;
        }
    }
}

fn openColumnsWidth(columns: []const Column, widths: []const usize, break_words: bool, scale: u64, word_cap: usize) usize {
    var total: usize = 0;
    for (columns, widths) |column, width| {
        if (width == column_open) total += scaledColumnWidth(column, break_words, scale, word_cap);
    }
    return total;
}

fn scaledColumnWidth(column: Column, break_words: bool, scale: u64, word_cap: usize) usize {
    const span = columnSpan(column, break_words, word_cap);
    const scaled = (@as(u128, column.natural) * scale) >> scale_bits;
    if (scaled >= span.target) return span.target;
    return @max(span.base, @as(usize, @intCast(scaled)));
}

const ColumnSpan = struct { base: usize, target: usize };

/// The width an open column starts from and the width it grows toward. It
/// first keeps its longest word, up to `word_cap`, and grows toward one line;
/// when that does not fit, it starts at its need and grows toward its longest
/// word.
fn columnSpan(column: Column, break_words: bool, word_cap: usize) ColumnSpan {
    const word = @max(column.need(), @min(column.word, column.natural));
    return if (break_words)
        .{ .base = column.need(), .target = word }
    else
        .{ .base = @max(column.need(), @min(word, word_cap)), .target = column.natural };
}

const CellWords = struct {
    longest: usize = 0,
    /// Width of the widest run that may not break: words split at spaces, and
    /// after a `token_break_marks` mark that is not the word's first unit when
    /// more than closing punctuation follows it, as the cell wrapper breaks.
    longest_piece: usize = 0,
    count: usize = 0,
    long: usize = 0,

    fn addWord(words: *CellWords, width: usize, last_piece: usize) void {
        words.longest_piece = @max(words.longest_piece, last_piece);
        if (width == 0) return;
        words.longest = @max(words.longest, width);
        words.count += 1;
        words.long += @intFromBool(width >= long_token_cells);
    }
};

/// `display_width.visibleWidthIgnoringAnsi` that counts the bytes each step
/// reads as work for `checkpoint`.
pub fn countedVisibleWidth(text: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !usize {
    var scan: display_width.VisibleWidthScan = .{ .text = text };
    while (scan.next()) |read| try build_checkpoint.consume(checkpoint, read);
    return scan.width;
}

/// Measures every word of `text` in one pass, ignoring escapes.
fn cellWords(text: []const u8) CellWords {
    return countedCellWords(text, null) catch |err| switch (err) {
        // With no checkpoint it polls for no input.
        error.InputPending => unreachable,
    };
}

/// `cellWords` that counts the bytes each step reads as work for
/// `checkpoint`.
fn countedCellWords(text: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) error{InputPending}!CellWords {
    var words: CellWords = .{};
    var word: usize = 0;
    var piece: usize = 0;
    var units: usize = 0;
    // The piece width at the last mark; the piece ends there once a unit that
    // is not closing punctuation follows it.
    var piece_at_mark: ?usize = null;
    var index: usize = 0;
    var step_start: usize = 0;
    while (index < text.len) : (try build_checkpoint.consume(checkpoint, index - step_start)) {
        step_start = index;
        if (text[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(text, index), index + 1);
            continue;
        }
        if (text[index] == ' ' or text[index] == '\t' or text[index] == line_break) {
            words.addWord(word, piece);
            word = 0;
            piece = 0;
            units = 0;
            piece_at_mark = null;
            index += 1;
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        const ascii = unit.byte_len == 1;
        if (piece_at_mark) |ended| {
            if (!(ascii and std.mem.findScalar(u8, closing_punctuation, text[index]) != null)) {
                words.longest_piece = @max(words.longest_piece, ended);
                piece -= ended;
                piece_at_mark = null;
            }
        }
        word += unit.cell_width;
        piece += unit.cell_width;
        if (unit.cell_width > 0) units += 1;
        if (ascii and units > 1 and std.mem.findScalar(u8, token_break_marks, text[index]) != null) piece_at_mark = piece;
        index += @max(unit.byte_len, 1);
    }
    words.addWord(word, piece);
    return words;
}

/// The widest run of `text` that may not break, in cells (`CellWords.longest_piece`).
fn longestPiece(text: []const u8) usize {
    return cellWords(text).longest_piece;
}

fn testColumn(natural: usize, word: usize) Column {
    return .{ .natural = natural, .word = word, .piece = word };
}

fn randomColumns(random: std.Random, buffer: []Column) []Column {
    const count = random.intRangeAtMost(usize, 1, buffer.len);
    for (buffer[0..count]) |*item| {
        const natural = random.intRangeAtMost(usize, 1, 90);
        const word = random.intRangeAtMost(usize, 1, natural);
        item.* = .{
            .natural = natural,
            .word = word,
            .piece = random.intRangeAtMost(usize, 1, word),
            .body_words = random.intRangeAtMost(usize, 1, 12),
            .long_words = random.intRangeAtMost(usize, 0, 6),
        };
    }
    return buffer[0..count];
}

fn layoutOrder(layout: Layout) u2 {
    return @backingInt(layout);
}

test "a grid keeps every column between its need and its natural width, and fills the width" {
    var prng = std.Random.DefaultPrng.init(0x7ab1e);
    var buffer: [12]Column = undefined;
    var widths: [12]usize = undefined;
    for (0..20000) |_| {
        const columns = randomColumns(prng.random(), &buffer);
        const cols = prng.random().intRangeAtMost(usize, 1, 260);
        const layout = choose(columns, cols, widths[0..columns.len]);
        if (layout == .cards) continue;
        const frame = if (layout == .boxed) boxedFrameCells(columns.len) else borderlessGapCells(columns.len);
        var total: usize = 0;
        var natural_total: usize = 0;
        for (columns, widths[0..columns.len]) |item, width| {
            try std.testing.expect(width >= item.need() and width <= item.natural);
            total += width;
            natural_total += item.natural;
        }
        try std.testing.expectEqual(@min(natural_total, cols - frame), total);
    }
}

test "a wider screen never gives a table a narrower layout" {
    var prng = std.Random.DefaultPrng.init(0xc015);
    var buffer: [12]Column = undefined;
    var widths: [12]usize = undefined;
    for (0..2000) |_| {
        const columns = randomColumns(prng.random(), &buffer);
        var previous = choose(columns, 1, widths[0..columns.len]);
        for (2..260) |cols| {
            const layout = choose(columns, cols, widths[0..columns.len]);
            try std.testing.expect(layoutOrder(layout) <= layoutOrder(previous));
            previous = layout;
        }
    }
}

test "a growing table never moves back to a wider layout" {
    // Streamed rows only add text, so each measure only grows.
    var prng = std.Random.DefaultPrng.init(0x5747);
    var buffer: [12]Column = undefined;
    var widths: [12]usize = undefined;
    for (0..2000) |_| {
        const columns = randomColumns(prng.random(), &buffer);
        const cols = prng.random().intRangeAtMost(usize, 10, 200);
        var previous = choose(columns, cols, widths[0..columns.len]);
        for (0..20) |_| {
            const item = &columns[prng.random().uintLessThan(usize, columns.len)];
            item.natural += prng.random().intRangeAtMost(usize, 0, 12);
            item.word = @min(item.natural, item.word + prng.random().intRangeAtMost(usize, 0, 8));
            item.piece = @min(item.word, item.piece + prng.random().intRangeAtMost(usize, 0, 6));
            const layout = choose(columns, cols, widths[0..columns.len]);
            try std.testing.expect(layoutOrder(layout) >= layoutOrder(previous));
            previous = layout;
        }
    }
}

test "choose keeps short columns whole and gives longer text more room" {
    var widths: [3]usize = undefined;
    const wide = [_]Column{ testColumn(1, 1), testColumn(20, 8), testColumn(30, 9) };
    try std.testing.expectEqual(Layout.boxed, choose(&wide, 70, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 1, 20, 30 }, &widths);

    // Proportional shares are 31 and 58 of the 89 open cells.
    const long = [_]Column{ testColumn(1, 1), testColumn(90, 24), testColumn(170, 14) };
    try std.testing.expectEqual(Layout.boxed, choose(&long, 100, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 1, 31, 58 }, &widths);

    // The proportional share of the second column is below its longest word.
    try std.testing.expectEqual(Layout.boxed, choose(&long, 60, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 1, 24, 25 }, &widths);

    // The boxed frame no longer fits the needs, 1, 16, and 14; the borderless gaps do.
    try std.testing.expectEqual(Layout.borderless, choose(&long, 40, &widths));
    try std.testing.expectEqual(Layout.cards, choose(&long, 34, &widths));
}

test "a column that fits an even share settles only while the others keep their needs" {
    var widths: [3]usize = undefined;
    // 39 cells are open and an even share is 13, so the 13-cell column could
    // settle, but then the others would get 26 cells for needs of 32.
    const columns = [_]Column{ testColumn(13, 4), testColumn(50, 16), testColumn(50, 16) };
    try std.testing.expectEqual(Layout.boxed, choose(&columns, 49, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 5, 17, 17 }, &widths);
}

test "a column keeps at least three cells unless its text is narrower" {
    try std.testing.expectEqual(@as(usize, 3), testColumn(40, 1).need());
    try std.testing.expectEqual(@as(usize, 2), testColumn(2, 2).need());
    try std.testing.expectEqual(@as(usize, 16), testColumn(40, 40).need());
    try std.testing.expect(min_column_cells >= @import("../../core/shared/text_utils.zig").min_secret_cell_piece_bytes);
}

test "a borderless gap is at least the gap that /trace splits a row's cells at" {
    try std.testing.expect(borderless_gap_cells >= @import("../../core/shared/text_utils.zig").column_gap_spaces);
}

test "longestPiece splits at spaces and after path marks, and keeps closing marks with the word" {
    try std.testing.expectEqual(@as(usize, 8), longestPiece("Failure Mode (Source-Verified on 48785e1)"));
    try std.testing.expectEqual(@as(usize, 9), longestPiece("crates/pg-gateway/src/http/pg.rs:290"));
    try std.testing.expectEqual(@as(usize, 7), longestPiece("src/agent/tools/,"));
    try std.testing.expectEqual(@as(usize, 4), longestPiece("-v -x /usr"));
    try std.testing.expectEqual(@as(usize, 10), longestPiece("\x1b[1mこんにちは\x1b[22m"));
    try std.testing.expectEqual(@as(usize, 0), longestPiece("   "));
}

test "cellWords counts long tokens by display width" {
    const nineteen = cellWords("aaaaaaaaaaaaaaaaaaa");
    try std.testing.expectEqual(@as(usize, 19), nineteen.longest);
    try std.testing.expectEqual(@as(usize, 0), nineteen.long);

    const twenty = cellWords("aaaaaaaaaaaaaaaaaaaa");
    try std.testing.expectEqual(@as(usize, 20), twenty.longest);
    try std.testing.expectEqual(@as(usize, 1), twenty.count);
    try std.testing.expectEqual(@as(usize, 1), twenty.long);

    const wide = cellWords("表表表表表表表表表表");
    try std.testing.expectEqual(@as(usize, 20), wide.longest);
    try std.testing.expectEqual(@as(usize, 1), wide.long);

    const zero_width = cellWords("a \u{200B} b");
    try std.testing.expectEqual(@as(usize, 2), zero_width.count);
    try std.testing.expectEqual(@as(usize, 1), zero_width.longest);

    try std.testing.expectEqual(@as(usize, 2), cellWords("  a  b  ").count);

    const styled = cellWords("\x1b[1m" ++ "aaaaaaaaaaaaaaaaaaaa" ++ "\x1b[0m");
    try std.testing.expectEqual(@as(usize, 20), styled.longest);
    try std.testing.expectEqual(@as(usize, 1), styled.long);
}

test "a token-heavy column keeps its longest token up to an even share" {
    var widths: [2]usize = undefined;
    // A path column beside prose: the 42-cell path is wider than the 26-cell share at 60.
    const path = Column{ .natural = 42, .word = 42, .piece = 11, .body_words = 2, .long_words = 2 };
    const why = Column{ .natural = 89, .word = 10, .piece = 10, .body_words = 30, .long_words = 0 };
    try std.testing.expectEqual(Layout.boxed, choose(&.{ path, why }, 60, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 26, 27 }, &widths);
    // At 100 the path fits in an even share, so it stays whole and the prose wraps.
    try std.testing.expectEqual(Layout.boxed, choose(&.{ path, why }, 100, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 42, 51 }, &widths);
    // At 120 the prose still cannot fit on one line beside the whole path, so it wraps again.
    try std.testing.expectEqual(Layout.boxed, choose(&.{ path, why }, 120, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 42, 71 }, &widths);
    // Prose that fits on one line beside the longest token keeps its natural width.
    const tokens = Column{ .natural = 60, .word = 30, .piece = 10, .body_words = 2, .long_words = 2 };
    const prose = Column{ .natural = 50, .word = 10, .piece = 10 };
    try std.testing.expectEqual(Layout.boxed, choose(&.{ tokens, prose }, 107, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 50, 50 }, &widths);
}

test "leftover cells go to the open prose column, not to a settled token-heavy column" {
    const columns = [_]Column{
        .{ .natural = 102, .word = 44, .piece = 3, .body_words = 2, .long_words = 2 },
        .{ .natural = 60, .word = 57, .piece = 3 },
        .{ .natural = 24, .word = 22, .piece = 3 },
    };
    var widths: [3]usize = undefined;
    try std.testing.expectEqual(Layout.boxed, choose(&columns, 39, &widths));
    try std.testing.expectEqualSlices(usize, &.{ 16, 10, 3 }, &widths);
}

// The pass for a cell's widest line counts each empty line too, so a huge
// cell of line breaks does not run that pass between two polls (RULES H3).
test "a column counts each line of a cell as it measures the cell's widest line" {
    const Probe = struct {
        polls: usize = 0,

        fn inputPending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return false;
        }
    };
    const quota = build_checkpoint.work_quota;
    const cell: [16 * quota]u8 = @splat(line_break);
    var probe = Probe{};
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.inputPending);
    var column: Column = .{};
    try column.addCell(&cell, true, &checkpoint);
    // The pass for the cell's words reads each line break too, and counts it.
    const passes = 2;
    try std.testing.expect(probe.polls >= passes * cell.len / quota);
}

test "table column measurement matches terminal widths for combining marks, Hangul jamo, and format chars" {
    const cases = [_]struct { text: []const u8, width: usize }{
        .{ .text = "か\u{3099}き\u{3099}く\u{3099}け\u{3099}", .width = 8 },
        .{ .text = "\u{1112}\u{1161}\u{11ab}\u{1100}\u{1173}\u{11af}", .width = 4 },
        .{ .text = "\u{1100}\u{d7b0}\u{d7cb}\u{a960}\u{d7b0}\u{d7cb}", .width = 4 },
        .{ .text = "\u{ac00}\u{d7cb}\u{ac00}\u{d7fb}", .width = 4 },
        .{ .text = "م\u{064e}ر\u{0652}ح\u{064e}ب\u{064b}ا", .width = 5 },
        .{ .text = "a\u{0600}\u{06dd}\u{0890}\u{08e2}b", .width = 2 },
        .{ .text = "ש\u{05b8}\u{05c1}לו\u{05b9}ם", .width = 4 },
        .{ .text = "ผ\u{0e39}\u{0e49}หญ\u{0e34}ง", .width = 4 },
        .{ .text = "a\u{180e}\u{fff9}\u{fffb}b", .width = 2 },
        .{ .text = "\u{1f3fb}\u{1f3fc}", .width = 4 },
        .{ .text = "\u{1f44d}\u{1f3fb}\u{1f44d}\u{1f3fc}", .width = 4 },
    };
    for (cases) |case| {
        var col: Column = .{};
        try col.addCell(case.text, true, null);
        try std.testing.expectEqual(case.width, col.natural);
    }
}
