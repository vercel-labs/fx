const std = @import("std");
const builtin = @import("builtin");
const unicode_data = @import("unicode_display_data.zig");

const PackedRange = packed struct(u32) {
    first: u18,
    span: u14,
};

fn packedRangeCount(comptime source: []const unicode_data.Range) comptime_int {
    @setEvalBranchQuota(10_000);
    const max_span: u21 = std.math.maxInt(u14);
    var count: usize = 0;
    for (source) |range| {
        count += @as(usize, @intCast((range.last - range.first) / (max_span + 1))) + 1;
    }
    return count;
}

fn packRanges(comptime source: []const unicode_data.Range) [packedRangeCount(source)]PackedRange {
    @setEvalBranchQuota(10_000);
    const max_span: u21 = std.math.maxInt(u14);
    var encoded: [packedRangeCount(source)]PackedRange = undefined;
    var index: usize = 0;
    for (source) |range| {
        var first = range.first;
        while (first <= range.last) {
            const span: u14 = @intCast(@min(range.last - first, max_span));
            encoded[index] = .{ .first = @intCast(first), .span = span };
            index += 1;
            first += @as(u21, span) + 1;
        }
    }
    return encoded;
}

const wide_ranges = packRanges(&unicode_data.wide_ranges);
const emoji_presentation_ranges = packRanges(&unicode_data.emoji_presentation_ranges);
const emoji_modifier_ranges = packRanges(&unicode_data.emoji_modifier_ranges);
const variation_bases = packRanges(&unicode_data.variation_bases);
// The packed ranges reach U+3FFFF; the Ambiguous ranges above it (the
// variation selectors supplement and the private use planes) are the last
// three, checked as they are.
const ambiguous_high_ranges = 3;
const ambiguous_ranges = packRanges(unicode_data.ambiguous_ranges[0 .. unicode_data.ambiguous_ranges.len - ambiguous_high_ranges]);
// The last Mn range is the Variation Selectors Supplement (U+E0100..U+E01EF),
// checked directly above U+3FFFF.
const combining_high_ranges = 1;
const combining_ranges = packRanges(unicode_data.combining_ranges[0 .. unicode_data.combining_ranges.len - combining_high_ranges]);

const RgiNode = packed struct(u32) {
    edge_start: u13,
    edge_len: u8,
    terminal: bool,
    padding: u10 = 0,
};

const RgiEdge = extern struct {
    cp_id: u8,
    child: u8,
};

const rgi_build = blk: {
    @setEvalBranchQuota(4_000_000);
    const orig_nodes = unicode_data.rgi_trie_nodes;
    const orig_edges = unicode_data.rgi_trie_edges;

    var codepoints: [256]u21 = undefined;
    var codepoint_count: usize = 0;
    var orig_edge_cp_ids: [orig_edges.len]u8 = undefined;
    for (orig_edges, 0..) |edge, edge_index| {
        if (edge.child <= edge_index) {
            @compileError("RGI trie is no longer topologically ordered");
        }
        var found: ?u8 = null;
        for (codepoints[0..codepoint_count], 0..) |cp, idx| {
            if (cp == edge.codepoint) {
                found = @intCast(idx);
                break;
            }
        }
        if (found == null) {
            if (codepoint_count >= 256) @compileError("RGI trie edge alphabet no longer fits in u8");
            found = @intCast(codepoint_count);
            codepoints[codepoint_count] = edge.codepoint;
            codepoint_count += 1;
        }
        orig_edge_cp_ids[edge_index] = found.?;
    }

    // Bottom-up DAFSA minimization: children always have higher indices than
    // their parent, so iterating in reverse assigns every child's canonical ID
    // before its parent is hashed.
    const hash_cap = 1024;
    var hash_slots: [hash_cap]?u16 = @splat(null);
    var node_map: [orig_nodes.len]u8 = undefined;
    var min_nodes: [512]RgiNode = undefined;
    var min_edges: [orig_edges.len]RgiEdge = undefined;
    var min_node_count: usize = 0;
    var min_edge_count: usize = 0;

    var orig_idx: usize = orig_nodes.len;
    while (orig_idx > 0) {
        orig_idx -= 1;
        const onode = orig_nodes[orig_idx];
        var h: u32 = if (onode.terminal) 0x9e3779b1 else 0x85ebca6b;
        h = (h ^ onode.edge_len) *% 16777619;
        var k: usize = 0;
        while (k < onode.edge_len) : (k += 1) {
            const eidx = onode.edge_start + k;
            const cp_id = orig_edge_cp_ids[eidx];
            const child_id = node_map[orig_edges[eidx].child];
            h = (h ^ (@as(u32, cp_id) << 8 | child_id)) *% 16777619;
        }

        var slot = h & (hash_cap - 1);
        var matched: ?u8 = null;
        while (hash_slots[slot]) |cand_idx| {
            const cand = min_nodes[cand_idx];
            if (cand.terminal == onode.terminal and cand.edge_len == onode.edge_len) {
                var same = true;
                var j: usize = 0;
                while (j < onode.edge_len) : (j += 1) {
                    const eidx = onode.edge_start + j;
                    const ce = min_edges[cand.edge_start + j];
                    if (ce.cp_id != orig_edge_cp_ids[eidx] or ce.child != node_map[orig_edges[eidx].child]) {
                        same = false;
                        break;
                    }
                }
                if (same) {
                    matched = @intCast(cand_idx);
                    break;
                }
            }
            slot = (slot + 1) & (hash_cap - 1);
        }

        if (matched) |existing| {
            node_map[orig_idx] = existing;
        } else {
            if (min_node_count >= 256) @compileError("Minimized RGI DAFSA no longer fits in u8 node IDs");
            const new_id: u8 = @intCast(min_node_count);
            const edge_start = min_edge_count;
            var j: usize = 0;
            while (j < onode.edge_len) : (j += 1) {
                const eidx = onode.edge_start + j;
                min_edges[min_edge_count] = .{
                    .cp_id = orig_edge_cp_ids[eidx],
                    .child = node_map[orig_edges[eidx].child],
                };
                min_edge_count += 1;
            }
            min_nodes[min_node_count] = .{
                .edge_start = @intCast(edge_start),
                .edge_len = @intCast(onode.edge_len),
                .terminal = onode.terminal,
            };
            hash_slots[slot] = @intCast(min_node_count);
            min_node_count += 1;
            node_map[orig_idx] = new_id;
        }
    }

    const final_nodes = min_nodes[0..min_node_count].*;
    const final_edges = min_edges[0..min_edge_count].*;
    const final_codepoints = codepoints[0..codepoint_count].*;
    break :blk .{
        .root = node_map[0],
        .nodes = final_nodes,
        .edges = final_edges,
        .codepoints = final_codepoints,
    };
};

const RgiData = @TypeOf(rgi_build);
const rgi_data: RgiData = rgi_build;

pub const DecodedRune = struct {
    len: usize,
    codepoint: u21,
};

pub const DisplayUnit = struct {
    byte_len: usize,
    cell_width: usize,
};

/// The most cells one unit takes: a wide character or an emoji sequence
/// takes two, and `displayUnitAt` gives no unit more. So a row this wide or
/// wider holds every unit.
pub const max_cell_width: usize = 2;

pub noinline fn visibleWidth(text: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const unit = displayUnitAt(text, i);
        width +|= unit.cell_width;
        i += unit.byte_len;
    }
    return width;
}

// Same as visibleWidth, but skips over ANSI escape sequences so callers can
// measure the rendered cell width of text that already contains styling.
pub noinline fn visibleWidthIgnoringAnsi(text: []const u8) usize {
    var scan: VisibleWidthScan = .{ .text = text };
    while (scan.next()) |_| {}
    return scan.width;
}

/// Reads `text` for `visibleWidthIgnoringAnsi` one escape sequence or display
/// unit at a time, so a caller can count each step's bytes as work.
pub const VisibleWidthScan = struct {
    text: []const u8,
    index: usize = 0,
    /// The width of the text read so far.
    width: usize = 0,

    /// Reads the next escape sequence or display unit, and returns how many
    /// bytes it read, or null at the end of the text.
    pub fn next(self: *VisibleWidthScan) ?usize {
        if (self.index >= self.text.len) return null;
        const start = self.index;
        if (self.text[start] == 0x1b) {
            self.index = ansiSequenceEnd(self.text, start);
        } else {
            const unit = displayUnitAt(self.text, start);
            self.width +|= unit.cell_width;
            self.index += unit.byte_len;
        }
        return self.index - start;
    }
};

/// Whether `text`, without its ANSI escape sequences, fits `max_width`
/// columns: `visibleWidthIgnoringAnsi(text) <= max_width`. It stops at the
/// first unit that does not fit, so it reads at most one unit past the
/// columns, not the whole text.
pub noinline fn fitsWidthIgnoringAnsi(text: []const u8, max_width: usize) bool {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = ansiSequenceEnd(text, i);
            continue;
        }
        const unit = displayUnitAt(text, i);
        if (unit.cell_width > max_width - width) return false;
        width += unit.cell_width;
        i += unit.byte_len;
    }
    return true;
}

// Returns the first variant whose visible width fits max_width, falling back
// to the last (shortest) variant so callers always get something to clip.
pub noinline fn widestFitting(variants: []const []const u8, max_width: usize) []const u8 {
    std.debug.assert(variants.len > 0);
    for (variants) |variant| {
        if (visibleWidth(variant) <= max_width) return variant;
    }
    return variants[variants.len - 1];
}

pub noinline fn prefixByWidth(text: []const u8, max_width: usize) []const u8 {
    if (max_width == 0) return "";

    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const unit = displayUnitAt(text, i);
        if (unit.cell_width > max_width - width) break;
        width += unit.cell_width;
        i += unit.byte_len;
    }
    return text[0..i];
}

// Same as prefixByWidth, but skips ANSI escape sequences so callers can clip
// text that already carries styling bytes without the escape sequences eating
// into the width budget.
pub noinline fn prefixByWidthIgnoringAnsi(text: []const u8, max_width: usize) []const u8 {
    return countedPrefixByWidthIgnoringAnsi(text, max_width, no_work) catch |err| switch (err) {};
}

/// The `work` of a plain scan: each plain scan is its counted form with this,
/// so the two read the text the same way.
const NoWork = struct {
    pub fn consume(_: NoWork, _: usize) error{}!void {}
};

pub const no_work: NoWork = .{};

/// `prefixByWidthIgnoringAnsi` that hands the bytes of each escape sequence
/// and display unit it reads to `work.consume(bytes)`, which can end the scan
/// with an error. So a caller can stop a long run of zero-width units, which
/// take no width (`transcript_blocks`, R2.1).
pub fn countedPrefixByWidthIgnoringAnsi(text: []const u8, max_width: usize, work: anytype) ![]const u8 {
    if (max_width == 0) return "";

    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const step_start = i;
        if (text[i] == 0x1b) {
            i = ansiSequenceEnd(text, i);
            try work.consume(i - step_start);
            continue;
        }
        const unit = displayUnitAt(text, i);
        try work.consume(unit.byte_len);
        if (unit.cell_width > max_width - width) break;
        width += unit.cell_width;
        i += unit.byte_len;
    }
    return text[0..i];
}

/// The prefix of `text` that fits in `max_width` columns, for a cut that a
/// marker follows. Unlike `prefixByWidthIgnoringAnsi`, which keeps every
/// sequence before the first unit that does not fit, the sequences right
/// before that unit, and zero-width marks right after them, go with it and
/// stay out: a style or a link that opens for the text the cut leaves out
/// does not reach the marker. When the whole text fits, it is the prefix.
pub noinline fn cutPrefixIgnoringAnsi(text: []const u8, max_width: usize) []const u8 {
    return countedCutPrefixIgnoringAnsi(text, max_width, no_work) catch |err| switch (err) {};
}

/// `cutPrefixIgnoringAnsi` that hands the bytes it reads to `work`, as
/// `countedPrefixByWidthIgnoringAnsi` does.
pub fn countedCutPrefixIgnoringAnsi(text: []const u8, max_width: usize, work: anytype) ![]const u8 {
    if (max_width == 0) return "";
    return cutPrefix(text, max_width, .keep, work);
}

/// `text` without the sequences at its end, and the zero-width marks right
/// after them, for a piece of a longer text that a marker follows: an opener
/// there is for the text after the piece.
pub fn withoutTrailingSequences(text: []const u8) []const u8 {
    return cutPrefix(text, std.math.maxInt(usize), .drop, no_work) catch |err| switch (err) {};
}

/// The prefix of `text` that fits in `max_width` columns, without the
/// sequences of the first unit that does not fit. When every unit fits,
/// `tail` says whether the sequences after the last one stay. The bytes it
/// reads go to `work`.
fn cutPrefix(text: []const u8, max_width: usize, tail: enum { keep, drop }, work: anytype) ![]const u8 {
    var width: usize = 0;
    var cut: usize = 0;
    while (cut < text.len) {
        var unit_start = cut;
        while (unit_start < text.len) {
            if (text[unit_start] == 0x1b) {
                const sequence_start = unit_start;
                unit_start = ansiSequenceEnd(text, unit_start);
                try work.consume(unit_start - sequence_start);
                continue;
            }
            // Only after a sequence: a mark right after a drawn unit is that
            // unit's.
            const marks_end = if (unit_start > cut) try countedZeroWidthMarksEnd(text, unit_start, work) else unit_start;
            if (marks_end == unit_start) break;
            unit_start = marks_end;
        }
        if (unit_start >= text.len) return if (tail == .keep) text else text[0..cut];
        const unit = displayUnitAt(text, unit_start);
        try work.consume(unit.byte_len);
        if (unit.byte_len == 0 or unit.cell_width > max_width - width) break;
        width += unit.cell_width;
        cut = unit_start + unit.byte_len;
    }
    return text[0..cut];
}

/// The end of the zero-width units that start at `start` in `text`, before
/// the next sequence. A cut that leaves out a character leaves out these
/// marks of it too, so they do not join what the caller draws next to the
/// kept text.
pub fn zeroWidthMarksEnd(text: []const u8, start: usize) usize {
    return countedZeroWidthMarksEnd(text, start, no_work) catch |err| switch (err) {};
}

