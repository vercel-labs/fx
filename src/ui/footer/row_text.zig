const std = @import("std");
const image_attachments = @import("../../core/images/image_attachments.zig");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const ui_render = @import("../render.zig");
const render_request = @import("../render_request.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const render_engine = @import("../render_engine.zig");
const transcript_blocks = render_engine.transcript_blocks;

const Allocator = std.mem.Allocator;

pub const max_top_row_len: usize = 512;

pub fn composeDividerRow(alloc: Allocator, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.divider_style);
    var col: u16 = 0;
    while (col < width) : (col += 1) {
        try row.appendSlice(alloc, "\xe2\x94\x80"); // ─ (U+2500)
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn composeDividerRowAndFree(alloc: Allocator, width: u16) !void {
    var row = try composeDividerRow(alloc, width);
    row.deinit(alloc);
}

test "a divider row that runs out of memory while it grows is freed" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, composeDividerRowAndFree, .{@as(u16, 80)});
}

/// Appends `bytes` cut to `width` columns, each line break drawn as a space.
/// An escape sequence goes with the character after it: when that character
/// does not fit, the sequence stays out with it, unless it only turns styles
/// off. A link that the drawn part leaves open is closed at the cut, so what
/// the caller writes after it stays out of the link.
pub fn appendClipped(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8, width: u16) !void {
    const width_usize: usize = width;
    if (width_usize == 0) return;

    const start_len = out.items.len;
    var visible: usize = 0;
    var i: usize = 0;
    // The escape sequences after the last drawn character start here.
    var escapes_start: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(bytes, i);
            continue;
        }
        const line_break = bytes[i] == '\n' or bytes[i] == '\r';
        const unit: display_width.DisplayUnit = if (line_break)
            .{ .byte_len = 1, .cell_width = 1 }
        else
            display_width.displayUnitAt(bytes, i);
        if (unit.byte_len == 0) break;
        // A zero-width mark right after an escape sequence belongs to the unit
        // after it, not the unit before the escape, so hold it until a visible
        // unit after the escape fits.
        if (i > escapes_start and unit.cell_width == 0) {
            i += unit.byte_len;
            continue;
        }
        if (visible + unit.cell_width > width_usize) break;

        try out.appendSlice(alloc, bytes[escapes_start..i]);
        if (line_break) {
            try out.append(alloc, ' ');
        } else {
            try out.appendSlice(alloc, bytes[i .. i + unit.byte_len]);
        }
        visible += unit.cell_width;
        i += unit.byte_len;
        escapes_start = i;
    }
    if (i >= bytes.len) return out.appendSlice(alloc, bytes[escapes_start..]);
    // A cut that draws no column draws nothing: a style or a link that opens
    // before a zero-width mark, and the mark, would reach what the caller
    // writes next.
    if (visible == 0) return out.shrinkRetainingCapacity(start_len);

    // The row as written, with its line breaks drawn as spaces, is what the
    // cut keeps.
    try transcript_blocks.appendStyleEnds(alloc, out, out.items[start_len..], bytes[escapes_start..i]);
    if (transcript_blocks.linkOpenAfter(bytes[0..escapes_start])) try out.appendSlice(alloc, transcript_blocks.link_close);
}

/// Appends `bytes` cut to `width` columns, adding "…" when `bytes` does not
/// fit. Escape sequences are never split, sequences belonging to dropped
/// characters stay out, and any link or SGR style left open by the cut text
/// closes before "…" so neither bleeds into the marker or what follows.
pub fn appendClippedEllipsized(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8, width: u16) !void {
    if (width == 0) return;
    if (display_width.fitsWidthIgnoringAnsi(bytes, width)) {
        return appendClipped(alloc, out, bytes, width);
    }
    if (width == 1) return out.appendSlice(alloc, "…");

    const start_len = out.items.len;
    try appendClipped(alloc, out, bytes, width - 1);
    if (hasOpenSgr(out.items[start_len..])) {
        try out.appendSlice(alloc, ui_render.reset_style);
    }
    try out.appendSlice(alloc, "…");
}

