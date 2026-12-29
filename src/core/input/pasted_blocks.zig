const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const text_utils = @import("../shared/text_utils.zig");
const Allocator = std.mem.Allocator;

/// Pasted text stays visible inline until it exceeds the threshold; oversized
/// blocks collapse to placeholders and expand again before submit.
pub const large_paste_char_threshold: usize = 1000;

/// A block of pasted text replaced in the input by a short
/// `[Pasted text #N, M lines]` placeholder. The containing list owns
/// `text` and releases it through `clearBlocks` or `deinitBlocks`.
pub const PastedBlock = struct {
    id: usize,
    text: []u8,
    line_count: usize,
    span: entity_spans.Span = .{ .raw_start = 0, .raw_end = 0 },
};

/// Releases every backing text allocation and the list allocation.
pub fn deinitBlocks(alloc: Allocator, blocks: *std.ArrayList(PastedBlock)) void {
    for (blocks.items) |block| alloc.free(block.text);
    blocks.deinit(alloc);
}

/// Releases every backing text allocation while retaining the list capacity.
pub fn clearBlocks(alloc: Allocator, blocks: *std.ArrayList(PastedBlock)) void {
    for (blocks.items) |block| alloc.free(block.text);
    blocks.clearRetainingCapacity();
}

pub fn countLines(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    var lines: usize = 1;
    for (bytes) |b| {
        if (b == '\n') lines += 1;
    }
    // A trailing newline shouldn't inflate the count.
    if (bytes[bytes.len - 1] == '\n' and lines > 1) lines -= 1;
    return lines;
}

fn countCodepoints(bytes: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const width = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        i += @min(width, bytes.len - i);
        count += 1;
    }
    return count;
}

pub fn shouldUsePlaceholder(bytes: []const u8) bool {
    return countCodepoints(bytes) > large_paste_char_threshold;
}

/// Write the placeholder that stands in for a pasted block inside the input.
/// Returns the slice of `buf` that was filled.
pub fn formatPlaceholder(buf: []u8, id: usize, line_count: usize) ![]const u8 {
    const noun = if (line_count == 1) "line" else "lines";
    return fmt_rt.bufPrint(buf, "[Pasted text #{d}, {d} {s}]", .{ id, line_count, noun });
}

/// Replace every registered pasted-text span with its matching block content.
/// If nothing matches, returns `text` and `owned=false` — callers must not free
/// the result in that case.
const ExpandResult = struct {
    text: []const u8,
    owned: bool,
};

pub fn expand(alloc: Allocator, text: []const u8, blocks: []const PastedBlock) !ExpandResult {
    if (blocks.len == 0) {
        return .{ .text = text, .owned = false };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    var expanded_any = false;
    while (i < text.len) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            try out.appendSlice(alloc, block.text);
            i = block.span.raw_end;
            expanded_any = true;
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }

    if (!expanded_any) {
        out.deinit(alloc);
        return .{ .text = text, .owned = false };
    }
    return .{ .text = try out.toOwnedSlice(alloc), .owned = true };
}

/// Whether `expand` would substitute at least one registered pasted-text span in `text`.
/// Allocates nothing and matches `expand(...).owned`.
pub fn hasRegisteredBlock(text: []const u8, blocks: []const PastedBlock) bool {
    if (blocks.len == 0) return false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (registeredBlockStartingAt(text, blocks, i) != null) return true;
    }
    return false;
}

/// Expanded text paired with the half-open byte ranges in `text` that came from
/// registered pasted blocks. Caller owns both slices (`deinit`).
const ExpandedWithRanges = struct {
    text: []u8,
    pastes: []entity_spans.ByteRange,

    pub fn deinit(self: ExpandedWithRanges, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.pastes);
    }
};

/// Expands every registered pasted-text placeholder in `text` and records the
/// resulting byte range of each expanded block in the returned text.
pub fn expandWithRanges(alloc: Allocator, text: []const u8, blocks: []const PastedBlock) !ExpandedWithRanges {
    if (blocks.len == 0) {
        return .{ .text = try alloc.dupe(u8, text), .pastes = &.{} };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pastes: std.ArrayList(entity_spans.ByteRange) = .empty;
    errdefer pastes.deinit(alloc);

    var i: usize = 0;
    while (i < text.len) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            const start = out.items.len;
            try out.appendSlice(alloc, block.text);
            const end = out.items.len;
            if (end > start) {
                try pastes.append(alloc, .{ .start = start, .end = end });
            }
            i = block.span.raw_end;
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }

    const owned_text = try out.toOwnedSlice(alloc);
    errdefer alloc.free(owned_text);
    const owned_pastes = try pastes.toOwnedSlice(alloc);
    return .{ .text = owned_text, .pastes = owned_pastes };
}