/// `zeroWidthMarksEnd` that hands the bytes of each unit it reads to `work`.
fn countedZeroWidthMarksEnd(text: []const u8, start: usize, work: anytype) !usize {
    var end = start;
    while (end < text.len and text[end] != 0x1b) {
        const unit = displayUnitAt(text, end);
        try work.consume(unit.byte_len);
        if (unit.byte_len == 0 or unit.cell_width > 0) break;
        end += unit.byte_len;
    }
    return end;
}

/// Where the zero-width marks at `text[start..]` end: the ones that go with
/// the character before them when a row draws it as `?` because it is wider
/// than the row (`transcript_blocks.unitOnRow`). Such a row has one column
/// for text, where a tab moves no column, so the terminal joins a mark after
/// a tab to the character's cell, and the tabs before a mark go with the
/// marks too. A mark is never ASCII, so a line break, a sequence,
/// or a tab that no mark follows ends them.
pub fn marksRunEnd(text: []const u8, start: usize) usize {
    var end = start;
    while (true) {
        var marks_start = end;
        while (marks_start < text.len and text[marks_start] == '\t') marks_start += 1;
        const marks_end = nonAsciiMarksEnd(text, marks_start);
        if (marks_end == marks_start) return end;
        end = marks_end;
    }
}

/// Whether the marks that `marksRunEnd` ended at `end` can go on in the text
/// that comes after `text`: only tabs follow them, so a mark that starts the
/// next piece still goes with the character. A writer that takes a text in
/// pieces carries this to the next piece.
pub fn marksRunGoesOn(text: []const u8, end: usize) bool {
    for (text[end..]) |byte| if (byte != '\t') return false;
    return true;
}

/// The end of the zero-width units at `text[start..]` that are not ASCII. It
/// stops at the first ASCII byte, such as a tab, a line break, or an escape,
/// without reading past it, so `marksRunEnd` reads each unit of a run once.
pub fn nonAsciiMarksEnd(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and text[end] >= 0x80) {
        const unit = displayUnitAt(text, end);
        if (unit.byte_len == 0 or unit.cell_width > 0) break;
        end += unit.byte_len;
    }
    return end;
}

test "the marks that go with a character drawn as ? read each unit of a long tab-separated run once" {
    const alloc = std.testing.allocator;
    const pairs = 4096;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..pairs) |_| try text.appendSlice(alloc, "\t\u{301}");
    const reads_before = unitReadsForTest();
    try std.testing.expectEqual(text.items.len, marksRunEnd(text.items, 0));
    try std.testing.expect(unitReadsForTest() - reads_before <= 2 * pairs + 2);
}

// At one column a tab moves no column, so the terminal joins a mark
// after it to the cell before: tmux 3.6 draws `?\t\u{301}` as one `?` with
// the accent.
test "the marks that go with a character drawn as ? go on past a tab that a mark follows" {
    const Case = struct { text: []const u8, end: usize, goes_on: bool };
    const cases = [_]Case{
        .{ .text = "\u{301}\u{302}x", .end = 4, .goes_on = false },
        .{ .text = "\t\u{301}x", .end = 3, .goes_on = false },
        .{ .text = "\t\t\u{301}\t\u{302}x", .end = 7, .goes_on = false },
        .{ .text = "\u{301}\t\t", .end = 2, .goes_on = true },
        .{ .text = "\t", .end = 0, .goes_on = true },
        .{ .text = "", .end = 0, .goes_on = true },
        // A tab that no mark follows, a line break, a space, and a sequence
        // end the marks.
        .{ .text = "\tx", .end = 0, .goes_on = false },
        .{ .text = "\u{301}\tx", .end = 2, .goes_on = false },
        .{ .text = "\u{301}\n\u{302}", .end = 2, .goes_on = false },
        .{ .text = "\t \u{301}", .end = 0, .goes_on = false },
        .{ .text = "\t\x1b[1m\u{301}", .end = 0, .goes_on = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(case.text)});
        const end = marksRunEnd(case.text, 0);
        try std.testing.expectEqual(case.end, end);
        try std.testing.expectEqual(case.goes_on, marksRunGoesOn(case.text, end));
    }
}

/// The end of `text` that fits `max_width` columns. A cut leaves out the
/// zero-width marks, such as a combining accent, of the last character it
/// leaves out, which would join what the caller draws before the kept end.
pub noinline fn suffixByWidth(text: []const u8, max_width: usize) []const u8 {
    if (max_width == 0) return text[text.len..];

    var remaining = visibleWidth(text);
    if (remaining <= max_width) return text;

    var i: usize = 0;
    while (i < text.len and remaining > max_width) {
        const unit = displayUnitAt(text, i);
        remaining -= unit.cell_width;
        i += unit.byte_len;
    }
    return text[zeroWidthMarksEnd(text, i)..];
}

// Same as suffixByWidth, but ANSI-aware. Walks forward so escape sequences
// stay attached to the visible rune that follows them; splitting an OSC-8
// open/close pair would leak a dangling hyperlink into the terminal. Marks
// right after the cut are left out, as in suffixByWidth.
pub noinline fn suffixByWidthIgnoringAnsi(text: []const u8, max_width: usize) []const u8 {
    if (max_width == 0) return text[text.len..];

    const total = visibleWidthIgnoringAnsi(text);
    if (total <= max_width) return text;

    var remaining = total;
    var i: usize = 0;
    while (i < text.len and remaining > max_width) {
        if (text[i] == 0x1b) {
            i = ansiSequenceEnd(text, i);
            continue;
        }
        const unit = displayUnitAt(text, i);
        remaining -= unit.cell_width;
        i += unit.byte_len;
    }
    return text[zeroWidthMarksEnd(text, i)..];
}

/// How many display units tests have read, so a test can pin how much work
/// a layout does without reading a clock (`RULES.md` R7.3).
threadlocal var test_unit_reads: usize = 0;

pub fn unitReadsForTest() usize {
    comptime std.debug.assert(builtin.is_test);
    return test_unit_reads;
}

pub noinline fn displayUnitAt(text: []const u8, index: usize) DisplayUnit {
    if (builtin.is_test) test_unit_reads += 1;
    if (index >= text.len) return .{ .byte_len = 0, .cell_width = 0 };

    const first_byte = text[index];
    const may_start_keycap = isKeycapBase(first_byte) and
        hasRgiKeycapSuffix(text, index + 1);
    if (first_byte < 0x80 and !may_start_keycap) {
        const cell_width: usize = if (first_byte == 0 or first_byte < 32 or first_byte == 0x7f) 0 else 1;
        return .{ .byte_len = 1, .cell_width = cell_width };
    }

    const rgi_len = matchRgiSequence(text, index);
    if (rgi_len != 0) return .{ .byte_len = rgi_len, .cell_width = max_cell_width };

    const first = decodeNextRune(text, index);
    const next_index = index + first.len;
    if (next_index < text.len and isInRanges(first.codepoint, &variation_bases)) {
        const selector = decodeNextRune(text, next_index);
        if (selector.codepoint == 0xfe0e) {
            const cell_width: usize = if (isInRanges(first.codepoint, &wide_ranges)) max_cell_width else 1;
            return .{ .byte_len = first.len + selector.len, .cell_width = cell_width };
        }
        if (selector.codepoint == 0xfe0f) {
            return .{ .byte_len = first.len + selector.len, .cell_width = max_cell_width };
        }
    }

    return .{ .byte_len = first.len, .cell_width = runeWidth(first.codepoint) };
}

fn isKeycapBase(byte: u8) bool {
    return byte == '#' or byte == '*' or (byte >= '0' and byte <= '9');
}

/// The most bytes `displayUnitAt` reads for one unit: the longest RGI emoji
/// sequence, at four bytes a codepoint.
const max_unit_bytes: usize = unicode_data.max_rgi_sequence_codepoints * 4;

/// The end of the units of `text` that no text after it can change. A text
/// handed over in pieces is measured in pieces: when the next piece starts
/// with a keycap's zero-width rest, the keycap's base in this one is a
/// different unit alone. No unit takes in an ASCII byte other than a keycap's
/// base, so the units up to the last such byte are final, and so is each
/// unit after it that starts `max_unit_bytes` or more before the end. The
/// bytes from the returned index on are fewer than `max_unit_bytes`.
/// It reads bytes, not escape sequences, so it expects plain text and
/// complete SGR escapes, which end in `m`. The index can fall inside an
/// escape that ends in `#`, `*`, or a digit, such as `ESC 7` or a cut
/// `ESC [31`, right before that byte.
pub fn finalUnitsEnd(text: []const u8) usize {
    var start = text.len;
    while (start > 0 and (text[start - 1] >= 0x80 or isKeycapBase(text[start - 1]))) start -= 1;
    while (text.len - start >= max_unit_bytes) start += displayUnitAt(text, start).byte_len;
    return start;
}

test "a text's units are final up to its last unit that more text could still change" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "1\u{fe0f}\u{20e3}", "\u{2764}\u{fe0f}", "\u{1f1ef}\u{1f1f5}", "\u{1f469}\u{200d}\u{1f4bb}", "日" }) |unit| {
        for (1..unit.len + 1) |cut| {
            const text = try std.mem.concat(alloc, u8, &.{ "ab ", unit[0..cut] });
            defer alloc.free(text);
            try std.testing.expectEqual(@as(usize, 3), finalUnitsEnd(text));
        }
    }
    try std.testing.expectEqual(@as(usize, 3), finalUnitsEnd("ab 12"));
    try std.testing.expectEqual(@as(usize, 4), finalUnitsEnd("ab x"));
    try std.testing.expectEqual(@as(usize, 8), finalUnitsEnd("ab x\x1b[2m"));
    try std.testing.expectEqual(@as(usize, 0), finalUnitsEnd(""));
    // A run of wide characters with no ASCII byte holds fewer than
    // `max_unit_bytes`, and hands on only whole characters.
    var run: std.ArrayList(u8) = .empty;
    defer run.deinit(alloc);
    for (0..40) |_| try run.appendSlice(alloc, "日");
    const end = finalUnitsEnd(run.items);
    try std.testing.expect(run.items.len - end < max_unit_bytes);
    try std.testing.expectEqual(@as(usize, 0), end % "日".len);
}

fn hasRgiKeycapSuffix(text: []const u8, suffix_start: usize) bool {
    const variation_selector_16 = "\xef\xb8\x8f";
    const combining_keycap = "\xe2\x83\xa3";
    var index = suffix_start;
    if (std.mem.startsWith(u8, text[index..], variation_selector_16)) {
        index += variation_selector_16.len;
    }
    return std.mem.startsWith(u8, text[index..], combining_keycap);
}

noinline fn runeWidth(codepoint: u21) usize {
    if (codepoint == 0) return 0;
    if (codepoint < 32 or (codepoint >= 0x7f and codepoint < 0xa0)) return 0;
    if (isZeroWidthContinuation(codepoint)) return 0;
    if (isInRanges(codepoint, &wide_ranges) or
        isInRanges(codepoint, &emoji_presentation_ranges)) return max_cell_width;
    return 1;
}