fn hasOpenSgr(bytes: []const u8) bool {
    var open = false;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, i, 0x1b)) |start| {
        const end = display_width.ansiSequenceEnd(bytes, start);
        if (end > start + 2 and bytes[start + 1] == '[' and bytes[end - 1] == 'm') {
            open = !isPureSgrReset(bytes[start + 2 .. end - 1]);
        }
        i = @max(end, start + 1);
    }
    return open;
}

fn isPureSgrReset(params: []const u8) bool {
    for (params) |byte| {
        if (byte != '0' and byte != ';') return false;
    }
    return true;
}

const EllipsisPlacement = enum {
    trailing,
    middle,
    prefix_biased,
};

pub fn appendSingleLineEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .trailing);
}

pub fn appendSingleLineMiddleEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .middle);
}

fn appendSingleLinePrefixBiasedEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .prefix_biased);
}

fn appendProjectedSingleLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    width: usize,
    placement: EllipsisPlacement,
) !void {
    if (width == 0) return;

    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(alloc);
    for (text) |byte| {
        try normalized.append(alloc, if (byte == '\n' or byte == '\r') ' ' else byte);
    }

    if (display_width.visibleWidth(normalized.items) <= width) {
        try out.appendSlice(alloc, normalized.items);
        return;
    }
    if (width == 1) {
        try out.appendSlice(alloc, "…");
        return;
    }

    const content_width = width - 1;
    switch (placement) {
        .trailing => {
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, content_width));
            try out.appendSlice(alloc, "…");
        },
        .middle => {
            const prefix_width = (content_width + 1) / 2;
            const suffix_width = content_width - prefix_width;
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, prefix_width));
            try out.appendSlice(alloc, "…");
            try out.appendSlice(alloc, display_width.suffixByWidth(normalized.items, suffix_width));
        },
        .prefix_biased => {
            const prefix_width = content_width - content_width / 4;
            const suffix_width = content_width - prefix_width;
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, prefix_width));
            try out.appendSlice(alloc, "…");
            try out.appendSlice(alloc, display_width.suffixByWidth(normalized.items, suffix_width));
        },
    }
}

pub fn appendAbsoluteColumn(alloc: Allocator, out: *std.ArrayList(u8), col: u16) !void {
    var buf: [16]u8 = undefined;
    const seq = try std.mem.print(&buf, "\x1b[{d}G", .{col});
    try out.appendSlice(alloc, seq);
}

/// Pads `out` with spaces until its visible width reaches `target_col`.
/// No-op when the row is already at or past the column.
/// Appends untrusted text as one line: control bytes escaped, whitespace
/// flattened, and the end ellipsized to `width` columns.
pub fn appendTerminalSafeSingleLine(alloc: Allocator, row: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    var encoded = try text_utils.encodeTerminalSafeInline(alloc, text, safe_single_line_bytes);
    defer encoded.deinit(alloc);
    try appendSingleLineEllipsized(alloc, row, encoded.bytes, width);
}

/// `appendClipped` for untrusted text: control bytes escaped and whitespace
/// flattened, as `appendTerminalSafeSingleLine` draws it, and the end cut at
/// `width` columns with no ellipsis.
pub fn appendTerminalSafeClipped(alloc: Allocator, row: *std.ArrayList(u8), text: []const u8, width: u16) !void {
    var encoded = try text_utils.encodeTerminalSafeInline(alloc, text, safe_single_line_bytes);
    defer encoded.deinit(alloc);
    try appendClipped(alloc, row, encoded.bytes, width);
}

/// `appendTerminalSafeSingleLine` that cuts the middle, for ids whose start
/// and end both matter.
pub fn appendTerminalSafeSingleLineMiddleEllipsized(alloc: Allocator, row: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    var encoded = try text_utils.encodeTerminalSafeInline(alloc, text, safe_single_line_bytes);
    defer encoded.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, row, encoded.bytes, width);
}

const safe_single_line_bytes = 4096;
/// Text longer than this is wider than any row, so only its start is measured.
const max_measured_bytes = 1024;
/// Room to flatten and escape `max_measured_bytes`, which can grow four times.
const measure_buffer_bytes = 12 * 1024;