/// Composer-ready raw text with placeholders and the `PastedBlock`s backing
/// them, built from expanded text and saved paste ranges. Callers that transfer
/// the blocks into `registered_entities.State` clear `blocks` without freeing
/// each block's `text` before `deinit`.
const CollapsedRanges = struct {
    raw: std.ArrayList(u8) = .empty,
    blocks: std.ArrayList(PastedBlock) = .empty,
    next_id: usize,

    pub fn deinit(self: *CollapsedRanges, alloc: Allocator) void {
        self.raw.deinit(alloc);
        deinitBlocks(alloc, &self.blocks);
        self.raw = .empty;
        self.blocks = .empty;
    }
};

fn rangesValidForText(text: []const u8, pastes: []const entity_spans.ByteRange) bool {
    var cursor: usize = 0;
    for (pastes) |range| {
        if (range.start < cursor or range.start >= range.end or range.end > text.len) return false;
        cursor = range.end;
    }
    return true;
}

/// Replaces each valid, sorted, non-overlapping range in `pastes` with a
/// `[Pasted text #N, M lines]` placeholder and builds its `PastedBlock` with
/// spans offset by `base_raw_offset`. If any range is invalid, falls back to
/// plain `text` with no blocks.
pub noinline fn collapseRanges(
    alloc: Allocator,
    text: []const u8,
    pastes: []const entity_spans.ByteRange,
    base_raw_offset: usize,
    first_paste_id: usize,
) !CollapsedRanges {
    var collapsed: CollapsedRanges = .{ .next_id = first_paste_id };
    errdefer collapsed.deinit(alloc);
    if (pastes.len == 0 or !rangesValidForText(text, pastes)) {
        try collapsed.raw.appendSlice(alloc, text);
        return collapsed;
    }

    var cursor: usize = 0;
    for (pastes) |range| {
        try collapsed.raw.appendSlice(alloc, text[cursor..range.start]);
        const slice = text[range.start..range.end];
        const line_count = countLines(slice);
        var buf: [64]u8 = undefined;
        const placeholder = try formatPlaceholder(&buf, collapsed.next_id, line_count);
        const raw_start = std.math.add(usize, base_raw_offset, collapsed.raw.items.len) catch return error.Overflow;
        const raw_end = std.math.add(usize, raw_start, placeholder.len) catch return error.Overflow;
        const next_id = std.math.add(usize, collapsed.next_id, 1) catch return error.Overflow;
        const owned_slice = try alloc.dupe(u8, slice);
        errdefer alloc.free(owned_slice);
        try collapsed.blocks.ensureUnusedCapacity(alloc, 1);
        try collapsed.raw.appendSlice(alloc, placeholder);
        collapsed.blocks.appendAssumeCapacity(.{
            .id = collapsed.next_id,
            .text = owned_slice,
            .line_count = line_count,
            .span = .{ .raw_start = raw_start, .raw_end = raw_end },
        });
        collapsed.next_id = next_id;
        cursor = range.end;
    }
    try collapsed.raw.appendSlice(alloc, text[cursor..]);
    return collapsed;
}

/// Whether `text` with its registered pastes expanded, as `expand` gives
/// it, holds nothing but blanks (space, tab, CR, LF). It allocates nothing.
pub fn expandsToBlank(text: []const u8, blocks: []const PastedBlock) bool {
    const blank = " \t\r\n";
    var i: usize = 0;
    while (i < text.len) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            if (std.mem.trim(u8, block.text, blank).len > 0) return false;
            i = block.span.raw_end;
            continue;
        }
        if (std.mem.findScalar(u8, blank, text[i]) == null) return false;
        i += 1;
    }
    return true;
}

