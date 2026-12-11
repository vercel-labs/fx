//! The rule for each writer that draws a link's text over more than one
//! row: a row holds a link only around a cell it draws in that link, and
//! closes only a link it holds. A link opened with no cell in it, or a lone
//! close, draws nothing, but the terminal still reads it (FXC-3666,
//! FXC-3653).

const std = @import("std");
const builtin = @import("builtin");
const display_width = @import("../../core/shared/display_width.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;

pub const osc8_prefix = "\x1b]8;";
pub const link_close = "\x1b]8;;\x1b\\";

/// Sets `active` to the link open after `fragment`, from the one open
/// before it: the opener of the last OSC 8 link it opens, or null after a
/// close.
pub fn updateLink(fragment: []const u8, active: *?[]const u8) void {
    var offset: usize = 0;
    while (std.mem.findPos(u8, fragment, offset, osc8_prefix)) |start| {
        const sequence_end = display_width.ansiSequenceEnd(fragment, start);
        if (sequence_end <= start or sequence_end > fragment.len) return;
        offset = sequence_end;
        const sequence = fragment[start..sequence_end];
        // A sequence that the terminal reads as no link, with no terminator
        // or no second `;`, changes nothing, and the links after it still count.
        const terminator_len: usize = if (sequence[sequence.len - 1] == 0x07)
            1
        else if (sequence.len >= 2 and sequence[sequence.len - 2] == 0x1b and sequence[sequence.len - 1] == '\\')
            2
        else
            continue;
        const payload = sequence[osc8_prefix.len .. sequence.len - terminator_len];
        const separator = std.mem.findScalar(u8, payload, ';') orelse continue;
        active.* = if (separator + 1 == payload.len)
            null
        else
            sequence;
    }
}

/// Whether `sequence` is a complete OSC 8 link close: an OSC 8 with no
/// address, whether a link is open or not.
pub fn isLinkClose(sequence: []const u8) bool {
    var link: ?[]const u8 = "";
    updateLink(sequence, &link);
    return link == null;
}

/// Where the first cell that `text[start..end]` draws starts: past the
/// escape sequences and the zero-width characters before it, which draw no
/// cell, as `display_width.visibleWidthIgnoringAnsi` counts them. `end` when
/// the row draws no cell.
pub fn rowFirstCell(text: []const u8, start: usize, end: usize) usize {
    var index = start;
    while (index < end) {
        if (text[index] == 0x1b) {
            index = @min(@max(display_width.ansiSequenceEnd(text, index), index + 1), end);
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        if (unit.byte_len == 0 or unit.cell_width > 0) return index;
        index += unit.byte_len;
    }
    return end;
}

/// Whether a wrapped row takes back `opener`, the link the row above leaves
/// open: only when the row draws a cell, `draws_text`, and its first cell is
/// still in that link, after `lead`, the bytes before that cell
/// (`rowFirstCell`). A lead that closes the link or opens another writes
/// that itself. So no row holds a link with no cell in it, and a row that
/// takes nothing back closes nothing at its end.
pub fn rowTakesLinkBack(opener: []const u8, lead: []const u8, draws_text: bool) bool {
    if (!draws_text) return false;
    var after_lead: ?[]const u8 = opener;
    updateLink(lead, &after_lead);
    return after_lead != null and after_lead.?.ptr == opener.ptr;
}

/// Copies `bytes`, leaving out each link close that closes nothing: a row
/// that took no link back can start with one. It changes no cell, and no row
/// writes one (FXC-3653). `held` is the link the terminal holds before
/// `bytes`, and after them on return.
pub fn appendWithoutLoneLinkCloses(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8, held: *?[]const u8) !void {
    var copied: usize = 0;
    while (nextLoneLinkClose(bytes, copied, held)) |close| {
        try out.appendSlice(alloc, bytes[copied..close.start]);
        copied = close.end;
    }
    try out.appendSlice(alloc, bytes[copied..]);
}

/// `appendWithoutLoneLinkCloses` to a writer.
pub fn writeWithoutLoneLinkCloses(writer: *std.Io.Writer, bytes: []const u8, held: *?[]const u8) std.Io.Writer.Error!void {
    var copied: usize = 0;
    while (nextLoneLinkClose(bytes, copied, held)) |close| {
        try writer.writeAll(bytes[copied..close.start]);
        copied = close.end;
    }
    try writer.writeAll(bytes[copied..]);
}

/// Whether `bytes`, written with no link open, hold a link close that
/// closes nothing.
pub fn hasLoneLinkClose(bytes: []const u8) bool {
    var held: ?[]const u8 = null;
    return nextLoneLinkClose(bytes, 0, &held) != null;
}

const SequenceRange = struct { start: usize, end: usize };

/// The next link close in `bytes[from..]` that closes nothing, from `held`,
/// the link open at `from`. `held` follows each link sequence before it, or
/// to the end when there is none.
fn nextLoneLinkClose(bytes: []const u8, from: usize, held: *?[]const u8) ?SequenceRange {
    var offset = from;
    while (std.mem.findPos(u8, bytes, offset, osc8_prefix)) |start| {
        const end = display_width.ansiSequenceEnd(bytes, start);
        if (end <= start or end > bytes.len) return null;
        offset = end;
        if (held.* == null and isLinkClose(bytes[start..end])) return .{ .start = start, .end = end };
        updateLink(bytes[start..end], held);
    }
    return null;
}

// Tests only: the checks and texts that each writer's link tests share.

pub const test_link_a = "\x1b]8;;https://a.example\x1b\\";
pub const test_link_b = "\x1b]8;;https://b.example\x1b\\";

/// A text for the link sweeps: whether its links hold spaces, and whether
/// its rows keep the rule (`expectRowsLinkTheirOwnText`).
pub const TestText = struct { text: []const u8, linked_spaces: bool = false, row_rule: bool = true };

/// Texts whose link goes on over more than one row at some width. Each
/// writer's sweep draws each one at every width from 1 to 32 columns.
pub const test_texts = [_]TestText{
    .{ .text = test_link_a ++ "aaaa\naaa" ++ link_close ++ " ooo" },
    .{ .text = test_link_a ++ "aaa\n\naaa" ++ link_close },
    .{ .text = test_link_a ++ "aaa\r\n\r\naaa" ++ link_close },
    .{ .text = test_link_a ++ "aaa\n\x1b[1m\naaa" ++ link_close ++ "\x1b[0m" },
    .{ .text = test_link_a ++ "aaa\n\u{200b}\naaa" ++ link_close },
    .{ .text = test_link_a ++ "aaa\n" ++ link_close ++ "ooo" },
    .{ .text = test_link_a ++ "aaa\n" ++ test_link_b ++ "bbb" ++ link_close },
    .{ .text = test_link_a ++ "aaa\n\u{200b}" ++ link_close ++ "ooo" },
    .{ .text = test_link_a ++ "aaa\n\u{200b}" ++ test_link_b ++ "bbb" ++ link_close },
    .{ .text = test_link_a ++ "aaa\n\x1b[0m" ++ test_link_b ++ "bbb" ++ link_close },
    .{ .text = test_link_a ++ "aaaaaaaaaaaaaaaa" ++ link_close ++ " oo " ++ test_link_b ++ "bbbbbbbbbb" ++ link_close },
    .{ .text = "oo " ++ test_link_a ++ "aa\u{0301}aa\u{200b}aaaa" ++ link_close ++ " oo" },
    .{ .text = test_link_a ++ "aa漢漢aa" ++ link_close ++ " oo" },
    .{ .text = test_link_a ++ "aaa" ++ link_close ++ "\n" ++ link_close ++ "ooo" },
    .{ .text = "oooo " ++ test_link_a ++ "aaaaaaaaaa\n\u{200b}\n\naaaaaaaa" ++ link_close ++ " oooo" },
    // From #5305's deep review (FXC-3693): a row after a space wrap, a
    // moved word, or a tab past the last column took the link back with no
    // cell in it, and a diff row wrote its source's close with no link open.
    .{ .text = test_link_a ++ "aaaa " ++ link_close ++ "ooo", .linked_spaces = true },
    .{ .text = test_link_a ++ "aaaa " ++ test_link_b ++ "bbb" ++ link_close, .linked_spaces = true },
    .{ .text = test_link_a ++ "aaaa \naaa" ++ link_close, .linked_spaces = true },
    .{ .text = test_link_a ++ "aaaa ", .linked_spaces = true },
    .{ .text = test_link_a ++ "a\n\t" ++ link_close ++ "o", .linked_spaces = true },
    .{ .text = test_link_a ++ "aa " ++ link_close ++ "ooooo", .linked_spaces = true },
    .{ .text = test_link_a ++ "aa " ++ test_link_b ++ "bbbbb" ++ link_close, .linked_spaces = true },
    .{ .text = test_link_a ++ "aaaa\x1b[1m" ++ link_close ++ "oooo\x1b[0m" },
    // A zero-width character before a close, on one line: the shimmer's
    // rows read only the sequences at a row's start.
    .{ .text = test_link_a ++ "aaaa\u{200b}" ++ link_close ++ "oooo" },
    // FXC-3686: a link that opens right before a hard break, and a close
    // with no link open.
    .{ .text = "ooo" ++ test_link_a ++ "\naaa" ++ link_close },
    .{ .text = "ooo" ++ test_link_a ++ "\r\naaa" ++ link_close },
    .{ .text = "ooo" ++ link_close ++ "ooo" },
};

/// FXC-3672: at a cut, a zero-width mark stays on the row above, and the
/// link sequences next to it can stay with it, so that row holds a link
/// with no cell in it: a cut right before a link's zero-width first
/// character, and in the table's and the shimmer's cuts, a link that opens
/// right after a mark. A sweep checks their cells until that lands.
pub const test_cut_mark_texts = [_]TestText{
    .{ .text = test_link_a ++ "aaa\x1b[1m\u{200b}" ++ link_close ++ "ooo" ++ test_link_b ++ "\u{200b}bbb" ++ link_close, .row_rule = false },
    .{ .text = test_link_a ++ "aaaa\u{200b}" ++ test_link_b ++ "bbbb" ++ link_close, .row_rule = false },
};

/// Checks each row of `rendered`: every link it opens draws a cell before
/// the row closes it, opens another, or ends, and every close ends a link
/// the row holds, since each row writes again the link it takes back. An
/// OSC 8 sequence that is no link, with no terminator, counts as neither.
pub fn expectRowsLinkTheirOwnText(rendered: []const u8) !void {
    comptime std.debug.assert(builtin.is_test);
    var rows = std.mem.splitScalar(u8, rendered, '\n');
    while (rows.next()) |row| {
        // Where the bytes in the link the row holds start.
        var linked_from: ?usize = null;
        var offset: usize = 0;
        while (std.mem.findPos(u8, row, offset, osc8_prefix)) |start| {
            const end = display_width.ansiSequenceEnd(row, start);
            if (end <= start or end > row.len) break;
            offset = end;
            var link: ?[]const u8 = "";
            updateLink(row[start..end], &link);
            const closes = link == null;
            if (!closes and link.?.ptr != row[start..end].ptr) continue;
            if (linked_from) |from| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row[from..start]) > 0);
            if (closes) try std.testing.expect(linked_from != null);
            linked_from = if (closes) null else end;
        }
        if (linked_from) |from| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row[from..]) > 0);
    }
}