// A row `max_cell_width` columns wide
// skips the check for a unit wider than itself, so no unit may be wider.
test "no character, variation, or emoji sequence is wider than max_cell_width" {
    // Each scalar alone, and with what can join it into one unit: text or
    // emoji presentation, a keycap mark, a joiner, or a skin tone.
    const joiners = [_][]const u8{ "", "\u{fe0e}", "\u{fe0f}", "\u{20e3}", "\u{200d}", "\u{1f3fb}" };
    var buffer: [8]u8 = undefined;
    var codepoint: u21 = 0;
    while (codepoint <= 0x10ffff) : (codepoint += 1) {
        if (codepoint >= 0xd800 and codepoint <= 0xdfff) continue;
        errdefer std.debug.print("U+{X:0>4}\n", .{codepoint});
        try std.testing.expect(runeWidth(codepoint) <= max_cell_width);
        const len = try std.unicode.utf8Encode(codepoint, &buffer);
        for (joiners) |joiner| {
            @memcpy(buffer[len..][0..joiner.len], joiner);
            try std.testing.expect(displayUnitAt(buffer[0 .. len + joiner.len], 0).cell_width <= max_cell_width);
        }
    }
    // Every RGI emoji sequence, from the trie `matchRgiSequence` reads.
    var sequence: [max_unit_bytes]u8 = undefined;
    var sequences: usize = 0;
    if (rgiSequenceThatDoesNotFit(0, &sequence, 0, &sequences)) |misfit| {
        std.debug.print("RGI sequence {f}\n", .{std.zig.fmtString(misfit)});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(sequences > 0);
}

/// The first RGI sequence that ends at or below trie node `node_index` and is
/// not one unit at most `max_cell_width` wide, or null. `sequence` holds the
/// first `len` bytes of the path to the node, and `sequences` counts the
/// sequences checked.
fn rgiSequenceThatDoesNotFit(node_index: u32, sequence: []u8, len: usize, sequences: *usize) ?[]const u8 {
    const node = unicode_data.rgi_trie_nodes[node_index];
    if (node.terminal) {
        sequences.* += 1;
        const unit = displayUnitAt(sequence[0..len], 0);
        if (unit.byte_len != len or unit.cell_width > max_cell_width) return sequence[0..len];
    }
    for (unicode_data.rgi_trie_edges[node.edge_start..][0..node.edge_len]) |edge| {
        const codepoint_len = std.unicode.utf8Encode(edge.codepoint, sequence[len..]) catch return sequence[0..len];
        if (rgiSequenceThatDoesNotFit(edge.child, sequence, len + codepoint_len, sequences)) |misfit| return misfit;
    }
    return null;
}

/// Returns whether width `w` at one-based `col` exceeds `cols` under DECAWM-OFF.
/// Requires non-zero inputs and widens arithmetic to avoid `u16` overflow.
pub fn shouldWrapAt(col: u16, w: u16, cols: u16) bool {
    return @as(u32, col) + @as(u32, w) - 1 > @as(u32, cols);
}

const tab_stop_width: usize = 8;
const max_continuation_row_bytes_per_col: usize = 6;

fn tabAdvance(col: usize) usize {
    return tab_stop_width - (col % tab_stop_width);
}

/// Visible width of a leading code indent of spaces and tabs at eight-column stops.
pub fn codeIndentWidth(indent: []const u8) usize {
    var width: usize = 0;
    for (indent) |byte| width +|= if (byte == '\t') tabAdvance(width) else 1;
    return width;
}

/// Whether repeating a continuation prefix leaves enough columns to stay bounded.
pub fn continuationPrefixFits(prefix_width: usize, prefix_bytes: usize, row_width: usize) bool {
    return prefix_width < row_width and
        1 +| prefix_bytes <= max_continuation_row_bytes_per_col *| (row_width - prefix_width);
}

/// Returns the next fixed eight-column tab stop, clamped to the right margin.
/// Columns are one-based. Callers must provide non-zero `col` and `cols`.
pub fn nextTabStopColumn(col: u16, cols: u16) u16 {
    std.debug.assert(col > 0);
    std.debug.assert(cols > 0);
    if (col >= cols) return cols;

    const zero_based: u32 = @as(u32, col) - 1;
    const next_stop = zero_based + @as(u32, @intCast(tabAdvance(zero_based))) + 1;
    return @intCast(@min(next_stop, @as(u32, cols)));
}

/// Decodes `sequence` as exactly one UTF-8 scalar value. Unlike the
/// deprecated `std.unicode.utf8Decode`, any input that is not one complete
/// well-formed sequence returns `error.InvalidUtf8`: a lone non-ASCII byte
/// no longer decodes as itself, and a lead byte that disagrees with the
/// slice length no longer reaches the fixed-length decoders' assertions.
pub fn decodeUtf8Sequence(sequence: []const u8) error{InvalidUtf8}!u21 {
    if (sequence.len == 0) return error.InvalidUtf8;
    const len = std.unicode.utf8ByteSequenceLength(sequence[0]) catch return error.InvalidUtf8;
    if (len != sequence.len) return error.InvalidUtf8;
    return switch (len) {
        1 => sequence[0],
        2 => std.unicode.utf8Decode2(sequence[0..2].*) catch error.InvalidUtf8,
        3 => std.unicode.utf8Decode3(sequence[0..3].*) catch error.InvalidUtf8,
        4 => std.unicode.utf8Decode4(sequence[0..4].*) catch error.InvalidUtf8,
        else => unreachable,
    };
}

pub noinline fn decodeNextRune(text: []const u8, index: usize) DecodedRune {
    if (index >= text.len) return .{ .len = 0, .codepoint = 0 };
    const first = text[index];
    if (first < 0x80) return .{ .len = 1, .codepoint = first };

    const len = std.unicode.utf8ByteSequenceLength(first) catch return .{ .len = 1, .codepoint = 0xfffd };
    if (index + len > text.len) return .{ .len = 1, .codepoint = 0xfffd };

    const codepoint = decodeUtf8Sequence(text[index .. index + len]) catch return .{ .len = 1, .codepoint = 0xfffd };
    return .{ .len = len, .codepoint = codepoint };
}

/// The index right after the escape sequence that starts at `index`: a CSI
/// sequence through its final byte, an OSC string through its BEL or ST, an
/// escape with intermediate bytes, such as ESC ( B, through its final byte or
/// up to a byte that can end no escape, and any other escape through the byte
/// after it, unless that byte is 0x80 or more: then the escape is only the
/// ESC, and the character after it is left for the caller. A sequence the
/// text cuts off runs to the end of the text.
pub noinline fn ansiSequenceEnd(text: []const u8, index: usize) usize {
    if (index >= text.len or text[index] != 0x1b) return index;
    if (index + 1 >= text.len) return text.len;

    const kind = text[index + 1];
    if (isEscapeIntermediate(kind)) {
        var i = index + 2;
        while (i < text.len and isEscapeIntermediate(text[i])) : (i += 1) {}
        if (i < text.len and isEscapeFinal(text[i])) return i + 1;
        return i;
    }
    if (kind == '[') {
        var i = index + 2;
        while (i < text.len) : (i += 1) {
            const b = text[i];
            if (b >= '@' and b <= '~') return i + 1;
        }
        return text.len;
    }

    if (kind == ']') {
        var i = index + 2;
        while (i < text.len) : (i += 1) {
            if (text[i] == 0x07) return i + 1;
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
        }
        return text.len;
    }

    // A byte of 0x80 or more is a character's lead byte, never a two-byte
    // escape's final byte, so the escape ends at its ESC.
    return if (kind < 0x80) @min(index + 2, text.len) else index + 1;
}

/// Whether the escape at `bytes[start..end]`, where `end` is
/// `ansiSequenceEnd(bytes, start)`, is whole: a later byte cannot make it
/// longer. One that ends with `bytes` before its final byte or terminator,
/// such as a lone ESC, `ESC [ 3`, or an OSC with no BEL or ST, is not, so a
/// reader that gets text in chunks holds it for the next chunk.
pub fn ansiSequenceComplete(bytes: []const u8, start: usize, end: usize) bool {
    if (end <= start + 1) return false;
    if (start + 1 >= bytes.len) return false;
    const kind = bytes[start + 1];
    if (kind == '[') {
        if (end <= start + 2) return false;
        const last = bytes[end - 1];
        return last >= '@' and last <= '~';
    }
    if (kind == ']') {
        if (end <= start + 2) return false;
        const last = bytes[end - 1];
        if (last == 0x07) return true;
        if (end >= start + 4 and bytes[end - 2] == 0x1b and last == '\\') return true;
        return false;
    }
    // ESC ( B is whole at its final byte. One that a byte cut short,
    // with more bytes after it, cannot grow.
    if (isEscapeIntermediate(kind)) {
        return end < bytes.len or isEscapeFinal(bytes[end - 1]);
    }
    return end == start + 2;
}

/// An escape sequence is ESC, then any intermediate bytes, then one final
/// byte (ECMA-35), as in ESC ( B.
pub fn isEscapeIntermediate(byte: u8) bool {
    return byte >= 0x20 and byte <= 0x2f;
}

pub fn isEscapeFinal(byte: u8) bool {
    return byte >= 0x30 and byte <= 0x7e;
}

noinline fn previousRuneStart(text: []const u8, end: usize) usize {
    if (end == 0) return 0;
    var i = end - 1;
    while (i > 0 and (text[i] & 0b1100_0000) == 0b1000_0000) : (i -= 1) {}
    return i;
}

pub noinline fn statusPrefixEnd(label: []const u8) usize {
    if (label.len == 0) return 0;
    const first = displayUnitAt(label, 0);
    // A unit that draws no cell, such as an escape, is no status mark.
    if (first.byte_len == 0 or first.byte_len >= label.len or first.cell_width == 0) return 0;
    return if (label[first.byte_len] == ' ') first.byte_len + 1 else 0;
}

pub noinline fn wrapCutIgnoringAnsi(text: []const u8, max_width: usize) []const u8 {
    return countedWrapCutIgnoringAnsi(text, max_width, no_work) catch |err| switch (err) {};
}

/// `wrapCutIgnoringAnsi` that hands the bytes it reads to `work`, as
/// `countedPrefixByWidthIgnoringAnsi` does.
pub fn countedWrapCutIgnoringAnsi(text: []const u8, max_width: usize, work: anytype) ![]const u8 {
    const prefix = try countedPrefixByWidthIgnoringAnsi(text, max_width, work);
    if (prefix.len == text.len) return prefix;
    // A cut right before a space keeps the whole word before it, without the
    // spaces between that word and the cut. The prefix takes every escape and
    // every tab (a tab has no width) before the next visible byte, so only a
    // space can come right after it.
    if (text[prefix.len] == ' ') return withoutBreakSpacesAtEnd(prefix, work);

    var last_space: ?usize = null;
    var index: usize = 0;
    while (index < prefix.len) {
        const step_start = index;
        // A space inside an escape, such as an OSC 8 URL, is not a break.
        if (prefix[index] == 0x1b) {
            index = ansiSequenceEnd(prefix, index);
            try work.consume(index - step_start);
            continue;
        }
        const unit = displayUnitAt(prefix, index);
        if (prefix[index] == ' ' or prefix[index] == '\t') last_space = index;
        index += unit.byte_len;
        try work.consume(unit.byte_len);
    }
    if (last_space) |space_index| {
        // The spaces before that space stay off the line too.
        if (space_index > 0) return withoutBreakSpacesAtEnd(text[0..space_index], work);
    }
    return prefix;
}

/// `line` without the spaces and tabs at its end, while something visible is
/// left. A line of only spaces, even after an escape, keeps them, so it still
/// takes its columns. A space before an escape at the end stays. The bytes it
/// reads go to `work`.
fn withoutBreakSpacesAtEnd(line: []const u8, work: anytype) ![]const u8 {
    const kept = try countedWithoutSpacesAtEnd(line, work);
    var scan: VisibleWidthScan = .{ .text = kept };
    while (scan.next()) |read| try work.consume(read);
    return if (scan.width > 0) kept else line;
}

/// `text` without the spaces and tabs at its end. A space or a tab that is
/// part of a sequence, such as the last byte of `ESC` and a tab or a space
/// in an OSC 8 URL, is not at the end of the text: the sequence stays whole.
pub fn withoutSpacesAtEnd(text: []const u8) []const u8 {
    return countedWithoutSpacesAtEnd(text, no_work) catch |err| switch (err) {};
}

/// `withoutSpacesAtEnd` that hands the bytes of each step to `work`.
fn countedWithoutSpacesAtEnd(text: []const u8, work: anytype) ![]const u8 {
    var kept: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const sequence = text[index] == 0x1b;
        const next = if (sequence) ansiSequenceEnd(text, index) else index + @max(displayUnitAt(text, index).byte_len, 1);
        try work.consume(next - index);
        const space = !sequence and next - index == 1 and (text[index] == ' ' or text[index] == '\t');
        if (!space) kept = next;
        index = next;
    }
    return text[0..kept];
}

pub noinline fn trimBreakWhitespace(text: []const u8) []const u8 {
    var index: usize = 0;
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
    return text[index..];
}

/// Whether `text` holds a zero-width character, such as a joiner or a
/// combining mark, and nothing else but break spaces and tabs, so a row of
/// it draws no cell of its own. Text with an escape sequence is not.
pub fn onlyZeroWidthCharacters(text: []const u8) bool {
    var zero_width = false;
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte == ' ' or byte == '\t') {
            index += 1;
            continue;
        }
        if (byte == 0x1b) return false;
        const unit = displayUnitAt(text, index);
        if (unit.byte_len == 0 or unit.cell_width > 0) return false;
        zero_width = true;
        index += unit.byte_len;
    }
    return zero_width;
}

/// How many bytes at the start of `line`, a whole line from a row's start,
/// are rows of only zero-width characters when `wrapCutIgnoringAnsi` cuts it
/// into rows of `columns`, with the break spaces after them. A break can
/// leave such characters alone, such as a combining mark between two spaces.
/// tmux 3.6 draws such a character on the space before it, which the wrap
/// drops at the break, so the characters go with that break and make no row
/// of their own. A line of only such characters keeps its last
/// row, as an empty line keeps its row.
pub fn zeroWidthRowsLenAtLineStart(line: []const u8, columns: usize) usize {
    return zeroWidthRows(line, columns).len;
}

/// `zeroWidthRowsLenAtLineStart` for `rest`, the line after a break: a rest
/// of only zero-width characters goes with the break too.
pub fn zeroWidthRowsLenAfterBreak(rest: []const u8, columns: usize) usize {
    const rows = zeroWidthRows(rest, columns);
    return if (rows.only) rest.len else rows.len;
}

const ZeroWidthRows = struct {
    /// The rows of only zero-width characters before the first row that
    /// draws a cell, with the break spaces after each; when every row holds
    /// only such characters, all but the last.
    len: usize,
    /// Whether every row holds only such characters.
    only: bool,
};

fn zeroWidthRows(text: []const u8, columns: usize) ZeroWidthRows {
    var skipped: usize = 0;
    while (skipped < text.len) {
        const row = wrapCutIgnoringAnsi(text[skipped..], columns);
        if (!onlyZeroWidthCharacters(row)) return .{ .len = skipped, .only = false };
        const after = trimBreakWhitespace(text[skipped + row.len ..]);
        if (after.len == 0) return .{ .len = skipped, .only = true };
        skipped = text.len - after.len;
    }
    return .{ .len = skipped, .only = false };
}

test "the rows of only zero-width characters that a break leaves alone make no row" {
    // A mark or a zero-width space between two break spaces.
    try std.testing.expectEqual(@as(usize, "\u{301} ".len), zeroWidthRowsLenAtLineStart("\u{301} cd", 2));
    try std.testing.expectEqual(@as(usize, "\u{301} \u{200b} ".len), zeroWidthRowsLenAfterBreak("\u{301} \u{200b} cd", 2));
    // A row with a cell, or one that a zero-width character starts before
    // its text with no break, stays.
    try std.testing.expectEqual(@as(usize, 0), zeroWidthRowsLenAfterBreak("ab cd", 2));
    try std.testing.expectEqual(@as(usize, 0), zeroWidthRowsLenAfterBreak("\u{301}cd", 2));
    // After a break, a rest of only such characters goes with the break; a
    // line of only them keeps its last row.
    try std.testing.expectEqual(@as(usize, "\u{301}".len), zeroWidthRowsLenAfterBreak("\u{301}", 2));
    try std.testing.expectEqual(@as(usize, 0), zeroWidthRowsLenAtLineStart("\u{301}", 2));
    try std.testing.expectEqual(@as(usize, "\u{301}  ".len), zeroWidthRowsLenAtLineStart("\u{301}  \u{302}", 1));
    // An escape draws no cell, but it is no zero-width character.
    try std.testing.expect(!onlyZeroWidthCharacters("\x1b[1m\u{301}"));
    try std.testing.expect(!onlyZeroWidthCharacters(" \t"));
    try std.testing.expect(onlyZeroWidthCharacters(" \u{301}\t"));
    try std.testing.expectEqual(@as(usize, 0), zeroWidthRowsLenAfterBreak("\x1b[1m\u{301} cd", 2));
}