/// Expands registered paste spans fully contained in `[range_start, range_end)`.
/// The returned text contains only that range.
pub fn expandRange(
    alloc: Allocator,
    text: []const u8,
    blocks: []const PastedBlock,
    range_start: usize,
    range_end: usize,
) !ExpandResult {
    if (range_start > range_end or range_end > text.len) return error.InvalidPasteRange;
    if (blocks.len == 0) {
        return .{ .text = text[range_start..range_end], .owned = false };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var expanded_any = false;
    var i = range_start;
    while (i < range_end) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            if (block.span.raw_end <= range_end) {
                try out.appendSlice(alloc, block.text);
                i = block.span.raw_end;
                expanded_any = true;
                continue;
            }
        }
        try out.append(alloc, text[i]);
        i += 1;
    }

    if (!expanded_any) {
        out.deinit(alloc);
        return .{ .text = text[range_start..range_end], .owned = false };
    }
    return .{ .text = try out.toOwnedSlice(alloc), .owned = true };
}

/// Returns the byte length after registered paste placeholders are expanded.
/// Null means the requested range is invalid or its length overflowed.
pub fn expandedRangeLen(
    text: []const u8,
    blocks: []const PastedBlock,
    range_start: usize,
    range_end: usize,
) ?usize {
    if (range_start > range_end or range_end > text.len) return null;
    if (blocks.len == 0) return range_end - range_start;

    var expanded_len: usize = 0;
    var i = range_start;
    while (i < range_end) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            if (block.span.raw_end <= range_end) {
                expanded_len = std.math.add(
                    usize,
                    expanded_len,
                    block.text.len,
                ) catch return null;
                i = block.span.raw_end;
                continue;
            }
        }
        expanded_len = std.math.add(usize, expanded_len, 1) catch return null;
        i += 1;
    }
    return expanded_len;
}

pub fn expandedLen(text: []const u8, blocks: []const PastedBlock) ?usize {
    var expanded_len = text.len;
    for (blocks) |block| {
        if (!isRegisteredBlock(text, block)) continue;
        const placeholder_len = block.span.raw_end - block.span.raw_start;
        if (block.text.len >= placeholder_len) {
            expanded_len = std.math.add(
                usize,
                expanded_len,
                block.text.len - placeholder_len,
            ) catch return null;
        } else {
            expanded_len = std.math.sub(
                usize,
                expanded_len,
                placeholder_len - block.text.len,
            ) catch return null;
        }
    }
    return expanded_len;
}

fn registeredBlockStartingAt(text: []const u8, blocks: []const PastedBlock, raw_start: usize) ?PastedBlock {
    for (blocks) |block| {
        if (block.span.raw_start < raw_start) continue;
        if (block.span.raw_start > raw_start) return null;
        if (!isRegisteredBlock(text, block)) return null;
        return block;
    }
    return null;
}

fn isRegisteredBlock(text: []const u8, block: PastedBlock) bool {
    if (!block.span.isValid(text.len)) return false;
    var placeholder_buf: [64]u8 = undefined;
    const canonical = formatPlaceholder(
        &placeholder_buf,
        block.id,
        block.line_count,
    ) catch return false;
    return std.mem.eql(
        u8,
        text[block.span.raw_start..block.span.raw_end],
        canonical,
    );
}

pub fn registeredPlaceholderSpanStartingAt(
    text: []const u8,
    raw_start: usize,
    blocks: []const PastedBlock,
) ?PlaceholderSpan {
    const block = registeredBlockStartingAt(text, blocks, raw_start) orelse return null;
    return .{
        .start = block.span.raw_start,
        .end = block.span.raw_end,
        .id = block.id,
    };
}

const PlaceholderSpan = struct { start: usize, end: usize, id: usize };

/// Maps a byte offset in placeholder-bearing input into the expanded text.
/// Returns null when the offset lands inside a placeholder span.
pub fn projectOffsetThroughExpansion(
    raw_input: []const u8,
    pasted_blocks: []const PastedBlock,
    raw_offset: usize,
) ?usize {
    if (raw_offset > raw_input.len) return null;
    var input_offset: usize = 0;
    var output_offset: usize = 0;
    while (input_offset < raw_offset) {
        if (registeredBlockStartingAt(raw_input, pasted_blocks, input_offset)) |block| {
            if (raw_offset < block.span.raw_end) return null;
            output_offset = std.math.add(
                usize,
                output_offset,
                block.text.len,
            ) catch return null;
            input_offset = block.span.raw_end;
            continue;
        }
        input_offset += 1;
        output_offset = std.math.add(usize, output_offset, 1) catch return null;
    }
    return output_offset;
}