test "expectRowsLinkTheirOwnText flags each empty link span and each lone close" {
    // From #5286's deep review: the check read only a row's last opener, so
    // an empty span before a later close or opener passed.
    const link = "\x1b]8;;https://a.example\x1b\\";
    const other = "\x1b]8;;https://b.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    for ([_][]const u8{
        link ++ close ++ "def",
        link ++ other ++ "def" ++ close,
        link ++ "\u{200b}" ++ close ++ "def",
        close ++ "def",
        link ++ "abc" ++ close ++ close,
        "abc" ++ link,
        "abc\n" ++ link ++ "\x1b[1m",
    }) |rows| {
        errdefer std.debug.print("rows: {any}\n", .{rows});
        try std.testing.expectError(error.TestUnexpectedResult, expectRowsLinkTheirOwnText(rows));
    }
    for ([_][]const u8{
        "abc",
        link ++ "abc" ++ close ++ "def",
        link ++ "a" ++ other ++ "b" ++ close,
        link ++ "\x1b[1mabc" ++ close,
        link ++ "abc\n" ++ link ++ "def" ++ close,
        "\x1b]8;;https://no-terminator" ++ "abc",
    }) |rows| {
        errdefer std.debug.print("rows: {any}\n", .{rows});
        try expectRowsLinkTheirOwnText(rows);
    }
}