test "each guard of the zero-width row rule has a case that fails without it" {
    // An escape draws no cell, and it is a control character of no width,
    // but it starts a sequence, so it is no zero-width character, alone or
    // before a mark.
    try std.testing.expect(!onlyZeroWidthCharacters("\x1b"));
    try std.testing.expect(!onlyZeroWidthCharacters("\x1b\u{301}"));
    try std.testing.expect(!onlyZeroWidthCharacters(" \x1b \u{301} "));
    // A character with a cell makes a row of its own, wherever it is.
    try std.testing.expect(!onlyZeroWidthCharacters("a"));
    try std.testing.expect(!onlyZeroWidthCharacters("\u{301}a"));
    try std.testing.expect(!onlyZeroWidthCharacters("\u{301} \u{65e5}"));
    // Nothing, or only break spaces, holds no zero-width character.
    try std.testing.expect(!onlyZeroWidthCharacters(""));
    try std.testing.expect(!onlyZeroWidthCharacters("  \t "));
    try std.testing.expect(onlyZeroWidthCharacters("\t\u{200d}"));

    // Nothing to skip.
    try std.testing.expectEqual(@as(usize, 0), zeroWidthRowsLenAtLineStart("", 2));
    try std.testing.expectEqual(@as(usize, 0), zeroWidthRowsLenAfterBreak("", 2));
    // A row of no columns holds nothing, so nothing is skipped.
    try std.testing.expectEqual(@as(usize, 0), zeroWidthRowsLenAfterBreak("\u{301} cd", 0));
    try std.testing.expectEqual(@as(usize, 0), zeroWidthRowsLenAtLineStart("\u{301} cd", 0));
    // The skip stops at the first row that draws a cell, after one row or
    // more, and takes the break spaces after each row it skips.
    try std.testing.expectEqual(@as(usize, "\u{301} ".len), zeroWidthRowsLenAtLineStart("\u{301} ab \u{302} cd", 2));
    try std.testing.expectEqual(@as(usize, "\u{301} \u{302}\t".len), zeroWidthRowsLenAfterBreak("\u{301} \u{302}\tab", 1));
    // A mark that a cut leaves alone before a character too wide for the
    // row goes too, and the wide character stays.
    try std.testing.expectEqual(@as(usize, "\u{301}".len), zeroWidthRowsLenAtLineStart("\u{301}\u{65e5}", 1));
    try std.testing.expectEqual(@as(usize, "\u{301} ".len), zeroWidthRowsLenAfterBreak("\u{301} \u{65e5}", 1));
    // A whole line of only such rows keeps its last row, and one that fits
    // in a row keeps it whole; after a break, they all go.
    try std.testing.expectEqual(@as(usize, "\u{301}  ".len), zeroWidthRowsLenAtLineStart("\u{301}  \u{302}", 1));
    try std.testing.expectEqual(@as(usize, 0), zeroWidthRowsLenAtLineStart("\u{301} \u{302}", 1));
    try std.testing.expectEqual(@as(usize, "\u{301}  \u{302}".len), zeroWidthRowsLenAfterBreak("\u{301}  \u{302}", 1));
}

fn isCombining(codepoint: u21) bool {
    if (codepoint < 0x0300) return false;
    for (unicode_data.combining_ranges[unicode_data.combining_ranges.len - combining_high_ranges ..]) |range| {
        if (codepoint >= range.first and codepoint <= range.last) return true;
    }
    return isInRanges(codepoint, &combining_ranges);
}

/// Format characters, General_Category Cf in Unicode 17.0's
/// DerivedGeneralCategory.txt (such as soft hyphen U+00AD, Arabic format
/// controls, Mongolian vowel separator U+180E, and bidi/tag controls).
/// One owner shared by display width (where every Cf except U+00AD takes zero
/// cells) and link-address validation (`RULES.md` R1.8).
pub fn isFormatCodepoint(codepoint: u21) bool {
    return switch (codepoint) {
        0x00ad,
        0x0600...0x0605,
        0x061c,
        0x06dd,
        0x070f,
        0x0890...0x0891,
        0x08e2,
        0x180e,
        0x200b...0x200f,
        0x202a...0x202e,
        0x2060...0x2064,
        0x2066...0x206f,
        0xfeff,
        0xfff9...0xfffb,
        0x110bd,
        0x110cd,
        0x13430...0x1343f,
        0x1bca0...0x1bca3,
        0x1d173...0x1d17a,
        0xe0001,
        0xe0020...0xe007f,
        => true,
        else => false,
    };
}

fn isHangulJamoContinuation(codepoint: u21) bool {
    return (codepoint >= 0x1160 and codepoint <= 0x11ff) or
        (codepoint >= 0xd7b0 and codepoint <= 0xd7c6) or
        (codepoint >= 0xd7cb and codepoint <= 0xd7fb);
}

fn isZeroWidthContinuation(codepoint: u21) bool {
    return isCombining(codepoint) or
        isHangulJamoContinuation(codepoint) or
        (isFormatCodepoint(codepoint) and codepoint != 0x00ad);
}

/// True when the code point at `index` joins the one before it into one
/// shown character, so a word piece that ends at `index` is not finished:
/// a zero-width mark, a ZWJ sequence, a kana voiced mark, a conjoining
/// Hangul vowel or final, an RGI emoji skin-tone modifier, or the second
/// half of a flag. A run of flags may count as joined when it is not, which
/// only holds a flag back longer.
pub fn joinsPrevious(text: []const u8, index: usize) bool {
    if (index == 0 or index >= text.len) return false;
    const next = decodeNextRune(text, index).codepoint;
    if (isZeroWidthContinuation(next)) return true;
    if (isInRanges(next, &emoji_modifier_ranges) and mayBeInsideEmojiSequence(text, index)) return true;
    var start = index - 1;
    while (start > 0 and index - start < 4 and text[start] & 0xc0 == 0x80) start -= 1;
    const previous = decodeNextRune(text, start).codepoint;
    if (previous == 0x200d) return true;
    return isRegionalIndicator(previous) and isRegionalIndicator(next);
}

pub fn isRegionalIndicator(codepoint: u21) bool {
    return codepoint >= 0x1f1e6 and codepoint <= 0x1f1ff;
}

/// East Asian Ambiguous width: one cell or two, by the terminal's own
/// setting, so fx cannot know how wide the terminal draws it.
pub fn isAmbiguousWidth(codepoint: u21) bool {
    for (unicode_data.ambiguous_ranges[unicode_data.ambiguous_ranges.len - ambiguous_high_ranges ..]) |range| {
        if (codepoint >= range.first and codepoint <= range.last) return true;
    }
    return isInRanges(codepoint, &ambiguous_ranges);
}

fn isInRanges(codepoint: u21, ranges: []const PackedRange) bool {
    var low: usize = 0;
    var high = ranges.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const range = ranges[middle];
        if (codepoint < range.first) {
            high = middle;
        } else if (codepoint > @as(u21, range.first) + range.span) {
            low = middle + 1;
        } else {
            return true;
        }
    }
    return false;
}

fn isInSourceRanges(codepoint: u21, ranges: []const unicode_data.Range) bool {
    var low: usize = 0;
    var high = ranges.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const range = ranges[middle];
        if (codepoint < range.first) {
            high = middle;
        } else if (codepoint > range.last) {
            low = middle + 1;
        } else {
            return true;
        }
    }
    return false;
}

/// False when no RGI emoji sequence that starts before `index` can run past
/// it. True when one that starts at any of the codepoints before `index`
/// does, even if that codepoint is itself inside an earlier character, as in
/// a run of overlapping flags such as 🇪🇪🇪🇪 or a chain of overlapping ZWJ
/// sequences. So only `false` is an answer: then no emoji sequence keeps a
/// character from starting at `index`. No sequence is longer than
/// `max_rgi_sequence_codepoints`, so only that many codepoints back can start
/// one.
pub fn mayBeInsideEmojiSequence(text: []const u8, index: usize) bool {
    var start = @min(index, text.len);
    var looked: usize = 0;
    while (start > 0 and looked < unicode_data.max_rgi_sequence_codepoints) : (looked += 1) {
        start = boundedPreviousRuneStart(text, start);
        if (start + matchRgiSequence(text, start) > index) return true;
    }
    return false;
}

const max_utf8_continuation_bytes = 3;

fn boundedPreviousRuneStart(text: []const u8, end: usize) usize {
    var start = end - 1;
    var continuation_bytes: usize = 0;
    while (start > 0 and continuation_bytes < max_utf8_continuation_bytes and
        text[start] & 0xC0 == 0x80)
    {
        start -= 1;
        continuation_bytes += 1;
    }
    return start;
}

test "a codepoint may be inside an emoji sequence only when one that starts before it can cover it" {
    const family = "👨\u{200d}👩\u{200d}👧";
    try std.testing.expect(mayBeInsideEmojiSequence(family, "👨\u{200d}".len));
    try std.testing.expect(mayBeInsideEmojiSequence(family, "👨\u{200d}👩\u{200d}".len));
    try std.testing.expect(mayBeInsideEmojiSequence("🇺🇸🇺🇸", "🇺".len));
    try std.testing.expect(!mayBeInsideEmojiSequence("🇺🇸🇺🇸", "🇺🇸".len));
    try std.testing.expect(!mayBeInsideEmojiSequence("日\u{200d}日", "日\u{200d}".len));
    try std.testing.expect(!mayBeInsideEmojiSequence("か\u{3099}", "か".len));
    try std.testing.expect(!mayBeInsideEmojiSequence("abc", 0));
    try std.testing.expect(!mayBeInsideEmojiSequence("\x80\x80\x80\x80\x80x", 5));

    // A character starts at each of these, but a sequence from a codepoint
    // inside the character before could cover it, so the answer is maybe.
    try std.testing.expect(mayBeInsideEmojiSequence("🇪🇪🇪🇪", "🇪🇪".len));
    try std.testing.expect(mayBeInsideEmojiSequence("🇪🇸🇸🇪", "🇪🇸".len));
    try std.testing.expect(mayBeInsideEmojiSequence("🇬🇧🇧🇷", "🇬🇧".len));
    const chain = "👨\u{200d}\u{2764}\u{fe0f}\u{200d}👨\u{200d}\u{2695}\u{fe0f}";
    try std.testing.expect(mayBeInsideEmojiSequence(chain, "👨\u{200d}\u{2764}\u{fe0f}\u{200d}👨".len));
}

fn matchRgiSequence(text: []const u8, index: usize) usize {
    var node_index: u8 = rgi_data.root;
    var cursor = index;
    var longest: usize = 0;
    var depth: usize = 0;

    while (cursor < text.len and depth < unicode_data.max_rgi_sequence_codepoints) : (depth += 1) {
        const rune = decodeNextRune(text, cursor);
        node_index = findTrieChild(node_index, rune.codepoint) orelse break;
        cursor += rune.len;
        const node = rgi_data.nodes[node_index];
        if (node.terminal) longest = cursor - index;
    }

    return longest;
}

fn findTrieChild(node_index: u8, codepoint: u21) ?u8 {
    const node = rgi_data.nodes[node_index];
    const edge_start: usize = node.edge_start;
    var low = edge_start;
    var high = edge_start + node.edge_len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const edge = rgi_data.edges[middle];
        const edge_codepoint = rgi_data.codepoints[edge.cp_id];
        if (codepoint < edge_codepoint) {
            high = middle;
        } else if (codepoint > edge_codepoint) {
            low = middle + 1;
        } else {
            return edge.child;
        }
    }
    return null;
}

fn isWordPieceWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

/// The end of the word piece at `start`, with the whitespace after it. A
/// piece ends at whitespace or before a character two or more cells wide,
/// which is a piece of its own. The bytes of an ANSI escape sequence count
/// as text.
pub fn nextWordPieceEnd(bytes: []const u8, start: usize) usize {
    return wordPieceEnd(bytes, start, .text);
}

/// `nextWordPieceEnd` for text with ANSI escape sequences in it: a sequence
/// takes no cell, and a piece never ends inside one.
pub fn nextWordPieceEndIgnoringAnsi(bytes: []const u8, start: usize) usize {
    return wordPieceEnd(bytes, start, .ignored);
}

const AnsiEscapes = enum { text, ignored };

fn wordPieceEnd(bytes: []const u8, start: usize, escapes: AnsiEscapes) usize {
    if (start >= bytes.len) return bytes.len;
    var i = start;
    var saw_visible = false;

    while (i < bytes.len) {
        const byte = bytes[i];
        if (escapes == .ignored and byte == 0x1b) {
            const end = ansiSequenceEnd(bytes, i);
            i = if (end > i) end else i + 1;
            continue;
        }
        if (isWordPieceWhitespace(byte)) break;
        if (byte < 0x80) {
            const unit = displayUnitAt(bytes, i);
            if (unit.cell_width > 1) {
                if (!saw_visible) i += unit.byte_len;
                break;
            }
            saw_visible = true;
            i += unit.byte_len;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
            saw_visible = true;
            i += 1;
            continue;
        };
        if (i + seq_len > bytes.len) return bytes.len;
        const unit = displayUnitAt(bytes, i);
        if (unit.cell_width > 1) {
            if (!saw_visible) i += unit.byte_len;
            break;
        }
        saw_visible = true;
        i += @max(unit.byte_len, 1);
    }

    while (i < bytes.len and isWordPieceWhitespace(bytes[i])) : (i += 1) {}
    return i;
}

test "joinsPrevious joins only a code point that forms one shown character with the one before it" {
    const Case = struct { text: []const u8, index: usize, joins: bool };
    const cases = [_]Case{
        .{ .text = "\u{1F468}\u{200D}", .index = 4, .joins = true }, // ZWJ after an emoji
        .{ .text = "\u{1F468}\u{200D}\u{1F469}", .index = 7, .joins = true }, // emoji after a ZWJ
        .{ .text = "\u{1F44D}\u{1F3FD}", .index = 4, .joins = true }, // skin tone
        .{ .text = "e\u{0301}", .index = 1, .joins = true }, // combining acute
        .{ .text = "\u{304B}\u{3099}", .index = 3, .joins = true }, // kana voiced mark
        .{ .text = "\u{304B}\u{309A}", .index = 3, .joins = true }, // kana semi-voiced mark
        .{ .text = "\u{1100}\u{1161}", .index = 3, .joins = true }, // Hangul vowel jamo
        .{ .text = "\u{1100}\u{D7B0}", .index = 3, .joins = true }, // Hangul extended-B jamo
        .{ .text = "\u{1F1FA}\u{1F1F8}", .index = 4, .joins = true }, // second flag half
        .{ .text = "\u{304B}\u{304D}", .index = 3, .joins = false }, // two kana
        .{ .text = "\u{1F468}a", .index = 4, .joins = false }, // letter after an emoji
        .{ .text = "\u{1F1FA}a", .index = 4, .joins = false }, // letter after a flag half
        .{ .text = "\u{200D}", .index = 0, .joins = false }, // nothing before it
        .{ .text = "ab", .index = 2, .joins = false }, // past the end
        .{ .text = "\xff\xfea", .index = 2, .joins = false }, // malformed bytes before it
        .{ .text = "\xe3\x81\u{3099}", .index = 2, .joins = true }, // cut sequence before a voiced mark
    };
    for (cases) |case| {
        std.testing.expectEqual(case.joins, joinsPrevious(case.text, case.index)) catch |err| {
            std.debug.print("text {f} index {d}\n", .{ std.zig.fmtString(case.text), case.index });
            return err;
        };
    }
}