/// Cells `appendTerminalSafeSingleLine` takes for `text` when it has room, so
/// a column sized with it fits what is drawn: line breaks and tabs become one
/// space, and control bytes become visible escapes.
pub fn terminalSafeSingleLineWidth(text: []const u8) usize {
    if (text.len == 0) return 0;
    if (text.len <= max_measured_bytes) {
        var plain = true;
        var prev_space = true;
        for (text) |byte| {
            if (byte >= 0x21 and byte <= 0x7e) {
                prev_space = false;
            } else if (byte == ' ' and !prev_space) {
                prev_space = true;
            } else {
                plain = false;
                break;
            }
        }
        if (plain and !prev_space) return text.len;
    }
    var buffer: [measure_buffer_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const measured = measuredPrefix(text);
    // The buffer holds every measured prefix, so this never runs; a wide
    // guess only makes the column give up its room to the others.
    const encoded = text_utils.encodeTerminalSafeInline(fixed.allocator(), measured, safe_single_line_bytes) catch
        return max_measured_bytes;
    return display_width.visibleWidth(encoded.bytes);
}

/// The start of `text` that flattens to about `max_measured_bytes`. A run of
/// whitespace flattens to one space, and leading whitespace to none, so a
/// long run cannot hide the text after it.
fn measuredPrefix(text: []const u8) []const u8 {
    var kept: usize = 0;
    var after_space = true;
    for (text, 0..) |byte, index| {
        if (std.ascii.isWhitespace(byte)) {
            if (!after_space) kept += 1;
            after_space = true;
            continue;
        }
        after_space = false;
        kept += 1;
        if (kept >= max_measured_bytes) return text[0 .. index + 1];
    }
    return text;
}

test "a long whitespace run does not hide the text after it from the measure" {
    const alloc = std.testing.allocator;
    const run = try alloc.alloc(u8, max_measured_bytes + 100);
    defer alloc.free(run);
    @memset(run, ' ');
    const leading = try std.mem.concat(alloc, u8, &.{ run, "after-spaces" });
    defer alloc.free(leading);
    const inner = try std.mem.concat(alloc, u8, &.{ "a", run, "b" });
    defer alloc.free(inner);
    @memset(run, '\n');
    const lines = try std.mem.concat(alloc, u8, &.{ run, "x" });
    defer alloc.free(lines);
    for ([_][]const u8{ leading, inner, lines }) |text| {
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try appendTerminalSafeSingleLine(alloc, &row, text, std.math.maxInt(usize));
        try std.testing.expectEqual(display_width.visibleWidth(row.items), terminalSafeSingleLineWidth(text));
    }
}

test "a single line's measured width matches the drawn text" {
    const alloc = std.testing.allocator;
    const long = try alloc.alloc(u8, 2 * max_measured_bytes);
    defer alloc.free(long);
    @memset(long, 'w');
    for ([_][]const u8{
        "",
        "plain",
        "provider07/model-0047-echo",
        "Claude Sonnet 4.5",
        " leading",
        "trailing ",
        "double  space",
        "line one\nline two",
        "  a\t\tb  ",
        "red \x1b[31mtext",
        "del\x7fchar",
        "caf\xc3\xa9 \xff",
        "日本語",
        long,
    }) |text| {
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try appendTerminalSafeSingleLine(alloc, &row, text, std.math.maxInt(usize));
        const drawn = display_width.visibleWidth(row.items);
        if (text.len <= max_measured_bytes) {
            try std.testing.expectEqual(drawn, terminalSafeSingleLineWidth(text));
        } else {
            try std.testing.expect(terminalSafeSingleLineWidth(text) <= drawn);
            try std.testing.expect(terminalSafeSingleLineWidth(text) > 200);
        }
    }
}

/// A dim label after `indent`, then its value from `value_col`; both
/// untrusted text.
pub fn composeFactRow(alloc: Allocator, label: []const u8, value: []const u8, width: u16, value_col: usize, value_style: []const u8, indent: usize) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.dim_style);
    if (width > 4) try row.appendNTimes(alloc, ' ', indent);
    const col = @min(value_col, width);
    try appendTerminalSafeSingleLine(alloc, &row, label, col -| indent);
    try appendSpacesToColumn(alloc, &row, col);
    try row.appendSlice(alloc, ui_render.reset_style);
    try row.appendSlice(alloc, value_style);
    try appendTerminalSafeSingleLine(alloc, &row, value, @as(usize, width) -| col);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// One styled line of untrusted text, indented.