test "countLines counts lines with and without trailing newline" {
    try std.testing.expectEqual(@as(usize, 0), countLines(""));
    try std.testing.expectEqual(@as(usize, 1), countLines("foo"));
    try std.testing.expectEqual(@as(usize, 1), countLines("foo\n"));
    try std.testing.expectEqual(@as(usize, 2), countLines("foo\nbar"));
    try std.testing.expectEqual(@as(usize, 2), countLines("foo\nbar\n"));
    try std.testing.expectEqual(@as(usize, 3), countLines("a\nb\nc"));
}

test "formatPlaceholder singular and plural" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("[Pasted text #1, 1 line]", try formatPlaceholder(&buf, 1, 1));
    try std.testing.expectEqualStrings("[Pasted text #42, 17 lines]", try formatPlaceholder(&buf, 42, 17));
}

test "shouldUsePlaceholder matches large paste threshold" {
    try std.testing.expect(!shouldUsePlaceholder("hello"));
    try std.testing.expect(!shouldUsePlaceholder(text_utils.repeat("x", large_paste_char_threshold)));
    try std.testing.expect(shouldUsePlaceholder(text_utils.repeat("x", large_paste_char_threshold + 1)));
    try std.testing.expect(!shouldUsePlaceholder(text_utils.repeat("\xc3\xa9", large_paste_char_threshold)));
    try std.testing.expect(shouldUsePlaceholder(text_utils.repeat("\xc3\xa9", large_paste_char_threshold + 1)));
}

test "expand substitutes placeholder for real text" {
    const alloc = std.testing.allocator;
    var blocks: std.ArrayList(PastedBlock) = .empty;
    defer deinitBlocks(alloc, &blocks);
    const input = "prefix [Pasted text #1, 2 lines] suffix";
    const start = "prefix ".len;
    try blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "hello\nworld"),
        .line_count = 2,
        .span = .{
            .raw_start = start,
            .raw_end = start + "[Pasted text #1, 2 lines]".len,
        },
    });

    const result = try expand(alloc, input, blocks.items);
    defer if (result.owned) alloc.free(result.text);
    try std.testing.expectEqualStrings("prefix hello\nworld suffix", result.text);
    try std.testing.expect(result.owned);
}

test "expand with no placeholder returns original slice unowned" {
    const alloc = std.testing.allocator;
    var blocks: std.ArrayList(PastedBlock) = .empty;
    defer deinitBlocks(alloc, &blocks);

    const result = try expand(alloc, "nothing to replace", blocks.items);
    try std.testing.expect(!result.owned);
    try std.testing.expectEqualStrings("nothing to replace", result.text);
}

test "expand preserves unknown placeholder ids verbatim" {
    const alloc = std.testing.allocator;
    var blocks: std.ArrayList(PastedBlock) = .empty;
    defer deinitBlocks(alloc, &blocks);
    try blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "X"),
        .line_count = 1,
        .span = .{
            .raw_start = "before [Pasted text #9, 4 lines] ".len,
            .raw_end = "before [Pasted text #9, 4 lines] [Pasted text #1, 1 line]".len,
        },
    });

    const result = try expand(alloc, "before [Pasted text #9, 4 lines] [Pasted text #1, 1 line]", blocks.items);
    defer if (result.owned) alloc.free(result.text);
    try std.testing.expectEqualStrings("before [Pasted text #9, 4 lines] X", result.text);
}

test "expanded lengths count registered backing text without allocating" {
    const alloc = std.testing.allocator;
    const placeholder = "[Pasted text #1, 1 line]";
    const input = "ab" ++ placeholder ++ "cd";
    var blocks: std.ArrayList(PastedBlock) = .empty;
    defer deinitBlocks(alloc, &blocks);
    try blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "expanded"),
        .line_count = 1,
        .span = .{
            .raw_start = "ab".len,
            .raw_end = "ab".len + placeholder.len,
        },
    });

    try std.testing.expectEqual(
        @as(?usize, "abexpandedcd".len),
        expandedLen(input, blocks.items),
    );
    try std.testing.expectEqual(
        @as(?usize, "expanded".len),
        expandedRangeLen(
            input,
            blocks.items,
            "ab".len,
            "ab".len + placeholder.len,
        ),
    );
}