test "RGI runtime lookup data stays within the measured size budget" {
    try std.testing.expect(@sizeOf(RgiData) <= 22_272);
}

test "packed display ranges preserve every scalar classification" {
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(PackedRange));
    for (0..0x110000) |raw| {
        const codepoint: u21 = @intCast(raw);
        try std.testing.expectEqual(isInSourceRanges(codepoint, &unicode_data.wide_ranges), isInRanges(codepoint, &wide_ranges));
        try std.testing.expectEqual(isInSourceRanges(codepoint, &unicode_data.emoji_presentation_ranges), isInRanges(codepoint, &emoji_presentation_ranges));
        try std.testing.expectEqual(isInSourceRanges(codepoint, &unicode_data.emoji_modifier_ranges), isInRanges(codepoint, &emoji_modifier_ranges));
        try std.testing.expectEqual(isInSourceRanges(codepoint, &unicode_data.variation_bases), isInRanges(codepoint, &variation_bases));
        try std.testing.expectEqual(isInSourceRanges(codepoint, &unicode_data.ambiguous_ranges), isAmbiguousWidth(codepoint));
        try std.testing.expectEqual(isInSourceRanges(codepoint, &unicode_data.combining_ranges), isCombining(codepoint));
    }
}

test "decodeUtf8Sequence decodes one sequence and rejects malformed input" {
    try std.testing.expectEqual(@as(u21, 'a'), try decodeUtf8Sequence("a"));
    try std.testing.expectEqual(@as(u21, 0xe9), try decodeUtf8Sequence("é"));
    try std.testing.expectEqual(@as(u21, 0x4e16), try decodeUtf8Sequence("世"));
    try std.testing.expectEqual(@as(u21, 0x1f600), try decodeUtf8Sequence("😀"));
    try std.testing.expectError(error.InvalidUtf8, decodeUtf8Sequence(""));
    try std.testing.expectError(error.InvalidUtf8, decodeUtf8Sequence("\x80"));
    try std.testing.expectError(error.InvalidUtf8, decodeUtf8Sequence("\xc3"));
    try std.testing.expectError(error.InvalidUtf8, decodeUtf8Sequence("\xc3\x28"));
    try std.testing.expectError(error.InvalidUtf8, decodeUtf8Sequence("\xc0\x80"));
    try std.testing.expectError(error.InvalidUtf8, decodeUtf8Sequence("\xed\xa0\x80"));
    try std.testing.expectError(error.InvalidUtf8, decodeUtf8Sequence("😀a"));
    // A lead byte that disagrees with the slice length, as when a caller
    // walks back over continuation bytes in malformed text.
    try std.testing.expectError(error.InvalidUtf8, decodeUtf8Sequence("\xe4\x80"));
    try std.testing.expectError(error.InvalidUtf8, decodeUtf8Sequence("\x80\x80\x80\x80"));
}

test "prefixByWidth avoids cutting emoji bytes" {
    const text = "a\xf0\x9f\x98\x80b";
    try std.testing.expectEqualStrings("a", prefixByWidth(text, 2));
    try std.testing.expectEqualStrings("a\xf0\x9f\x98\x80", prefixByWidth(text, 3));
}

test "suffixByWidth keeps whole runes" {
    try std.testing.expectEqualStrings("\xf0\x9f\x98\x80cd", suffixByWidth("ab\xf0\x9f\x98\x80cd", 4));
}

test "a suffix cut by width leaves out the marks of the character it leaves out" {
    const accent = "\u{301}";
    try std.testing.expectEqualStrings("x", suffixByWidth("ab漢" ++ accent ++ "x", 1));
    try std.testing.expectEqualStrings("", suffixByWidth("漢" ++ accent ++ accent, 1));
    try std.testing.expectEqualStrings("\x1b[1mb", suffixByWidthIgnoringAnsi("a" ++ accent ++ "\x1b[1mb", 1));
    // A mark after a kept character stays with it, and a mark after a
    // sequence goes with the character after the sequence.
    try std.testing.expectEqualStrings("b" ++ accent ++ "c", suffixByWidth("ab" ++ accent ++ "c", 2));
    try std.testing.expectEqualStrings("\x1b[1m" ++ accent ++ "b", suffixByWidthIgnoringAnsi("a\x1b[1m" ++ accent ++ "b", 1));
    // Text that fits keeps all of it.
    try std.testing.expectEqualStrings(accent ++ "ab", suffixByWidth(accent ++ "ab", 2));
}

test "visibleWidth counts emoji as two cells" {
    try std.testing.expectEqual(@as(usize, 4), visibleWidth("a\xf0\x9f\x98\x80b"));
}

test "visibleWidth counts the Arabic letter mark as no cell, like the other bidi marks" {
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("a\u{061c}b"));
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("a\u{200e}b"));
    // Its neighbours are Arabic punctuation, which takes a cell.
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{061b}\u{061d}"));
}

test "visibleWidthIgnoringAnsi skips CSI sequences" {
    try std.testing.expectEqual(@as(usize, 5), visibleWidthIgnoringAnsi("\x1b[1mhello\x1b[22m"));
    try std.testing.expectEqual(@as(usize, 3), visibleWidthIgnoringAnsi("\x1b[48;5;236mfoo\x1b[49m"));
    try std.testing.expectEqual(@as(usize, 7), visibleWidthIgnoringAnsi("\x1b[1mEnfoque\x1b[22m"));
}

// The fit check takes the place of a whole-text measure, so it must
// give the same answer for every text and width, at no columns too.
test "fitsWidthIgnoringAnsi answers as the whole-text width does" {
    const texts = [_][]const u8{
        "",
        "\x1b[1m\x1b[22m",
        "\u{301}\u{200b}",
        "\x1b[2m\u{301}\x1b[22m",
        "hello",
        "\x1b[1mhello\x1b[22m world",
        "\u{65e5}\u{672c}a",
        "a\u{65e5}",
        "\u{1f469}\u{200d}\u{1f4bb}x",
        "1\u{fe0f}\u{20e3}",
        "e\u{301}e\u{301}",
        "\xff\xfe a \xc3",
        "ab\x1b[",
        "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\",
        "a\x00b\x07c\x7f",
        "\tab\tc",
        "one\ntwo",
    };
    for (texts) |text| {
        const width = visibleWidthIgnoringAnsi(text);
        for (0..width + 3) |max_width| {
            errdefer std.debug.print("text {f} max_width {d}\n", .{ std.zig.fmtString(text), max_width });
            try std.testing.expectEqual(width <= max_width, fitsWidthIgnoringAnsi(text, max_width));
        }
        try std.testing.expect(fitsWidthIgnoringAnsi(text, std.math.maxInt(usize)));
    }
}

test "fitsWidthIgnoringAnsi reads a long text only up to the columns" {
    const alloc = std.testing.allocator;
    var reads: [2]usize = undefined;
    for ([_]usize{ 60, 600 }, &reads) |words, *read| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        for (0..words) |_| try text.appendSlice(alloc, "\x1b[1mword\x1b[22m ");
        const before = unitReadsForTest();
        try std.testing.expect(!fitsWidthIgnoringAnsi(text.items, 20));
        read.* = unitReadsForTest() - before;
    }
    try std.testing.expectEqual(reads[0], reads[1]);
    try std.testing.expect(reads[0] <= 21);
}

test "shouldWrapAt is strictly overflow-based" {
    try std.testing.expect(!shouldWrapAt(10, 1, 10));
    try std.testing.expect(shouldWrapAt(10, 2, 10));
    try std.testing.expect(!shouldWrapAt(1, 1, 1));

    // Start at c = 2 so c - 1 stays >= 1; cols = 0 is excluded by the
    // helper precondition and guarded by current callers.
    var c: u16 = 2;
    while (c <= 256) : (c += 1) {
        try std.testing.expect(!shouldWrapAt(c, 1, c));
        try std.testing.expect(shouldWrapAt(c, 1, c - 1));
    }

    try std.testing.expect(shouldWrapAt(65535, 2, 65535));
}

test "nextTabStopColumn uses absolute stops and clamps safely" {
    try std.testing.expectEqual(@as(u16, 9), nextTabStopColumn(1, 80));
    try std.testing.expectEqual(@as(u16, 9), nextTabStopColumn(8, 80));
    try std.testing.expectEqual(@as(u16, 17), nextTabStopColumn(9, 80));
    try std.testing.expectEqual(@as(u16, 8), nextTabStopColumn(1, 8));
    try std.testing.expectEqual(@as(u16, 10), nextTabStopColumn(10, 10));
    try std.testing.expectEqual(@as(u16, 10), nextTabStopColumn(11, 10));
    try std.testing.expectEqual(@as(u16, 65535), nextTabStopColumn(65535, 65535));
}

test "bounded code tab and blockquote displayUnitAt keeps tab width zero" {
    const unit = displayUnitAt("\t", 0);
    try std.testing.expectEqual(@as(usize, 1), unit.byte_len);
    try std.testing.expectEqual(@as(usize, 0), unit.cell_width);
    try std.testing.expectEqual(@as(usize, 8), tab_stop_width);
    try std.testing.expectEqual(@as(usize, 8), tabAdvance(0));
    try std.testing.expectEqual(@as(usize, 1), tabAdvance(7));
    try std.testing.expectEqual(@as(usize, 8), tabAdvance(8));
    try std.testing.expectEqual(@as(usize, 0), codeIndentWidth(""));
    try std.testing.expectEqual(@as(usize, 8), codeIndentWidth("\t"));
    try std.testing.expectEqual(@as(usize, 8), codeIndentWidth("   \t"));
    try std.testing.expectEqual(@as(usize, 77), codeIndentWidth("\t\t\t\t\t\t\t\t\t     "));
    try std.testing.expect(continuationPrefixFits(5, 5, 6));
    try std.testing.expect(!continuationPrefixFits(6, 6, 6));
    try std.testing.expect(!continuationPrefixFits(7, 7, 6));
    try std.testing.expect(!continuationPrefixFits(0, 0, 0));
    try std.testing.expect(!continuationPrefixFits(77, 14, 78));
    try std.testing.expect(continuationPrefixFits(8, 1, 18));
    try std.testing.expect(!continuationPrefixFits(0, std.math.maxInt(usize), 1));
    try std.testing.expect(continuationPrefixFits(0, 0, std.math.maxInt(usize)));
    try std.testing.expect(!continuationPrefixFits(std.math.maxInt(usize), 0, std.math.maxInt(usize)));
}

test "prefixByWidthIgnoringAnsi keeps opening OSC-8 attached to visible bytes" {
    // OSC-8 open does not consume any visible cells; the first two bytes of
    // the hyperlink body do. Budget of 2 keeps the open + 2 cells.
    const text = "\x1b]8;;file:///x\x1b\\ab\x1b]8;;\x1b\\";
    const out = prefixByWidthIgnoringAnsi(text, 2);
    try std.testing.expectEqual(@as(usize, 2), visibleWidthIgnoringAnsi(out));
    try std.testing.expect(std.mem.find(u8, out, "\x1b]8;;file:///x\x1b\\") != null);
}

test "cutPrefixIgnoringAnsi leaves out the sequences of the unit that does not fit" {
    // A style, a link, and a mark that start the text the cut leaves out.
    try std.testing.expectEqualStrings("ab", cutPrefixIgnoringAnsi("ab\x1b[1mcd", 2));
    try std.testing.expectEqualStrings("ab", cutPrefixIgnoringAnsi("ab\x1b]8;;file:///x\x1b\\\x1b[4mcd\x1b[24m\x1b]8;;\x1b\\", 2));
    try std.testing.expectEqualStrings("ab", cutPrefixIgnoringAnsi("ab\x1b[1m\u{0301}cd", 2));
    // A wide unit that does not fit leaves out its style too.
    try std.testing.expectEqualStrings("abc", cutPrefixIgnoringAnsi("abc\x1b[1m\u{6f22}", 4));
    // Sequences before a unit that fits stay, and a mark right after a drawn
    // unit is that unit's.
    try std.testing.expectEqualStrings("a\x1b[1mb", cutPrefixIgnoringAnsi("a\x1b[1mbc", 2));
    try std.testing.expectEqualStrings("a\u{0301}", cutPrefixIgnoringAnsi("a\u{0301}b", 1));
    // A text that fits keeps its end.
    try std.testing.expectEqualStrings("ab\x1b[0m", cutPrefixIgnoringAnsi("ab\x1b[0m", 2));
    try std.testing.expectEqualStrings("", cutPrefixIgnoringAnsi("\x1b[31mhello", 0));
}

test "cutPrefixIgnoringAnsi reads a bare ESC and an unterminated sequence as the width scan does" {
    // A bare ESC before a character's lead byte is a sequence of its own, and
    // the character after it is drawn.
    try std.testing.expectEqualStrings("a", cutPrefixIgnoringAnsi("a\x1b\xc3\xa9b", 1));
    try std.testing.expectEqualStrings("a\x1b\xc3\xa9", cutPrefixIgnoringAnsi("a\x1b\xc3\xa9b", 2));
    // A bare ESC at the end stays with a text that fits, and goes with the
    // unit a cut leaves out.
    try std.testing.expectEqualStrings("ab\x1b", cutPrefixIgnoringAnsi("ab\x1b", 2));
    try std.testing.expectEqualStrings("a", cutPrefixIgnoringAnsi("ab\x1b", 1));
    // A two-byte escape before the unit that does not fit goes with it.
    try std.testing.expectEqualStrings("ab", cutPrefixIgnoringAnsi("ab\x1bMcd", 2));
    // An unterminated CSI or OSC runs to the end, so nothing after it draws.
    try std.testing.expectEqualStrings("ab\x1b[31", cutPrefixIgnoringAnsi("ab\x1b[31", 2));
    try std.testing.expectEqualStrings("a", cutPrefixIgnoringAnsi("ab\x1b[31", 1));
    const open_link = "ab\x1b]8;;file:///x cd";
    try std.testing.expectEqual(@as(usize, 2), visibleWidthIgnoringAnsi(open_link));
    try std.testing.expectEqualStrings(open_link, cutPrefixIgnoringAnsi(open_link, 2));
    try std.testing.expectEqualStrings("a", cutPrefixIgnoringAnsi(open_link, 1));
}