pub fn composeTextRow(alloc: Allocator, text: []const u8, width: u16, style: []const u8, indent: usize) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, style);
    if (indent > 0) try row.appendNTimes(alloc, ' ', @min(indent, width));
    try appendTerminalSafeSingleLine(alloc, &row, text, @as(usize, width) -| indent);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// The marker and the space after it.
pub const loading_marker_width: usize = 2;

/// Puts fx's working marker in a row that shows something loading, such as a
/// server that connects: the `•` of `• Thinking`, blinking with it at
/// animation phase `phase`. Its off half is blank, so the text after it stays
/// still. Returns the columns it took, 0 when `room` is too narrow for it.
/// A frame that shows it must keep animation frames coming, through
/// `ComposedFooterFrame.loading_marker_visible`.
pub fn appendLoadingMarker(alloc: Allocator, row: *std.ArrayList(u8), phase: i16, room: usize) !usize {
    if (room < loading_marker_width) return 0;
    if (render_request.markerBlinkVisible(phase)) {
        try row.appendSlice(alloc, ui_render.permission_auto_style);
        try row.appendSlice(alloc, "•");
        try row.appendSlice(alloc, ui_render.reset_style);
        try row.append(alloc, ' ');
    } else {
        try row.appendSlice(alloc, "  ");
    }
    return loading_marker_width;
}

pub fn appendSpacesToColumn(alloc: Allocator, out: *std.ArrayList(u8), target_col: usize) !void {
    const current = display_width.visibleWidthIgnoringAnsi(out.items);
    if (current >= target_col) return;
    try out.appendNTimes(alloc, ' ', target_col - current);
}

test "the loading marker blinks with the working marker and keeps its two columns when off" {
    const alloc = std.testing.allocator;
    var on: std.ArrayList(u8) = .empty;
    defer on.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), try appendLoadingMarker(alloc, &on, 0, 10));
    const lit = try std.mem.concat(alloc, u8, &.{ ui_render.permission_auto_style, "•", ui_render.reset_style, " " });
    defer alloc.free(lit);
    try std.testing.expectEqualStrings(lit, on.items);

    var off: std.ArrayList(u8) = .empty;
    defer off.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), try appendLoadingMarker(alloc, &off, render_request.blink_half_period_frames - render_request.animation_padding, 10));
    try std.testing.expectEqualStrings("  ", off.items);

    // Without room for both columns, it takes none.
    var tight: std.ArrayList(u8) = .empty;
    defer tight.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), try appendLoadingMarker(alloc, &tight, 0, 1));
    try std.testing.expectEqualStrings("", tight.items);
}

test "clipped image badge closes OSC 8 before following cells" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try image_attachments.writeImageBadgeClipped(&out.writer, 1, "/tmp/a.png", 1);
    try out.writer.writeAll("Z");

    var grid = try vt_emulator.Grid.init(alloc, 8, 1);
    defer grid.deinit();
    try grid.feed(out.written());

    const badge_cell = grid.cellAt(1, 1).?;
    const following_cell = grid.cellAt(1, 2).?;
    try std.testing.expectEqual(@as(u21, '['), badge_cell.codepoint);
    try std.testing.expect(badge_cell.style.hyperlink_id != 0);
    try std.testing.expectEqual(@as(u21, 'Z'), following_cell.codepoint);
    try std.testing.expect(following_cell.style.eql(.{}));
}

test "footer tiny widths clip prefixes and suppress content units" {
    const alloc = std.testing.allocator;
    const input = "界\xcc\x81\n[Image #5]";

    var zero: std.ArrayList(u8) = .empty;
    defer zero.deinit(alloc);
    try appendClipped(alloc, &zero, input, 0);
    try std.testing.expectEqual(@as(usize, 0), zero.items.len);

    var two: std.ArrayList(u8) = .empty;
    defer two.deinit(alloc);
    try appendClipped(alloc, &two, input, 2);
    try std.testing.expect(std.unicode.utf8ValidateSlice(two.items));
    try std.testing.expectEqualStrings("界\xcc\x81", two.items);
}