test "expand ignores typed lookalikes with a registered id" {
    const alloc = std.testing.allocator;
    const registered = "[Pasted text #1, 1 line]";
    const input = registered ++ " typed [Pasted text #1, 999 lines]";
    var blocks: std.ArrayList(PastedBlock) = .empty;
    defer deinitBlocks(alloc, &blocks);
    try blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "original"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = registered.len },
    });

    const result = try expand(alloc, input, blocks.items);
    defer if (result.owned) alloc.free(result.text);
    try std.testing.expectEqualStrings("original typed [Pasted text #1, 999 lines]", result.text);
}

test "expandsToBlank agrees with the text expand gives" {
    const alloc = std.testing.allocator;
    const first = "[Pasted text #1, 2 lines]";
    const second = "[Pasted text #2, 1 line]";
    var blocks: std.ArrayList(PastedBlock) = .empty;
    defer deinitBlocks(alloc, &blocks);
    try blocks.append(alloc, .{ .id = 1, .text = try alloc.dupe(u8, " \n\t"), .line_count = 2, .span = .{ .raw_start = 1, .raw_end = 1 + first.len } });
    try blocks.append(alloc, .{ .id = 2, .text = try alloc.dupe(u8, "x"), .line_count = 1, .span = .{ .raw_start = 2 + first.len, .raw_end = 2 + first.len + second.len } });

    const cases = [_][]const u8{
        "",
        " \t\r\n",
        " " ++ first ++ " ",
        " " ++ first ++ " " ++ second,
        "a",
        // A typed lookalike is text, not a paste.
        " [Pasted text #1, 9 lines]",
    };
    for (cases) |text| {
        const result = try expand(alloc, text, blocks.items);
        defer if (result.owned) alloc.free(result.text);
        const blank = std.mem.trim(u8, result.text, " \t\r\n").len == 0;
        try std.testing.expectEqual(blank, expandsToBlank(text, blocks.items));
    }
    try std.testing.expect(expandsToBlank(" " ++ first ++ " ", blocks.items));
    try std.testing.expect(!expandsToBlank(" " ++ first ++ " " ++ second, blocks.items));
}

test "expandWithRanges and collapseRanges round-trip multiple pasted blocks with offset" {
    const alloc = std.testing.allocator;
    const p1 = "[Pasted text #1, 2 lines]";
    const p2 = "[Pasted text #2, 1 line]";
    const raw = "pre " ++ p1 ++ " mid " ++ p2 ++ " post";
    var blocks: std.ArrayList(PastedBlock) = .empty;
    defer deinitBlocks(alloc, &blocks);
    try blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "alpha\nbeta"),
        .line_count = 2,
        .span = .{ .raw_start = "pre ".len, .raw_end = "pre ".len + p1.len },
    });
    const p2_start = ("pre " ++ p1 ++ " mid ").len;
    try blocks.append(alloc, .{
        .id = 2,
        .text = try alloc.dupe(u8, "gamma"),
        .line_count = 1,
        .span = .{ .raw_start = p2_start, .raw_end = p2_start + p2.len },
    });

    const expanded = try expandWithRanges(alloc, raw, blocks.items);
    defer expanded.deinit(alloc);
    try std.testing.expectEqualStrings("pre alpha\nbeta mid gamma post", expanded.text);
    try std.testing.expectEqualSlices(entity_spans.ByteRange, &.{
        .{ .start = 4, .end = 14 },
        .{ .start = 19, .end = 24 },
    }, expanded.pastes);

    var collapsed = try collapseRanges(alloc, expanded.text, expanded.pastes, 10, 4);
    defer collapsed.deinit(alloc);
    try std.testing.expectEqualStrings("pre [Pasted text #4, 2 lines] mid [Pasted text #5, 1 line] post", collapsed.raw.items);
    try std.testing.expectEqual(@as(usize, 6), collapsed.next_id);
    try std.testing.expectEqual(@as(usize, 2), collapsed.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 4), collapsed.blocks.items[0].id);
    try std.testing.expectEqualStrings("alpha\nbeta", collapsed.blocks.items[0].text);
    try std.testing.expectEqual(entity_spans.Span{ .raw_start = 14, .raw_end = 14 + "[Pasted text #4, 2 lines]".len }, collapsed.blocks.items[0].span);
    try std.testing.expectEqual(@as(usize, 5), collapsed.blocks.items[1].id);
    try std.testing.expectEqualStrings("gamma", collapsed.blocks.items[1].text);
}