test "withoutTrailingSequences leaves out the sequences after the last drawn unit" {
    try std.testing.expectEqualStrings("ab", withoutTrailingSequences("ab\x1b[1m"));
    try std.testing.expectEqualStrings("ab", withoutTrailingSequences("ab\x1b]8;;file:///x\x1b\\"));
    // A mark right after those sequences goes with them.
    try std.testing.expectEqualStrings("ab", withoutTrailingSequences("ab\x1b[1m\u{0301}"));
    try std.testing.expectEqualStrings("", withoutTrailingSequences("\x1b[1m"));
    // Sequences before a drawn unit, and a mark right after one, stay.
    try std.testing.expectEqualStrings("a\x1b[1mb", withoutTrailingSequences("a\x1b[1mb"));
    try std.testing.expectEqualStrings("a\u{0301}", withoutTrailingSequences("a\u{0301}"));
    try std.testing.expectEqualStrings("", withoutTrailingSequences(""));
}

test "withoutTrailingSequences reads a bare ESC and an unterminated sequence as the width scan does" {
    // A bare ESC at the end, and a two-byte escape, are sequences of their own.
    try std.testing.expectEqualStrings("ab", withoutTrailingSequences("ab\x1b"));
    try std.testing.expectEqualStrings("ab", withoutTrailingSequences("ab\x1bM"));
    // A bare ESC before a character's lead byte stays with the character
    // after it, which is drawn.
    try std.testing.expectEqualStrings("a\x1b\xc3\xa9", withoutTrailingSequences("a\x1b\xc3\xa9"));
    // An unterminated CSI or OSC runs to the end, so it all goes.
    try std.testing.expectEqualStrings("ab", withoutTrailingSequences("ab\x1b[31"));
    try std.testing.expectEqualStrings("ab", withoutTrailingSequences("ab\x1b]8;;file:///x cd"));
    try std.testing.expectEqualStrings("", withoutTrailingSequences("\x1b]8;;file:///x cd"));
}

test "prefixByWidthIgnoringAnsi returns empty on zero budget" {
    try std.testing.expectEqualStrings("", prefixByWidthIgnoringAnsi("\x1b[31mhello\x1b[0m", 0));
}

test "suffixByWidthIgnoringAnsi tolerates ANSI around multibyte runes" {
    const text = "a\x1b]8;;file:///\xc2\xa0.png\x1b\\[Image 1]\x1b]8;;\x1b\\";
    const out = suffixByWidthIgnoringAnsi(text, 9);
    try std.testing.expectEqual(@as(usize, 9), visibleWidthIgnoringAnsi(out));
}

test "suffixByWidthIgnoringAnsi returns full text when it fits" {
    const text = "\x1b[31mhi\x1b[0m";
    try std.testing.expectEqualStrings(text, suffixByWidthIgnoringAnsi(text, 5));
}

test "decodeNextRune advances through invalid UTF-8" {
    const text = "\xf0\x28\x8c\x28";
    const first = decodeNextRune(text, 0);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqual(@as(u21, 0xfffd), first.codepoint);

    const second = decodeNextRune(text, first.len);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expectEqual(@as(u21, '('), second.codepoint);
}

test "ansiSequenceEnd handles OSC terminated by ESC backslash" {
    const text = "\x1b]8;;file:///x\x1b\\body";
    try std.testing.expectEqual(@as(usize, 16), ansiSequenceEnd(text, 0));
    try std.testing.expectEqual(@as(usize, 4), visibleWidthIgnoringAnsi(text));
}

test "runeWidth preserves current width table semantics" {
    try std.testing.expectEqual(@as(usize, 0), runeWidth(0));
    try std.testing.expectEqual(@as(usize, 0), runeWidth(0x07));
    try std.testing.expectEqual(@as(usize, 0), runeWidth(0x1b));
    try std.testing.expectEqual(@as(usize, 0), runeWidth(0x80));
    try std.testing.expectEqual(@as(usize, 0), runeWidth(0x9f));
    try std.testing.expectEqual(@as(usize, 0), runeWidth(0x0301));
    try std.testing.expectEqual(@as(usize, 0), runeWidth(0x1ab0));
    try std.testing.expectEqual(@as(usize, 2), runeWidth(0x4e00));
    try std.testing.expectEqual(@as(usize, 2), runeWidth(0x1f600));
    try std.testing.expectEqual(@as(usize, 1), runeWidth(0xff66));
    try std.testing.expectEqual(@as(usize, 1), runeWidth('a'));
    try std.testing.expectEqual(@as(usize, 1), runeWidth(' '));
    try std.testing.expectEqual(@as(usize, 0), runeWidth(0x09));
}

test "decodeNextRune preserves boundary and invalid-byte behavior" {
    try std.testing.expectEqual(DecodedRune{ .len = 0, .codepoint = 0 }, decodeNextRune("", 0));
    try std.testing.expectEqual(DecodedRune{ .len = 0, .codepoint = 0 }, decodeNextRune("a", 1));
    try std.testing.expectEqual(DecodedRune{ .len = 1, .codepoint = 0xfffd }, decodeNextRune("\xff", 0));
    try std.testing.expectEqual(DecodedRune{ .len = 1, .codepoint = 0xfffd }, decodeNextRune("\xf0", 0));
    try std.testing.expectEqual(DecodedRune{ .len = 1, .codepoint = 0xfffd }, decodeNextRune("\xc0\x80", 0));
}

test "ansiSequenceEnd preserves current CSI OSC and ESC boundaries" {
    try std.testing.expectEqual(@as(usize, 3), ansiSequenceEnd("\x1b[m", 0));
    try std.testing.expectEqual(@as(usize, 7), ansiSequenceEnd("\x1b[1;31m", 0));
    try std.testing.expectEqual(@as(usize, 3), ansiSequenceEnd("\x1b[K", 0));

    const unterminated_csi = "\x1b[";
    try std.testing.expectEqual(unterminated_csi.len, ansiSequenceEnd(unterminated_csi, 0));

    try std.testing.expectEqual(@as(usize, 9), ansiSequenceEnd("\x1b]8;;url\x07", 0));
    try std.testing.expectEqual(@as(usize, 10), ansiSequenceEnd("\x1b]8;;url\x1b\\", 0));

    const unterminated_osc = "\x1b]8;;url";
    try std.testing.expectEqual(unterminated_osc.len, ansiSequenceEnd(unterminated_osc, 0));

    try std.testing.expectEqual(@as(usize, 2), ansiSequenceEnd("\x1bA", 0));

    const bare_escape = "\x1b";
    try std.testing.expectEqual(bare_escape.len, ansiSequenceEnd(bare_escape, 0));
}

test "ansiSequenceEnd ends a bare ESC before a multi-byte character at the ESC" {
    // A byte of 0x80 or more is a character's lead byte, never the final byte
    // of a two-byte escape, so the character after the ESC stays whole.
    try std.testing.expectEqual(@as(usize, 1), ansiSequenceEnd("\x1b\xd0\xaf", 0));
    try std.testing.expectEqual(@as(usize, 1), ansiSequenceEnd("\x1b\xe2\x82\xac", 0));
    try std.testing.expectEqual(@as(usize, 1), ansiSequenceEnd("\x1b\xf0\x9f\x98\x80", 0));
    try std.testing.expectEqual(@as(usize, 1), ansiSequenceEnd("\x1b\x80", 0));
    try std.testing.expectEqual(@as(usize, 2), ansiSequenceEnd("\x1bA\xd0\xaf", 0));
}

test "ansiSequenceEnd skips an escape with intermediate bytes through its final byte" {
    // `tput sgr0` writes ESC ( B before ESC [ m.
    try std.testing.expectEqual(@as(usize, 3), ansiSequenceEnd("\x1b(B\x1b[m", 0));
    try std.testing.expectEqual(@as(usize, 3), ansiSequenceEnd("\x1b)0", 0));
    try std.testing.expectEqual(@as(usize, 3), ansiSequenceEnd("\x1b#8", 0));
    try std.testing.expectEqual(@as(usize, 3), ansiSequenceEnd("\x1b%G", 0));
    try std.testing.expectEqual(@as(usize, 3), ansiSequenceEnd("\x1b F", 0));
    try std.testing.expectEqual(@as(usize, 4), ansiSequenceEnd("\x1b$(B", 0));

    // One the text cuts off runs to its end.
    try std.testing.expectEqual(@as(usize, 2), ansiSequenceEnd("\x1b(", 0));
    try std.testing.expectEqual(@as(usize, 3), ansiSequenceEnd("\x1b$(", 0));

    // A byte that ends no escape is not part of it.
    try std.testing.expectEqual(@as(usize, 2), ansiSequenceEnd("\x1b(\nB", 0));
    try std.testing.expectEqual(@as(usize, 2), ansiSequenceEnd("\x1b(\x1b[m", 0));

    try std.testing.expectEqual(@as(usize, 12), visibleWidthIgnoringAnsi("\x1b%G\x1b)0\x1b#8Build failed\x1b(B\x1b[m"));
    try std.testing.expectEqual(@as(usize, 14), visibleWidthIgnoringAnsi("\x1b]8;;file:///x\x07Problems found\x1b]8;;\x07"));
    try std.testing.expectEqual(@as(usize, 14), visibleWidthIgnoringAnsi("\x1b]8;;file:///x\x1b\\Problems found\x1b]8;;\x1b\\"));
}

test "previousRuneStart preserves byte-boundary behavior" {
    try std.testing.expectEqual(@as(usize, 4), previousRuneStart("hello", 5));
    try std.testing.expectEqual(@as(usize, 1), previousRuneStart("a\xf0\x9f\x98\x80b", 5));
    try std.testing.expectEqual(@as(usize, 0), previousRuneStart("", 0));
    try std.testing.expectEqual(@as(usize, 0), previousRuneStart("a", 1));
}

test "prefixByWidth and suffixByWidth preserve boundary behavior" {
    try std.testing.expectEqualStrings("", prefixByWidth("ab", 0));
    try std.testing.expectEqualStrings("a", prefixByWidth("ab", 1));
    try std.testing.expectEqualStrings("ab", prefixByWidth("ab", 2));
    try std.testing.expectEqualStrings("ab", prefixByWidth("ab", 100));

    const suffix_zero = suffixByWidth("ab", 0);
    try std.testing.expectEqual(@as(usize, 0), suffix_zero.len);
    try std.testing.expectEqualStrings("b", suffixByWidth("ab", 1));
    try std.testing.expectEqualStrings("\xf0\x9f\x98\x80b", suffixByWidth("a\xf0\x9f\x98\x80b", 3));
}

test "shouldWrapAt preserves documented edge behavior" {
    try std.testing.expect(shouldWrapAt(1, 2, 1));
    try std.testing.expect(!shouldWrapAt(1, 1, 80));
    try std.testing.expect(!shouldWrapAt(80, 1, 80));
    try std.testing.expect(shouldWrapAt(80, 2, 80));
}

test "statusPrefixEnd detects a leading status rune and space" {
    try std.testing.expectEqual(@as(usize, 4), statusPrefixEnd("▲ error"));
    try std.testing.expectEqual(@as(usize, 2), statusPrefixEnd("x error"));
    try std.testing.expectEqual(@as(usize, 0), statusPrefixEnd("error text"));
    try std.testing.expectEqual(@as(usize, 0), statusPrefixEnd("▲"));
    try std.testing.expectEqual(@as(usize, 0), statusPrefixEnd(""));
    // A first unit that draws no cell,
    // such as the escape of an `ESC SP` sequence, is no status mark, and
    // taking it would split the sequence.
    try std.testing.expectEqual(@as(usize, 0), statusPrefixEnd("\x1b  bcd"));
    try std.testing.expectEqual(@as(usize, 0), statusPrefixEnd("\x1b ?x yz"));
    try std.testing.expectEqual(@as(usize, 0), statusPrefixEnd("\u{200d} joined"));
    try std.testing.expectEqual(@as(usize, 0), statusPrefixEnd("\t tabbed"));
}

test "wrapCutIgnoringAnsi prefers the last space inside the budget" {
    try std.testing.expectEqualStrings("aaaa bbbb", wrapCutIgnoringAnsi("aaaa bbbb cccc", 10));
    try std.testing.expectEqualStrings("aaaaa", wrapCutIgnoringAnsi("aaaaabbbbbcc", 5));
    try std.testing.expectEqualStrings(" a", wrapCutIgnoringAnsi(" abcd", 2));
    try std.testing.expectEqualStrings("aaaa bbbb cccc", wrapCutIgnoringAnsi("aaaa bbbb cccc", 20));
    try std.testing.expectEqualStrings("\x1b[31maaaa", wrapCutIgnoringAnsi("\x1b[31maaaa bbbb\x1b[0m", 6));
    // A space inside an OSC 8 URL is not a break.
    try std.testing.expectEqualStrings(
        "see",
        wrapCutIgnoringAnsi("see \x1b]8;id=1;https://x.io/a b\x1b\\docs more", 7),
    );
}

test "wrapCutIgnoringAnsi keeps whole a sequence that ends in a space or a tab" {
    // The trim of the spaces before a break never takes the tab off `ESC`
    // and a tab, or the space and the tab off `ESC`, a space, and a tab,
    // which would leave the line inside the sequence.
    // At 3 columns the sequence after the space is inside the cut.
    const Case = struct { text: []const u8, width: usize, visible: usize };
    for ([_]Case{
        .{ .text = "ab\x1b\t cd", .width = 2, .visible = 2 },
        .{ .text = "ab\x1b \t cd", .width = 2, .visible = 2 },
        .{ .text = "ab \x1b\t cd", .width = 3, .visible = 3 },
    }) |case| {
        errdefer std.debug.print("text: {f} at {d}\n", .{ std.ascii.hexEscape(case.text, .lower), case.width });
        const wrapped = wrapCutIgnoringAnsi(case.text, case.width);
        try std.testing.expect(isAnsiScanBoundary(case.text, wrapped.len));
        try std.testing.expectEqual(case.visible, visibleWidthIgnoringAnsi(wrapped));
    }
    try std.testing.expectEqualStrings("ab\x1b\t", wrapCutIgnoringAnsi("ab\x1b\t cd", 2));
    try std.testing.expectEqualStrings("ab \x1b\t", wrapCutIgnoringAnsi("ab \x1b\t cd", 3));
    // Spaces and tabs of their own still go, and a space before a sequence
    // at the end stays.
    try std.testing.expectEqualStrings("ab", withoutSpacesAtEnd("ab \t "));
    try std.testing.expectEqualStrings("ab\x1b[0m", withoutSpacesAtEnd("ab\x1b[0m  "));
    try std.testing.expectEqualStrings("ab \x1b[0m", withoutSpacesAtEnd("ab \x1b[0m"));
    try std.testing.expectEqualStrings("", withoutSpacesAtEnd(" \t"));
}