fn expectClipped(text: []const u8, width: u16, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try appendClipped(alloc, &row, text, width);
    try std.testing.expectEqualStrings(expected, row.items);
}

test "a cut leaves out the escapes of the character it leaves out" {
    try expectClipped("abc\x1b[31mdef", 3, "abc");
    try expectClipped("abc\x1b[0;1mdef", 3, "abc");
    try expectClipped("abc\x1b]8;;https://fx.sh/a\x1b\\def\x1b]8;;\x1b\\", 3, "abc");
    try expectClipped("abc\x1b[1m\ndef", 3, "abc");
    try expectClipped("abc\x1b[7m界", 4, "abc");
}

test "a cut keeps the escapes after the drawn text that only turn styles off" {
    try expectClipped("\x1b[1mabc\x1b[0mdef", 3, "\x1b[1mabc\x1b[0m");
    try expectClipped("\x1b[1mabc\x1b[m\x1b[31mdef", 3, "\x1b[1mabc\x1b[m");
    try expectClipped("\x1b[1mabc\x1b[22m\x1b[38;5;75mdef", 3, "\x1b[1mabc\x1b[22m");
    try expectClipped("\x1b[4;31mabc\x1b[24;39m\x1b[2Gdef", 3, "\x1b[4;31mabc\x1b[24;39m");
}

test "a cut keeps each style end that the terminal reads as one" {
    // The cut reads each of these as a style end, as the terminal does, so no
    // style stays on for what the caller writes next.
    for ([_][]const u8{ "\x1b[1;0m", "\x1b[00m", "\x1b[022m", "\x1b[38;0m", "\x1b[59m" }) |end| {
        const alloc = std.testing.allocator;
        const text = try std.mem.concat(alloc, u8, &.{ "\x1b[1;4mabc", end, "def" });
        defer alloc.free(text);
        const want = try std.mem.concat(alloc, u8, &.{ "\x1b[1;4mabc", end });
        defer alloc.free(want);
        try expectClipped(text, 3, want);
    }
    // What the caller writes after the cut draws outside the ended style.
    const alloc = std.testing.allocator;
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try appendClipped(alloc, &row, "\x1b[1;4mabc\x1b[1;0mdef", 3);
    try row.appendSlice(alloc, "\x1b[38;5;245m…");
    var grid = try vt_emulator.Grid.init(alloc, 8, 1);
    defer grid.deinit();
    try grid.feed(row.items);
    try std.testing.expect(grid.cellAt(1, 4).?.style.eql(.{ .fg = .{ .indexed = 245 } }));
}

test "a cut that draws nothing writes nothing, not even a style off" {
    // The reset is for text the cut leaves out; written, it would end the
    // caller's own style before what the caller writes next.
    try expectClipped("\x1b[0m\u{754c}", 1, "");
    try expectClipped("\x1b[22m\x1b]8;;https://fx.sh/a\x1b\\\u{754c}", 1, "");
    // A zero-width mark fits any width, but with no column drawn the cut
    // writes neither the mark nor the style or link before it.
    try expectClipped("\x1b[1m\u{0301}\u{754c}", 1, "");
    try expectClipped("\x1b]8;;https://fx.sh/a\x1b\\\u{0301}\u{754c}", 1, "");
    // A mark after a drawn character stays with it.
    try expectClipped("a\u{0301}\u{754c}", 2, "a\u{0301}");
}

test "a cut closes the link that the drawn text leaves open, once" {
    const link_open = "\x1b]8;;https://fx.sh/a\x1b\\";
    try expectClipped(link_open ++ "abcdef\x1b]8;;\x1b\\", 3, link_open ++ "abc" ++ transcript_blocks.link_close);
    try expectClipped(link_open ++ "abc\x1b]8;;\x07def", 3, link_open ++ "abc" ++ transcript_blocks.link_close);
    try expectClipped(link_open ++ "ab\x1b]8;;\x1b\\cdef", 3, link_open ++ "ab\x1b]8;;\x1b\\c");

    // As `appendHintCut` in input_presentation.zig ends a cut, with its
    // style and "…": the marker is out of the link, and out of the bold and
    // inverse that open for the text left out.
    const alloc = std.testing.allocator;
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try appendClipped(alloc, &row, link_open ++ "abc\x1b[1;7mdef\x1b]8;;\x1b\\", 3);
    try row.appendSlice(alloc, "\x1b[38;5;245m…");
    var grid = try vt_emulator.Grid.init(alloc, 8, 1);
    defer grid.deinit();
    try grid.feed(row.items);
    try std.testing.expect(grid.cellAt(1, 3).?.style.hyperlink_id != 0);
    const marker = grid.cellAt(1, 4).?;
    try std.testing.expectEqual(@as(u21, 0x2026), marker.codepoint);
    try std.testing.expect(marker.style.eql(.{ .fg = .{ .indexed = 245 } }));
}