/// What `expectCellsLinkedAsTheirText` checks besides each cell's link.
pub const CellCheck = struct {
    /// Every linked cell is underlined, and no other, as a notice draws its
    /// links.
    underlined: bool = false,
    /// The text has spaces in its links, so a space's cell is not checked.
    linked_spaces: bool = false,
};

/// Checks each cell of `rendered` on a VT grid of `cols` columns against the
/// link its character stands for in the link tests' texts: `a` and `漢` are
/// in `test_link_a`, `b` in `test_link_b`, and `o`, a space, a bar, and the
/// omission marker in no link. Other cells, such as a `?` that stands for a
/// character or a notice's glyph, are not checked.
pub fn expectCellsLinkedAsTheirText(alloc: Allocator, rendered: []const u8, cols: u16, check: CellCheck) !void {
    comptime std.debug.assert(builtin.is_test);
    const fed = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
    defer alloc.free(fed);
    const rows: u16 = @intCast(2 * std.mem.count(u8, rendered, "\n") + 4);
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    defer grid.deinit();
    try grid.feed(fed);
    for (1..@as(usize, rows) + 1) |row| for (1..@as(usize, cols) + 1) |col| {
        const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
        if (check.underlined) try std.testing.expectEqual(cell.style.hyperlink_id != 0, cell.style.flags.underline);
        if (check.linked_spaces and cell.codepoint == ' ') continue;
        const want: ?[]const u8 = switch (cell.codepoint) {
            'a', '漢' => "https://a.example",
            'b' => "https://b.example",
            'o', ' ', '│', '…' => null,
            else => continue,
        };
        try std.testing.expectEqualStrings(want orelse "no link", grid.hyperlinkUrl(cell.style.hyperlink_id) orelse "no link");
    };
}