test "wrapCutIgnoringAnsi keeps the whole word when a space or tab comes right after the width" {
    try std.testing.expectEqualStrings("aaaa bbbb", wrapCutIgnoringAnsi("aaaa bbbb cccc", 9));
    try std.testing.expectEqualStrings("aaaa bbbb", wrapCutIgnoringAnsi("aaaa bbbb\tcccc", 9));
    // One cell short of the space, the cut still goes back to the last space.
    try std.testing.expectEqualStrings("aaaa", wrapCutIgnoringAnsi("aaaa bbbb cccc", 8));
    // The spaces before the cut stay off the line.
    try std.testing.expectEqualStrings("aaaa", wrapCutIgnoringAnsi("aaaa  bbbb", 5));
    try std.testing.expectEqualStrings("aaaa", wrapCutIgnoringAnsi("aaaa \t bbbb", 5));
    // So do the spaces before an earlier space that the cut goes back to.
    try std.testing.expectEqualStrings("aa", wrapCutIgnoringAnsi("aa  bbbbbb", 7));
    // A line of only spaces keeps them, so it still takes the columns.
    try std.testing.expectEqualStrings("  ", wrapCutIgnoringAnsi("   abc", 2));
    try std.testing.expectEqualStrings("\x1b[41m  ", wrapCutIgnoringAnsi("\x1b[41m   abc", 2));
    // An escape right before the space stays on the line.
    try std.testing.expectEqualStrings(
        "\x1b[31maaaa bbbb\x1b[0m",
        wrapCutIgnoringAnsi("\x1b[31maaaa bbbb\x1b[0m cccc", 9),
    );
    try std.testing.expectEqualStrings(
        "see \x1b]8;id=1;https://x.io/a b\x1b\\docs",
        wrapCutIgnoringAnsi("see \x1b]8;id=1;https://x.io/a b\x1b\\docs more", 8),
    );
}

test "trimBreakWhitespace strips leading spaces and tabs" {
    try std.testing.expectEqualStrings("abc", trimBreakWhitespace(" \t abc"));
    try std.testing.expectEqualStrings("abc ", trimBreakWhitespace("abc "));
    try std.testing.expectEqualStrings("", trimBreakWhitespace("  "));
}

test "widestFitting picks the first variant that fits and falls back to the last" {
    const variants = [_][]const u8{ "long variant here", "medium one", "short" };
    try std.testing.expectEqualStrings("long variant here", widestFitting(&variants, 40));
    try std.testing.expectEqualStrings("long variant here", widestFitting(&variants, 17));
    try std.testing.expectEqualStrings("medium one", widestFitting(&variants, 16));
    try std.testing.expectEqualStrings("short", widestFitting(&variants, 9));
    try std.testing.expectEqualStrings("short", widestFitting(&variants, 2));
    const wide = [_][]const u8{ "漢漢漢", "漢" };
    try std.testing.expectEqualStrings("漢", widestFitting(&wide, 5));
}

test "display unit widths cover presentation and RGI sequences" {
    const Case = struct {
        text: []const u8,
        width: usize,
    };
    const cases = [_]Case{
        .{ .text = "A", .width = 1 },
        .{ .text = "\u{754C}", .width = 2 },
        .{ .text = "a\u{0301}", .width = 1 },
        .{ .text = "\xff", .width = 1 },
        .{ .text = "\u{2705}", .width = 2 },
        .{ .text = "\u{274C}", .width = 2 },
        .{ .text = "\u{2600}\u{FE0E}", .width = 1 },
        .{ .text = "\u{231A}\u{FE0E}", .width = 2 },
        .{ .text = "\u{26A1}\u{FE0E}", .width = 2 },
        .{ .text = "\u{2600}\u{FE0F}", .width = 2 },
        .{ .text = "\u{1F44D}\u{1F3FD}", .width = 2 },
        .{ .text = "\u{1F1FA}\u{1F1F8}", .width = 2 },
        .{ .text = "#\u{FE0F}\u{20E3}", .width = 2 },
        .{ .text = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}", .width = 2 },
        .{ .text = "\u{1F469}\u{200D}\u{1F4BB}", .width = 2 },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.width, visibleWidth(case.text));
    }
}

test "display unit scanner returns exact sequence byte spans" {
    const Case = struct {
        text: []const u8,
        cell_width: usize,
    };
    const cases = [_]Case{
        .{ .text = "A", .cell_width = 1 },
        .{ .text = "\u{754C}", .cell_width = 2 },
        .{ .text = "\xff", .cell_width = 1 },
        .{ .text = "\u{2705}", .cell_width = 2 },
        .{ .text = "\u{2600}\u{FE0E}", .cell_width = 1 },
        .{ .text = "\u{231A}\u{FE0E}", .cell_width = 2 },
        .{ .text = "\u{26A1}\u{FE0E}", .cell_width = 2 },
        .{ .text = "\u{2600}\u{FE0F}", .cell_width = 2 },
        .{ .text = "\u{1F44D}\u{1F3FD}", .cell_width = 2 },
        .{ .text = "\u{1F1FA}\u{1F1F8}", .cell_width = 2 },
        .{ .text = "#\u{FE0F}\u{20E3}", .cell_width = 2 },
        .{ .text = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}", .cell_width = 2 },
        .{ .text = "\u{1F469}\u{200D}\u{1F4BB}", .cell_width = 2 },
    };

    for (cases) |case| {
        try std.testing.expectEqual(
            DisplayUnit{ .byte_len = case.text.len, .cell_width = case.cell_width },
            displayUnitAt(case.text, 0),
        );
    }

    try std.testing.expectEqual(
        DisplayUnit{ .byte_len = 0, .cell_width = 0 },
        displayUnitAt("", 0),
    );
}

test "display unit scanner rejects sequence lookalikes" {
    const stray_selector = "A\u{FE0F}";
    try std.testing.expectEqual(
        DisplayUnit{ .byte_len = 1, .cell_width = 1 },
        displayUnitAt(stray_selector, 0),
    );
    try std.testing.expectEqual(@as(usize, 1), visibleWidth(stray_selector));

    const invalid_flag = "\u{1F1E6}\u{1F1E6}";
    try std.testing.expectEqual(@as(usize, 4), visibleWidth(invalid_flag));
    try std.testing.expectEqual(@as(usize, 4), displayUnitAt(invalid_flag, 0).byte_len);

    const incomplete_keycap = "#\u{20E3}";
    try std.testing.expectEqual(@as(usize, 1), displayUnitAt(incomplete_keycap, 0).byte_len);
    try std.testing.expectEqual(@as(usize, 1), visibleWidth(incomplete_keycap));

    const incomplete_tag = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}";
    try std.testing.expectEqual(@as(usize, 4), displayUnitAt(incomplete_tag, 0).byte_len);

    const invalid_zwj = "\u{1F469}\u{200D}A";
    try std.testing.expectEqual(@as(usize, 4), displayUnitAt(invalid_zwj, 0).byte_len);
    try std.testing.expectEqual(@as(usize, 3), visibleWidth(invalid_zwj));
}

test "ordinary ascii keycap candidates stay on the single-byte path" {
    const text = "0123456789#*";
    for (text, 0..) |_, index| {
        try std.testing.expectEqual(
            DisplayUnit{ .byte_len = 1, .cell_width = 1 },
            displayUnitAt(text, index),
        );
    }
}

test "display unit clipping preserves sequence boundaries" {
    const sequence = "\u{1F44D}\u{1F3FD}";
    const text = "a" ++ sequence ++ "b";
    try std.testing.expectEqualStrings("a", prefixByWidth(text, 2));
    try std.testing.expectEqualStrings("a" ++ sequence, prefixByWidth(text, 3));
    try std.testing.expectEqualStrings("b", suffixByWidth(text, 1));
    try std.testing.expectEqualStrings(sequence ++ "b", suffixByWidth(text, 3));

    const styled = "\x1b[31m" ++ sequence ++ "\x1b[0m";
    try std.testing.expectEqualStrings(styled, prefixByWidthIgnoringAnsi(styled, 2));
    try std.testing.expectEqualStrings(styled, suffixByWidthIgnoringAnsi(styled, 2));
    try std.testing.expectEqual(sequence.len + 1, statusPrefixEnd(sequence ++ " active"));
}

test "fuzz display unit boundaries" {
    try std.testing.fuzz({}, fuzzDisplayUnitBoundaries, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "plain text",
            "\xff\xf0\x28\x8c\x28",
            "\u{2600}\u{FE0E}\u{2600}\u{FE0F}",
            "\u{1F44D}\u{1F3FD}\u{1F1FA}\u{1F1F8}",
            "#\u{FE0F}\u{20E3}\u{1F469}\u{200D}\u{1F4BB}",
            "ab\x1b[1m\u{0301}cd\x1b[0m",
            "\x1b]8;;file:///x\x1b\\ab\x1b]8;;\x1b\\c",
            "a\x1b\xc3\xa9b\x1bMc",
            "ab\x1b[31",
            "a\x1b]8;;file:///unterminated cd",
            "one two\x1b[1m three \u{6f22}\u{5b57} four",
            "a \x1b]8;;file:///x y\x1b\\b c\x1b]8;;\x1b\\ d\t\u{1F44D}\u{1F3FD}",
            "ab\x1b\t cd",
            "ab\x1b \t cd",
            "ab\x1b[1m\u{0301}",
            // A long unit that starts 33 to 40 bytes before the end
            // of a run of non-ASCII text, so the cuts inside it fall where
            // `finalUnitsEnd` must hold it back. A forward bound k bytes short
            // hands it on when it is longer than `max_unit_bytes - k` bytes:
            // the ZWJ family (25 bytes) finds k from 16, the flag (8) from 33,
            // the tag flag (28) from 13, and the kiss with skin tones (35),
            // the longest kind, from 6.
            "ab \u{65e5}\u{65e5}\u{65e5}\u{65e5}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}\u{65e5}\u{65e5}\u{e9} tl\n",
            "ab \u{65e5}\u{65e5}\u{65e5}\u{65e5}\u{1F1EF}\u{1F1F5}\u{65e5}\u{65e5}\u{65e5}\u{65e5}\u{65e5}\u{65e5}\u{65e5}\u{65e5}\u{e9} tl\n",
            "ab \u{65e5}\u{65e5}\u{65e5}\u{65e5}\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}\u{65e5}\u{65e5}\u{e9} tl\n",
            "ab \u{65e5}\u{65e5}\u{65e5}\u{65e5}\u{1F469}\u{1F3FB}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F48B}\u{200D}\u{1F468}\u{1F3FC}\u{65e5}\u{e9} tl\n",
            "か\u{3099}き\u{3099}は\u{309a}\u{1100}\u{1161}\u{11a8}\u{1100}\u{d7b0}\u{d7cb}\u{ac00}\u{d7cb}",
            "م\u{064e}\u{0600}\u{06dd}ש\u{05b8}\u{05c1}ผ\u{0e39}\u{0e49}a\u{180e}\u{fff9}\u{1f3fb}\u{1f44d}\u{1f3fb}",
        }) ++ @import("fuzz_corpus").display_width.*),
    });
}

test "every saved input of the display_width fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").display_width, display_width_buffer_bytes);
}

/// The most bytes of an input that `fuzzDisplayUnitBoundaries` reads. A saved input past it
/// reads as empty.
const display_width_buffer_bytes = 256;