test "text that fits keeps every escape, and a link the caller opened stays open" {
    try expectClipped("\x1b[1mabc\x1b[0m\x1b]8;;\x1b\\", 3, "\x1b[1mabc\x1b[0m\x1b]8;;\x1b\\");
    try expectClipped("\x1b]8;;https://fx.sh/a\x1b\\abc", 3, "\x1b]8;;https://fx.sh/a\x1b\\abc");
    try expectClipped("abcdef", 3, "abc");
}

test "footer clipping never splits Unicode display units" {
    const alloc = std.testing.allocator;
    const emoji = "\u{1F469}\u{200D}\u{1F4BB}";

    var narrow: std.ArrayList(u8) = .empty;
    defer narrow.deinit(alloc);
    try appendClipped(alloc, &narrow, emoji, 1);
    try std.testing.expectEqualStrings("", narrow.items);

    var exact: std.ArrayList(u8) = .empty;
    defer exact.deinit(alloc);
    try appendClipped(alloc, &exact, emoji, 2);
    try std.testing.expectEqualStrings(emoji, exact.items);

    const text_presentation = "\u{2600}\u{FE0E}";
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try appendClipped(alloc, &text, text_presentation, 1);
    try std.testing.expectEqualStrings(text_presentation, text.items);
}

test "single line ellipsis projections preserve semantic tails" {
    const alloc = std.testing.allocator;

    var trailing: std.ArrayList(u8) = .empty;
    defer trailing.deinit(alloc);
    try appendSingleLineEllipsized(alloc, &trailing, "abcdef", 4);
    try std.testing.expectEqualStrings("abc…", trailing.items);

    var middle: std.ArrayList(u8) = .empty;
    defer middle.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &middle, "abcdef", 5);
    try std.testing.expectEqualStrings("ab…ef", middle.items);

    var prefix_biased: std.ArrayList(u8) = .empty;
    defer prefix_biased.deinit(alloc);
    try appendSingleLinePrefixBiasedEllipsized(alloc, &prefix_biased, "abcdefghijkl", 7);
    try std.testing.expectEqualStrings("abcde…l", prefix_biased.items);

    var exact: std.ArrayList(u8) = .empty;
    defer exact.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &exact, "a\nb", 3);
    try std.testing.expectEqualStrings("a b", exact.items);

    var one: std.ArrayList(u8) = .empty;
    defer one.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &one, "界a", 1);
    try std.testing.expectEqualStrings("…", one.items);

    var unicode: std.ArrayList(u8) = .empty;
    defer unicode.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &unicode, "界abcdef", 5);
    try std.testing.expectEqualStrings("界…ef", unicode.items);
    try std.testing.expectEqual(@as(usize, 5), display_width.visibleWidth(unicode.items));

    var zero: std.ArrayList(u8) = .empty;
    defer zero.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &zero, "abcdef", 0);
    try std.testing.expectEqual(@as(usize, 0), zero.items.len);
}

test "an ellipsized end never starts with the mark of a character the cut left out" {
    const alloc = std.testing.allocator;
    const accent = "\u{301}";
    const Case = struct { text: []const u8, width: usize, placement: EllipsisPlacement, expected: []const u8 };
    for ([_]Case{
        .{ .text = "aaa漢" ++ accent, .width = 4, .placement = .middle, .expected = "aa…" },
        .{ .text = "aaa漢" ++ accent ++ "x", .width = 4, .placement = .middle, .expected = "aa…x" },
        .{ .text = "aaaa漢" ++ accent ++ "x", .width = 5, .placement = .prefix_biased, .expected = "aaa…x" },
    }) |case| {
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try appendProjectedSingleLine(alloc, &row, case.text, case.width, case.placement);
        try std.testing.expectEqualStrings(case.expected, row.items);
    }
}