test "collapseRanges falls back to plain text on invalid ranges" {
    const alloc = std.testing.allocator;
    const text = "hello world";
    const bad_cases = [_][]const entity_spans.ByteRange{
        &.{.{ .start = 5, .end = 5 }},
        &.{.{ .start = 6, .end = 3 }},
        &.{.{ .start = 0, .end = 12 }},
        &.{ .{ .start = 0, .end = 5 }, .{ .start = 4, .end = 8 } },
    };
    for (bad_cases) |ranges| {
        var collapsed = try collapseRanges(alloc, text, ranges, 0, 1);
        defer collapsed.deinit(alloc);
        try std.testing.expectEqualStrings(text, collapsed.raw.items);
        try std.testing.expectEqual(@as(usize, 0), collapsed.blocks.items.len);
        try std.testing.expectEqual(@as(usize, 1), collapsed.next_id);
    }
}

test "hasRegisteredBlock matches expand owned without allocating" {
    const alloc = std.testing.allocator;
    const p1 = "[Pasted text #1, 1 line]";
    const p2 = "[Pasted text #2, 3 lines]";
    const raw = "prefix " ++ p1 ++ " mid " ++ p2;
    const p1_start = "prefix ".len;
    const p2_start = p1_start + p1.len + " mid ".len;

    try std.testing.expect(!hasRegisteredBlock(raw, &.{}));
    try std.testing.expect(!hasRegisteredBlock("", &.{}));

    const valid = [_]PastedBlock{
        .{ .id = 1, .text = @constCast("a"), .line_count = 1, .span = .{ .raw_start = p1_start, .raw_end = p1_start + p1.len } },
        .{ .id = 2, .text = @constCast("b\nc\nd"), .line_count = 3, .span = .{ .raw_start = p2_start, .raw_end = p2_start + p2.len } },
    };
    const stale_then_valid = [_]PastedBlock{
        .{ .id = 1, .text = @constCast("a"), .line_count = 2, .span = .{ .raw_start = p1_start, .raw_end = p1_start + p1.len } },
        .{ .id = 2, .text = @constCast("b"), .line_count = 3, .span = .{ .raw_start = p2_start, .raw_end = p2_start + p2.len } },
    };
    const unsorted_with_stale = [_]PastedBlock{
        .{ .id = 9, .text = @constCast("x"), .line_count = 1, .span = .{ .raw_start = 999, .raw_end = 1005 } },
        .{ .id = 2, .text = @constCast("b"), .line_count = 3, .span = .{ .raw_start = p2_start, .raw_end = p2_start + p2.len } },
    };
    const stale_only = [_]PastedBlock{
        .{ .id = 1, .text = @constCast("a"), .line_count = 1, .span = .{ .raw_start = p1_start, .raw_end = p1_start + p1.len - 1 } },
        .{ .id = 1, .text = @constCast("a"), .line_count = 2, .span = .{ .raw_start = p1_start, .raw_end = p1_start + p1.len } },
        .{ .id = 3, .text = @constCast("a"), .line_count = 1, .span = .{ .raw_start = p1_start, .raw_end = p1_start + p1.len } },
    };
    const cases = [_]struct { text: []const u8, blocks: []const PastedBlock, expected: bool }{
        .{ .text = raw, .blocks = &.{}, .expected = false },
        .{ .text = raw, .blocks = &valid, .expected = true },
        .{ .text = raw, .blocks = &stale_then_valid, .expected = true },
        .{ .text = raw, .blocks = &unsorted_with_stale, .expected = false },
        .{ .text = raw, .blocks = &stale_only, .expected = false },
        .{ .text = "prefix [Pasted text #1, 1 line", .blocks = &valid, .expected = false },
    };
    for (cases) |case| {
        const expanded = try expand(alloc, case.text, case.blocks);
        defer if (expanded.owned) alloc.free(expanded.text);
        try std.testing.expectEqual(case.expected, expanded.owned);
        try std.testing.expectEqual(expanded.owned, hasRegisteredBlock(case.text, case.blocks));
    }
}