fn fuzzDisplayUnitBoundaries(_: void, smith: *std.testing.Smith) !void {
    var buffer: [display_width_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const text = buffer[0..len];

    var expected_width: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const unit = displayUnitAt(text, index);
        try std.testing.expect(unit.byte_len > 0);
        try std.testing.expect(unit.byte_len <= text.len - index);
        try std.testing.expect(unit.cell_width <= max_cell_width);
        try std.testing.expectEqual(unit, displayUnitAt(text, index));
        expected_width +|= unit.cell_width;
        index += unit.byte_len;
    }
    try std.testing.expectEqual(text.len, index);
    try std.testing.expectEqual(expected_width, visibleWidth(text));

    const budgets = [_]usize{
        0,
        @min(expected_width / 2, 16),
        @min(expected_width +| 2, 16),
    };
    for (budgets) |budget| {
        const prefix = prefixByWidth(text, budget);
        const suffix = suffixByWidth(text, budget);
        try std.testing.expect(isDisplayUnitBoundary(text, prefix.len));
        try std.testing.expect(isDisplayUnitBoundary(text, text.len - suffix.len));
        const prefix_width = visibleWidth(prefix);
        const suffix_width = visibleWidth(suffix);
        try std.testing.expect(prefix_width <= budget);
        try std.testing.expect(suffix_width <= budget);
        try std.testing.expect(prefix_width <= expected_width);
        try std.testing.expect(suffix_width <= expected_width);
        // Cutting after a non-empty prefix must keep trailing zero-width
        // combining/format/jamo marks attached to their base rather than
        // stranding them at the start of the remainder.
        if (prefix.len > 0 and prefix.len < text.len) {
            const next_cp = decodeNextRune(text, prefix.len).codepoint;
            try std.testing.expect(!isZeroWidthContinuation(next_cp));
        }
        // Cutting a suffix must not begin on a stranded zero-width mark.
        if (suffix.len > 0 and suffix.len < text.len) {
            const start_cp = decodeNextRune(suffix, 0).codepoint;
            try std.testing.expect(!isZeroWidthContinuation(start_cp));
        }
    }

    // A cut that a marker follows draws the same columns as the plain prefix
    // and leaves out only sequences and zero-width marks; a text that fits
    // stays whole.
    const ansi_width = visibleWidthIgnoringAnsi(text);
    const cut_budgets = [_]usize{ 0, 1, ansi_width / 2, ansi_width -| 1, ansi_width, ansi_width +| 1 };
    for (cut_budgets) |budget| {
        const cut = cutPrefixIgnoringAnsi(text, budget);
        const prefix = prefixByWidthIgnoringAnsi(text, budget);
        try std.testing.expect(cut.len <= prefix.len);
        try std.testing.expect(visibleWidthIgnoringAnsi(cut) <= budget);
        try std.testing.expectEqual(visibleWidthIgnoringAnsi(prefix), visibleWidthIgnoringAnsi(cut));
        if (budget > 0 and ansi_width <= budget) try std.testing.expectEqualStrings(text, cut);
        // A cut ends at its last drawn unit: what the plain prefix keeps
        // after it draws nothing, and none of it stays at the cut's end.
        if (cut.len < text.len) {
            try std.testing.expect(!sequenceAfterLastDrawnUnit(cut));
            try std.testing.expectEqual(cut.len, withoutTrailingSequences(cut).len);
            try std.testing.expectEqual(@as(usize, 0), visibleWidthIgnoringAnsi(prefix[cut.len..]));
        }

        // A wrapped line is the plain prefix, or the part of it before its
        // last break.
        const wrapped = wrapCutIgnoringAnsi(text, budget);
        try std.testing.expect(isAnsiScanBoundary(text, wrapped.len));
        try std.testing.expect(wrapped.len <= prefix.len);
        try std.testing.expect(visibleWidthIgnoringAnsi(wrapped) <= budget);
        if (prefix.len == text.len) try std.testing.expectEqualStrings(text, wrapped);

        // The end that fits starts where the width scan steps, and leaves out
        // at most one column of the budget, the half of a wide unit.
        const suffix = suffixByWidthIgnoringAnsi(text, budget);
        try std.testing.expect(isAnsiScanBoundary(text, text.len - suffix.len));
        try std.testing.expect(visibleWidthIgnoringAnsi(suffix) <= budget);
        if (budget > 0 and ansi_width <= budget) try std.testing.expectEqualStrings(text, suffix);
        if (ansi_width > budget) try std.testing.expect(visibleWidthIgnoringAnsi(suffix) + 1 >= budget);
    }

    // Leaving out the sequences at the end, and the marks after them, keeps
    // every column, and the rest has none left to leave out.
    const trimmed = withoutTrailingSequences(text);
    try std.testing.expect(isAnsiScanBoundary(text, trimmed.len));
    try std.testing.expect(!sequenceAfterLastDrawnUnit(trimmed));
    try std.testing.expectEqual(@as(usize, 0), visibleWidthIgnoringAnsi(text[trimmed.len..]));
    try std.testing.expectEqual(ansi_width, visibleWidthIgnoringAnsi(trimmed));
    try std.testing.expectEqual(trimmed.len, withoutTrailingSequences(trimmed).len);

    // A text handed over in pieces: up to `finalUnitsEnd` of each piece, the
    // piece's units are the whole text's, and fewer than `max_unit_bytes`
    // bytes wait for the next piece. The whole text is the input's first
    // `pieces_text_bytes`, so that each input costs a bounded number of unit
    // reads. A start that is not a unit of the whole text holds no unit.
    const whole = text[0..@min(text.len, pieces_text_bytes)];
    var whole_units: [pieces_text_bytes]DisplayUnit = @splat(.{ .byte_len = 0, .cell_width = 0 });
    var start: usize = 0;
    while (start < whole.len) : (start += whole_units[start].byte_len) whole_units[start] = displayUnitAt(whole, start);
    for (0..whole.len + 1) |cut| {
        const piece = whole[0..cut];
        const end = finalUnitsEnd(piece);
        try std.testing.expect(end <= cut);
        try std.testing.expect(cut - end < max_unit_bytes);
        var at: usize = 0;
        while (at < end) {
            const unit = displayUnitAt(piece, at);
            try std.testing.expectEqual(whole_units[at], unit);
            at += unit.byte_len;
        }
        try std.testing.expectEqual(end, at);
    }
}

/// The bytes of a fuzzed input that `fuzzDisplayUnitBoundaries` cuts into
/// pieces at every byte: room for a unit that starts `max_unit_bytes` before
/// a piece's end and crosses it.
const pieces_text_bytes = 2 * max_unit_bytes;

/// Whether a sequence comes after the last unit of `text` that draws a
/// column, as one at the end does, or one with only zero-width marks after
/// it. Marks right after a drawn unit are that unit's, and stay.
fn sequenceAfterLastDrawnUnit(text: []const u8) bool {
    var index: usize = 0;
    var sequence = false;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            sequence = true;
            index = ansiSequenceEnd(text, index);
            continue;
        }
        const unit = displayUnitAt(text, index);
        if (unit.cell_width > 0) sequence = false;
        index += unit.byte_len;
    }
    return sequence;
}

/// Whether the width scan of `text`, which steps over each sequence and
/// each unit, reaches `target`.
fn isAnsiScanBoundary(text: []const u8, target: usize) bool {
    if (target > text.len) return false;
    var index: usize = 0;
    while (index < target) {
        index = if (text[index] == 0x1b) ansiSequenceEnd(text, index) else index + displayUnitAt(text, index).byte_len;
    }
    return index == target;
}

fn isDisplayUnitBoundary(text: []const u8, target: usize) bool {
    if (target > text.len) return false;
    var index: usize = 0;
    while (index < target) {
        const unit = displayUnitAt(text, index);
        if (unit.byte_len == 0 or unit.byte_len > target - index) return false;
        index += unit.byte_len;
    }
    return index == target;
}

fn isValidUtf8Boundary(text: []const u8, target: usize) bool {
    if (target == 0 or target == text.len) return true;
    var index: usize = 0;
    while (index < target) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[index]) catch {
            index += 1;
            continue;
        };
        if (index + seq_len > text.len) {
            for (text[index + 1 ..]) |b| {
                if ((b & 0b1100_0000) != 0b1000_0000) {
                    index += 1;
                    break;
                }
            } else return false;
            continue;
        }
        _ = decodeUtf8Sequence(text[index .. index + seq_len]) catch {
            index += 1;
            continue;
        };
        if (index + seq_len > target) return false;
        index += seq_len;
    }
    return true;
}

test "nextWordPieceEnd stays within bounds and preserves UTF-8 and ANSI escape boundaries" {
    try std.testing.fuzz({}, fuzzNextWordPieceEnd, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "hello world\n",
            "\x1b[31mstyled\x1b[0m text",
            "\x1b]8;;https://example.com\x07link\x1b]8;;\x07 ",
            "a\u{1F44D}\u{1F3FD}b",
            "caf\u{00E9} \u{754C} \u{1F469}\u{200D}\u{1F4BB}",
            "\xff\xf0\x28\x8c\x28",
            "tail\x1b[31",
            "utf8\xe2\x82",
            "\x9cQ \xf1\x1b\xf1\t\x84",
        }) ++ @import("fuzz_corpus").next_word_piece_end.*),
    });
}

test "every saved input of the next_word_piece_end fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").next_word_piece_end, next_word_piece_end_buffer_bytes);
}

/// The most bytes of an input that `fuzzNextWordPieceEnd` reads. A saved input past it
/// reads as empty.
const next_word_piece_end_buffer_bytes = 256;

fn fuzzNextWordPieceEnd(_: void, smith: *std.testing.Smith) !void {
    var buffer: [next_word_piece_end_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const text = buffer[0..len];

    try std.testing.expectEqual(text.len, nextWordPieceEnd(text, text.len));
    try std.testing.expectEqual(text.len, nextWordPieceEndIgnoringAnsi(text, text.len));

    inline for (.{ .{ nextWordPieceEnd, false }, .{ nextWordPieceEndIgnoringAnsi, true } }) |case| {
        const pieceEnd, const skip_ansi = case;
        var pos: usize = 0;
        while (pos < text.len) {
            const end = pieceEnd(text, pos);
            try std.testing.expect(end > pos and end <= text.len);
            try std.testing.expect(isValidUtf8Boundary(text, end));
            if (skip_ansi) {
                var j = pos;
                while (j < end) {
                    if (text[j] == 0x1b) {
                        const esc_end = ansiSequenceEnd(text, j);
                        try std.testing.expect(esc_end <= end);
                        j = if (esc_end > j) esc_end else j + 1;
                    } else {
                        j += 1;
                    }
                }
            }
            pos = end;
        }
    }
}

test "minimized RGI DAFSA matches original Unicode trie on every node and edge" {
    const Check = struct {
        fn walk(orig_idx: u32, dafsa_idx: u8) !void {
            const orig = unicode_data.rgi_trie_nodes[orig_idx];
            const min = rgi_data.nodes[dafsa_idx];
            try std.testing.expectEqual(orig.terminal, min.terminal);
            try std.testing.expectEqual(@as(usize, orig.edge_len), @as(usize, min.edge_len));
            for (0..orig.edge_len) |k| {
                const oe = unicode_data.rgi_trie_edges[orig.edge_start + k];
                const next_dafsa = findTrieChild(dafsa_idx, oe.codepoint) orelse return error.TestUnexpectedResult;
                try walk(oe.child, next_dafsa);
            }
        }
    };
    try Check.walk(0, rgi_data.root);
}

test "combining marks across scripts and Hangul jamo continuations take zero width" {
    // Decomposed kana voiced/semi-voiced marks and CJK tone marks carry East
    // Asian Width W in EastAsianWidth.txt, yet are Unicode Mn nonspacing marks.
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("か\u{3099}"));
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("は\u{309a}"));
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("中\u{302a}"));
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("中\u{302d}"));
    try std.testing.expectEqual(@as(usize, 10), visibleWidth("か\u{3099}き\u{3099}く\u{3099}け\u{3099}こ\u{3099}"));

    // Non-Latin Mn and Me combining marks take zero cells.
    try std.testing.expectEqual(@as(usize, 1), visibleWidth("ב\u{05b0}"));
    try std.testing.expectEqual(@as(usize, 1), visibleWidth("ب\u{064e}"));
    try std.testing.expectEqual(@as(usize, 1), visibleWidth("क\u{093c}"));
    try std.testing.expectEqual(@as(usize, 1), visibleWidth("ก\u{0e31}"));
    try std.testing.expectEqual(@as(usize, 1), visibleWidth("а\u{0488}"));

    // Hangul conjoining Jamo medial vowels and trailing consonants combine onto
    // the leading consonant without advancing columns.
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{1100}\u{1161}"));
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{1100}\u{1161}\u{11a8}"));

    // Soft hyphen stays one cell wide, matching terminal emulators.
    try std.testing.expectEqual(@as(usize, 3), visibleWidth("a\u{00ad}b"));
}

test "wide_ranges and combining_ranges are disjoint" {
    var codepoint: u21 = 0;
    while (codepoint <= 0x10ffff) : (codepoint += 1) {
        if (codepoint >= 0xd800 and codepoint <= 0xdfff) continue;
        if (isCombining(codepoint)) {
            errdefer std.debug.print("overlap U+{X:0>4}\n", .{codepoint});
            try std.testing.expect(!isInSourceRanges(codepoint, &unicode_data.wide_ranges));
        }
    }
}

test "format characters, Hangul Jamo Extended-B, and standalone skin-tone modifiers match terminal widths" {
    // Hangul Jamo Extended-B medial vowels (U+D7B0..U+D7C6) and trailing
    // consonants (U+D7CB..U+D7FB) combine with zero extra width, while the
    // unassigned gaps between them keep width 1 and do not join.
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{1100}\u{d7b0}"));
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{1100}\u{d7b0}\u{d7cb}"));
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{a960}\u{1161}\u{d7cb}"));
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{ac00}\u{d7cb}"));
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{ac00}\u{d7fb}"));
    try std.testing.expectEqual(@as(usize, 1), visibleWidth("\u{d7c7}"));
    try std.testing.expectEqual(@as(usize, 1), visibleWidth("\u{d7fc}"));
    try std.testing.expect(!joinsPrevious("\u{1100}\u{d7c7}", 3));
    try std.testing.expect(!joinsPrevious("\u{1100}\u{d7fc}", 3));

    // Every Unicode 17.0 Cf format codepoint except soft hyphen (U+00AD)
    // draws zero cells, matching tmux and macOS wcwidth.
    const zero_cf = [_]u21{
        0x0600,  0x0605,  0x061c,  0x06dd,  0x070f,  0x0890,  0x0891,  0x08e2,
        0x180e,  0x200b,  0x200f,  0x202a,  0x202e,  0x2060,  0x2064,  0x2066,
        0x206f,  0xfeff,  0xfff9,  0xfffb,  0x110bd, 0x110cd, 0x13430, 0x1343f,
        0x1bca0, 0x1bca3, 0x1d173, 0x1d17a, 0xe0001, 0xe0020, 0xe007f,
    };
    var buf: [16]u8 = undefined;
    for (zero_cf) |cp| {
        errdefer std.debug.print("Cf U+{X:0>4}\n", .{cp});
        const sample = try std.mem.print(&buf, "a{u}b", .{cp});
        try std.testing.expectEqual(@as(usize, 2), visibleWidth(sample));
    }
    // Unassigned codepoints beside Cf ranges keep width 1.
    try std.testing.expectEqual(@as(usize, 3), visibleWidth("a\u{2065}b"));
    try std.testing.expectEqual(@as(usize, 3), visibleWidth("a\u{e0002}b"));

    // Standalone emoji skin-tone modifiers draw as 2-cell swatches; RGI
    // modifier sequences still combine into one 2-cell unit.
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{1f3fb}"));
    try std.testing.expectEqual(@as(usize, 4), visibleWidth("\u{1f3fb}\u{1f3fc}"));
    try std.testing.expectEqual(@as(usize, 3), visibleWidth("a\u{1f3fb}"));
    try std.testing.expectEqual(@as(usize, 4), visibleWidth("\u{1f600}\u{1f3fb}"));
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\u{1f44d}\u{1f3fb}"));
    try std.testing.expect(!onlyZeroWidthCharacters("\u{1f3fb}\u{1f3fc}"));
    try std.testing.expect(!joinsPrevious("a\u{1f3fb}", 1));
    try std.testing.expect(joinsPrevious("\u{1f44d}\u{1f3fb}", 4));
}