test "a cut leaves out a combining mark that follows an escape before a dropped character" {
    try expectClipped("ab\x1b[1m\u{0301}cd", 2, "ab");
    try expectClipped("ab\x1b[0m\u{0301}cd", 2, "ab\x1b[0m");
}

test "appendClippedEllipsized preserves escape sequences and closes open styles and links" {
    const alloc = std.testing.allocator;
    const link_open = "\x1b]8;;https://fx.sh/docs\x1b\\";
    const cases = [_]struct { text: []const u8, width: u16, expected: []const u8 }{
        .{ .text = "\x1b[7mabcdef\x1b[0m", .width = 0, .expected = "" },
        .{ .text = "\x1b[7mabcdef\x1b[0m", .width = 1, .expected = "…" },
        .{ .text = "\x1b[7mabcdef\x1b[0m", .width = 4, .expected = "\x1b[7mabc\x1b[0m…" },
        .{ .text = "\x1b[7mabc\x1b[0mdef", .width = 4, .expected = "\x1b[7mabc\x1b[0m…" },
        .{ .text = "\x1b[38;5;0245m\x1b[7ma\x1b[0m\x1b[38;5;0245mnd tell fx", .width = 2, .expected = "\x1b[38;5;0245m\x1b[7ma\x1b[0m…" },
        .{ .text = "\x1b[38;5;0245m\x1b[7ma\x1b[0m\x1b[38;5;0245mnd tell fx", .width = 6, .expected = "\x1b[38;5;0245m\x1b[7ma\x1b[0m\x1b[38;5;0245mnd t\x1b[0m…" },
        .{ .text = link_open ++ "\x1b[4mabcdef\x1b[24m\x1b]8;;\x1b\\", .width = 4, .expected = link_open ++ "\x1b[4mabc" ++ transcript_blocks.link_close ++ "\x1b[0m…" },
        .{ .text = link_open ++ "abcdef\x07", .width = 4, .expected = link_open ++ "abc" ++ transcript_blocks.link_close ++ "…" },
        .{ .text = "plain text", .width = 5, .expected = "plai…" },
        .{ .text = "\x1b[1m界abcdef\x1b[0m", .width = 2, .expected = "…" },
        .{ .text = "\x1b[1m界abcdef\x1b[0m", .width = 3, .expected = "\x1b[1m界\x1b[0m…" },
        .{ .text = "\x1b[1mabc\x1b[0m", .width = 3, .expected = "\x1b[1mabc\x1b[0m" },
    };
    for (cases) |case| {
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try appendClippedEllipsized(alloc, &row, case.text, case.width);
        try std.testing.expectEqualStrings(case.expected, row.items);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= case.width);
    }

    // Sweep every width on a styled placeholder with reverse video and OSC-8 link:
    // never emit an incomplete escape, and ensure "…" draws with plain style.
    const styled = "Apply once, \x1b[0m\x1b[38;5;0245m\x1b[7ma\x1b[0m\x1b[38;5;0245mnd " ++ link_open ++ "\x1b[4m日本語😀\x1b[24m\x1b]8;;\x1b\\ tail";
    var w: u16 = 0;
    while (w <= 48) : (w += 1) {
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try appendClippedEllipsized(alloc, &row, styled, w);
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, row.items, i, 0x1b)) |start| {
            const end = display_width.ansiSequenceEnd(row.items, start);
            try std.testing.expect(display_width.ansiSequenceComplete(row.items, start, end));
            i = end;
        }
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= w);
        if (w > 0 and !display_width.fitsWidthIgnoringAnsi(styled, w)) {
            var grid = try vt_emulator.Grid.init(alloc, w, 1);
            defer grid.deinit();
            try grid.feed(row.items);
            const shown_width = display_width.visibleWidthIgnoringAnsi(row.items);
            const marker = grid.cellAt(1, @intCast(shown_width)).?;
            try std.testing.expectEqual(@as(u21, 0x2026), marker.codepoint);
            try std.testing.expect(marker.style.eql(.{}));
        }
    }
}
