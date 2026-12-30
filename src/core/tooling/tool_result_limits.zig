const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const display_width = @import("../shared/display_width.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_result_cut_marker = @import("../shared/tool_result_cut_marker.zig");
const types = @import("../shared/types.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const Allocator = std.mem.Allocator;

pub const default_max_tool_result_bytes: usize = 64 * 1024;
pub const default_max_query_line_bytes: usize = 2000;
pub const line_clip_ellipsis = "...";
const unsized_tool_view_max_bytes: usize = 16 * 1024;
pub const min_configured_tool_result_bytes: usize = 1024;

/// Whether a tool's output size is chosen by the model (file reads, fetches),
/// comes from `shell`, or is produced by another external stream the model did
/// not size in advance (MCP).
const ToolOutputSizing = enum {
    model_sized,
    shell,
    unsized_external,
};

fn toolOutputSizing(tool_name: []const u8) ToolOutputSizing {
    if (std.mem.eql(u8, tool_name, "shell")) return .shell;
    if (types.isMcpToolName(tool_name)) return .unsized_external;
    return .model_sized;
}

pub fn effectiveInlineCap(max_tool_result_bytes: usize, sizing: ToolOutputSizing) usize {
    return switch (sizing) {
        .model_sized => max_tool_result_bytes,
        // Stay tied to the default cap so raising max_tool_result_bytes only widens .model_sized tools.
        .shell => @min(max_tool_result_bytes, default_max_tool_result_bytes),
        .unsized_external => @min(max_tool_result_bytes, unsized_tool_view_max_bytes),
    };
}

pub fn effectiveInlineCapForTool(tool_name: []const u8, max_tool_result_bytes: usize) usize {
    return effectiveInlineCap(max_tool_result_bytes, toolOutputSizing(tool_name));
}

const HeadTailSplit = struct {
    head_end: usize,
    tail_start: usize,
    omitted_bytes: usize,
};

pub fn decimalDigitCount(value: usize) usize {
    var n = value;
    var digits: usize = 1;
    while (n >= 10) : (digits += 1) n /= 10;
    return digits;
}

const ClippedLine = struct {
    start: usize,
    end: usize,
    clipped_head: bool,
    clipped_tail: bool,

    pub fn emittedBytes(self: ClippedLine) usize {
        return (if (self.clipped_head) line_clip_ellipsis.len else 0) +
            (self.end - self.start) +
            (if (self.clipped_tail) line_clip_ellipsis.len else 0);
    }

    pub fn slice(self: ClippedLine, line: []const u8) []const u8 {
        return line[self.start..self.end];
    }
};

fn validUtf8Step(text: []const u8, index: usize) ?usize {
    if (index >= text.len) return null;
    if (text[index] < 0x80) return 1;
    const seq_len = std.unicode.utf8ByteSequenceLength(text[index]) catch return null;
    if (index + seq_len > text.len) return null;
    _ = display_width.decodeUtf8Sequence(text[index .. index + seq_len]) catch return null;
    return seq_len;
}

/// Snaps `index` forward to the start of a valid UTF-8 sequence at or after
/// `index`, or `text.len` if only continuation or invalid bytes remain.
pub fn utf8ValidForwardBoundary(text: []const u8, index: usize) usize {
    var i = @min(index, text.len);
    while (i < text.len) : (i += 1) {
        if (validUtf8Step(text, i) != null) return i;
    }
    return text.len;
}

/// Snaps `index` backward so `text[0..result]` does not end with an incomplete
/// or invalid UTF-8 sequence, including when `index == text.len`.
pub fn utf8ValidBackwardBoundary(text: []const u8, index: usize) usize {
    var end = @min(index, text.len);
    while (end > 0) : (end -= 1) {
        if (text[end - 1] < 0x80) return end;
        const max_back = @min(end, 4);
        var seq_start = end - 1;
        while (end - seq_start < max_back and (text[seq_start] & 0b1100_0000) == 0b1000_0000) {
            seq_start -= 1;
        }
        if (display_width.decodeUtf8Sequence(text[seq_start..end])) |_| {
            return end;
        } else |_| {}
    }
    return 0;
}

/// Computes a UTF-8-safe window of `line` centered around `[match_start, match_start + match_len)`
/// so that the window plus any `"..."` head/tail markers fits within `max_bytes`.
pub fn clipLineAroundMatch(line: []const u8, match_start_raw: usize, match_len_raw: usize, max_bytes: usize) ClippedLine {
    const effective_len = utf8ValidBackwardBoundary(line, line.len);
    const effective = line[0..effective_len];
    if (effective.len <= max_bytes) {
        return .{ .start = 0, .end = effective.len, .clipped_head = false, .clipped_tail = false };
    }
    if (max_bytes == 0) {
        return .{ .start = 0, .end = 0, .clipped_head = false, .clipped_tail = false };
    }

    const match_start = @min(match_start_raw, effective.len);
    const match_end = @min(match_start +| match_len_raw, effective.len);
    const match_len = match_end - match_start;

    if (max_bytes >= line_clip_ellipsis.len) {
        const single_budget = max_bytes - line_clip_ellipsis.len;
        const half_extra = if (match_len <= single_budget) (single_budget - match_len) / 2 else 0;
        if (match_start == 0 or (match_len <= single_budget and match_start <= half_extra)) {
            const safe_end = utf8ValidBackwardBoundary(effective, single_budget);
            return .{ .start = 0, .end = safe_end, .clipped_head = false, .clipped_tail = safe_end < effective.len };
        }
        if (match_len <= single_budget and effective.len - match_end <= half_extra) {
            const safe_start = utf8ValidForwardBoundary(effective, effective.len -| single_budget);
            return .{ .start = safe_start, .end = effective.len, .clipped_head = safe_start > 0, .clipped_tail = false };
        }
    }

    if (max_bytes >= 2 * line_clip_ellipsis.len) {
        const double_budget = max_bytes - 2 * line_clip_ellipsis.len;
        var raw_start: usize = undefined;
        var raw_end: usize = undefined;
        if (match_len <= double_budget) {
            const before = (double_budget - match_len) / 2;
            raw_start = match_start -| before;
            raw_end = @min(effective.len, raw_start +| double_budget);
            if (raw_end == effective.len) raw_start = effective.len -| double_budget;
        } else {
            raw_start = match_start;
            raw_end = @min(effective.len, match_start +| double_budget);
        }
        const safe_start = utf8ValidForwardBoundary(effective, raw_start);
        const safe_end = @max(safe_start, utf8ValidBackwardBoundary(effective, raw_end));
        return .{ .start = safe_start, .end = safe_end, .clipped_head = safe_start > 0, .clipped_tail = safe_end < effective.len };
    }

    if (max_bytes >= line_clip_ellipsis.len) {
        const budget = max_bytes - line_clip_ellipsis.len;
        const safe_start = utf8ValidForwardBoundary(effective, match_start);
        const safe_end = @max(safe_start, utf8ValidBackwardBoundary(effective, @min(effective.len, match_start +| budget)));
        return .{ .start = safe_start, .end = safe_end, .clipped_head = true, .clipped_tail = false };
    }

    const safe_start = utf8ValidForwardBoundary(effective, match_start);
    const safe_end = @max(safe_start, utf8ValidBackwardBoundary(effective, @min(effective.len, match_start +| max_bytes)));
    return .{ .start = safe_start, .end = safe_end, .clipped_head = false, .clipped_tail = false };
}

fn jsonEncodedToken(slice: []const u8, buf: *[16]u8) ?[]const u8 {
    var fixed = std.Io.Writer.fixed(buf);
    text_utils.writeJsonString(&fixed, slice) catch return null;
    const out = fixed.buffered();
    if (out.len < 2) return null;
    return out[1 .. out.len - 1];
}

fn jsonEncodedStringLen(query: []const u8) usize {
    var len: usize = 2;
    var index: usize = 0;
    while (index < query.len) {
        const b = query[index];
        if (b >= 0x20 and b < 0x7f and b != '"' and b != '\\') {
            len +|= 1;
            index += 1;
            continue;
        }
        const step = validUtf8Step(query, index) orelse return std.math.maxInt(usize);
        var token_buf: [16]u8 = undefined;
        const token = jsonEncodedToken(query[index .. index + step], &token_buf) orelse return std.math.maxInt(usize);
        len +|= token.len;
        index += step;
    }
    return len;
}

/// Writes `query` as a JSON string fitting within `max_json_bytes` (including
/// quotes), truncating to a valid UTF-8 prefix plus `"..."` when it overflows.
pub fn writeBoundedQueryJson(writer: *std.Io.Writer, query: []const u8, max_json_bytes: usize) std.Io.Writer.Error!void {
    if (jsonEncodedStringLen(query) <= max_json_bytes) {
        return text_utils.writeJsonCompact(query, writer);
    }
    if (max_json_bytes < 2 + line_clip_ellipsis.len) {
        return writer.writeAll("\"\"");
    }
    const inner_budget = max_json_bytes - 2 - line_clip_ellipsis.len;
    try writer.writeByte('"');
    var written: usize = 0;
    var index: usize = 0;
    while (index < query.len) {
        const b = query[index];
        if (b >= 0x20 and b < 0x7f and b != '"' and b != '\\') {
            if (written + 1 > inner_budget) break;
            try writer.writeByte(b);
            written += 1;
            index += 1;
            continue;
        }
        const step = validUtf8Step(query, index) orelse break;
        var token_buf: [16]u8 = undefined;
        const token = jsonEncodedToken(query[index .. index + step], &token_buf) orelse break;
        if (written + token.len > inner_budget) break;
        try writer.writeAll(token);
        written += token.len;
        index += step;
    }
    try writer.writeAll(line_clip_ellipsis);
    try writer.writeByte('"');
}

/// Computes UTF-8-safe head and tail byte indices for cutting `text` to fit
/// `max_bytes` with an inserted middle marker of `marker_bytes`. Returns null
/// when `max_bytes <= marker_bytes`.
pub fn planHeadTailSplit(text: []const u8, max_bytes: usize, marker_bytes: usize) ?HeadTailSplit {
    if (max_bytes <= marker_bytes) return null;
    const avail = max_bytes - marker_bytes;
    const head_budget = avail - (avail / 2);
    const tail_budget = avail - head_budget;

    var head_end = @min(head_budget, text.len);
    while (head_end > 0 and (text[head_end] & 0xc0) == 0x80) head_end -= 1;

    var tail_start = text.len -| tail_budget;
    if (tail_start < head_end) tail_start = head_end;
    while (tail_start < text.len and (text[tail_start] & 0xc0) == 0x80) tail_start += 1;
    if (tail_start < head_end) tail_start = head_end;

    return .{
        .head_end = head_end,
        .tail_start = tail_start,
        .omitted_bytes = tail_start - head_end,
    };
}

/// Formats `text` as a UTF-8-safe head+tail preview with an omission marker,
/// bounded strictly by `max_bytes`. Caller owns the returned slice.
pub fn formatHeadTailOmission(alloc: Allocator, text: []const u8, max_bytes: usize) error{OutOfMemory}![]u8 {
    if (text.len <= max_bytes) return alloc.dupe(u8, text);
    const digits = decimalDigitCount(text.len);
    const marker_max_bytes = tool_result_cut_marker.omission_marker_start.len +
        digits + " of ".len + digits + tool_result_cut_marker.omission_marker_end.len;
    const split = planHeadTailSplit(text, max_bytes, marker_max_bytes) orelse
        return alloc.dupe(u8, text_utils.utf8PrefixByBytes(text, max_bytes));
    var marker_buf: [96]u8 = undefined;
    const marker = fmt_rt.bufPrint(
        &marker_buf,
        tool_result_cut_marker.omission_marker_format,
        .{ split.omitted_bytes, text.len },
    ) catch return alloc.dupe(u8, text_utils.utf8PrefixByBytes(text, max_bytes));
    return std.mem.concat(alloc, u8, &.{ text[0..split.head_end], marker, text[split.tail_start..] });
}

/// Like `prepareModelOutputWithTruncation`, but keeps both head and tail on
/// valid UTF-8 boundaries when cutting over `max_bytes`.
pub fn prepareModelOutputHeadTailWithTruncation(
    alloc: Allocator,
    tool_name: []const u8,
    raw: []const u8,
    max_bytes: usize,
) error{OutOfMemory}!PreparedModelOutput {
    var scratch_impl = std.heap.ArenaAllocator.init(alloc);
    defer scratch_impl.deinit();
    const scratch = scratch_impl.allocator();

    const sanitized = try text_utils.sanitizeModelText(scratch, raw);
    if (sanitized.len <= max_bytes) return .{
        .model_output = try alloc.dupe(u8, sanitized),
        .truncated = false,
    };
    const total_digits = decimalDigitCount(sanitized.len);
    const cap_digits = decimalDigitCount(max_bytes);
    const marker_max_bytes = tool_result_cut_marker.cut_marker_start.len +
        tool_name.len + ": omitted ".len + total_digits + " bytes; original ".len +
        total_digits + " bytes; cap is ".len + cap_digits +
        tool_result_cut_marker.cut_marker_end.len;

    const split = planHeadTailSplit(sanitized, max_bytes, marker_max_bytes) orelse {
        const marker = try scratch.print(
            tool_result_cut_marker.cut_marker_format,
            .{ tool_name, sanitized.len, max_bytes },
        );
        const capped = try truncateText(scratch, .{
            .text = sanitized,
            .max_bytes = max_bytes,
            .marker = marker,
            .trace_scope = "tool",
            .trace_label = tool_name,
        });
        return .{
            .model_output = try alloc.dupe(u8, capped),
            .truncated = true,
        };
    };

    debug_trace.logfDynamic(
        "tool",
        "model-facing tool result truncated label={s} original_bytes={d} cap_bytes={d}",
        .{ tool_name, sanitized.len, max_bytes },
    );
    const marker = try scratch.print(
        tool_result_cut_marker.head_tail_cut_marker_format,
        .{ tool_name, split.omitted_bytes, sanitized.len, max_bytes },
    );
    return .{
        .model_output = try std.mem.concat(alloc, u8, &.{
            sanitized[0..split.head_end],
            marker,
            sanitized[split.tail_start..],
        }),
        .truncated = true,
    };
}

pub fn resolveMaxToolResultBytes(setting: ?usize, default_value: usize) usize {
    return setting orelse default_value;
}

const PreparedModelOutput = struct {
    model_output: []u8,
    truncated: bool,
};

/// Returns an owned sanitized copy before any model cap.
pub fn prepareSanitizedOutput(
    alloc: Allocator,
    raw: []const u8,
) error{OutOfMemory}![]u8 {
    var scratch_impl = std.heap.ArenaAllocator.init(alloc);
    defer scratch_impl.deinit();
    const sanitized = try text_utils.sanitizeModelText(scratch_impl.allocator(), raw);
    return alloc.dupe(u8, sanitized);
}

pub fn prepareModelOutput(
    alloc: Allocator,
    tool_name: []const u8,
    raw: []const u8,
    max_bytes: usize,
) error{OutOfMemory}![]const u8 {
    return (try prepareModelOutputWithTruncation(
        alloc,
        tool_name,
        raw,
        max_bytes,
    )).model_output;
}

pub fn prepareModelOutputWithTruncation(
    alloc: Allocator,
    tool_name: []const u8,
    raw: []const u8,
    max_bytes: usize,
) error{OutOfMemory}!PreparedModelOutput {
    var scratch_impl = std.heap.ArenaAllocator.init(alloc);
    defer scratch_impl.deinit();
    const scratch = scratch_impl.allocator();

    const sanitized = try text_utils.sanitizeModelText(scratch, raw);
    // `alloc` is often the turn's arena, which keeps the scratch arena's
    // blocks until the turn ends, so text that fits builds no cut marker.
    if (sanitized.len <= max_bytes) return .{
        .model_output = try alloc.dupe(u8, sanitized),
        .truncated = false,
    };
    const capped = try truncateText(scratch, .{
        .text = sanitized,
        .max_bytes = max_bytes,
        .marker = try scratch.print(
            tool_result_cut_marker.cut_marker_format,
            .{ tool_name, sanitized.len, max_bytes },
        ),
        .trace_scope = "tool",
        .trace_label = tool_name,
    });
    return .{
        .model_output = try alloc.dupe(u8, capped),
        .truncated = true,
    };
}

pub fn modelProjectionPreservesText(
    request_scratch: Allocator,
    raw: []const u8,
) error{OutOfMemory}!bool {
    const sanitized = try text_utils.sanitizeModelText(request_scratch, raw);
    return std.mem.eql(u8, raw, sanitized);
}

test "a result that fits leaves only its copy in the caller's arena" {
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const raw = "a read_file result that fits under the cap";
    const prepared = try prepareModelOutputWithTruncation(turn.allocator(), "read_file", raw, default_max_tool_result_bytes);
    try std.testing.expectEqualStrings(raw, prepared.model_output);
    try std.testing.expect(!prepared.truncated);
    // A cut marker built in a nested arena would stay in the turn's arena too.
    try std.testing.expectEqual(raw.len, turn.requested_bytes);
}

test "effectiveInlineCapForTool gives shell 64 KiB while keeping MCP at 16 KiB" {
    try std.testing.expectEqual(@as(usize, 8 * 1024), effectiveInlineCapForTool("shell", 8 * 1024));
    try std.testing.expectEqual(@as(usize, 64 * 1024), effectiveInlineCapForTool("shell", 64 * 1024));
    try std.testing.expectEqual(@as(usize, 64 * 1024), effectiveInlineCapForTool("shell", 128 * 1024));
    try std.testing.expectEqual(@as(usize, 16 * 1024), effectiveInlineCapForTool("mcp_fixture_dump", 64 * 1024));
    try std.testing.expectEqual(@as(usize, 16 * 1024), effectiveInlineCapForTool("mcp_fixture_dump", 128 * 1024));
    try std.testing.expectEqual(@as(usize, 128 * 1024), effectiveInlineCapForTool("read_file", 128 * 1024));
}

test "effectiveInlineCapForTool keeps tool ordering and monotonicity across seeded caps" {
    var prng: std.Random.DefaultPrng = .init(0x7709_0001);
    const rand = prng.random();
    const boundaries = [_]usize{
        0,
        1,
        min_configured_tool_result_bytes - 1,
        min_configured_tool_result_bytes,
        16 * 1024 - 1,
        16 * 1024,
        16 * 1024 + 1,
        64 * 1024 - 1,
        64 * 1024,
        64 * 1024 + 1,
        128 * 1024,
        256 * 1024,
        1024 * 1024 * 1024,
        std.math.maxInt(usize),
    };
    const mcp_tools = [_][]const u8{ "mcp_a", "mcp__srv__op", "mcp_fixture_dump" };
    const sized_tools = [_][]const u8{ "read_file", "grep_files", "read_tool_result", "shell_extra" };

    var prev_shell: usize = 0;
    var prev_mcp: usize = 0;
    for (boundaries) |cap| {
        const sh = effectiveInlineCapForTool("shell", cap);
        const mcp = effectiveInlineCapForTool("mcp_fixture_dump", cap);
        try std.testing.expectEqual(@min(cap, default_max_tool_result_bytes), sh);
        try std.testing.expectEqual(@min(cap, unsized_tool_view_max_bytes), mcp);
        try std.testing.expect(sh <= default_max_tool_result_bytes);
        try std.testing.expect(mcp <= sh and sh <= cap);
        try std.testing.expect(sh >= prev_shell and mcp >= prev_mcp);
        prev_shell = sh;
        prev_mcp = mcp;
    }

    for (0..2048) |_| {
        const cap_a = rand.intRangeAtMost(usize, 0, 256 * 1024);
        const cap_b = rand.intRangeAtMost(usize, 0, 256 * 1024);
        const lo = @min(cap_a, cap_b);
        const hi = @max(cap_a, cap_b);

        const sh_lo = effectiveInlineCapForTool("shell", lo);
        const sh_hi = effectiveInlineCapForTool("shell", hi);
        try std.testing.expectEqual(@min(lo, default_max_tool_result_bytes), sh_lo);
        try std.testing.expectEqual(@min(hi, default_max_tool_result_bytes), sh_hi);
        try std.testing.expect(sh_lo <= sh_hi);
        try std.testing.expect(sh_hi <= default_max_tool_result_bytes);

        for (mcp_tools) |tool| {
            const m_lo = effectiveInlineCapForTool(tool, lo);
            const m_hi = effectiveInlineCapForTool(tool, hi);
            try std.testing.expectEqual(@min(lo, unsized_tool_view_max_bytes), m_lo);
            try std.testing.expect(m_lo <= m_hi);
            try std.testing.expect(m_lo <= sh_lo);
        }
        for (sized_tools) |tool| {
            try std.testing.expectEqual(lo, effectiveInlineCapForTool(tool, lo));
            try std.testing.expectEqual(hi, effectiveInlineCapForTool(tool, hi));
            try std.testing.expect(sh_hi <= effectiveInlineCapForTool(tool, hi));
        }
    }
}

test "model projection stability rejects non-utf8 identities" {
    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const invalid_utf8 = [_]u8{0xff};

    try std.testing.expect(try modelProjectionPreservesText(scratch, "mcp_datadog_list_incidents"));
    try std.testing.expect(!try modelProjectionPreservesText(scratch, &invalid_utf8));
}

pub const PreparedInlineResult = struct {
    model_output: []u8,
    memory: types.ToolResultMemory,
};

pub fn prepareInlineResult(
    alloc: Allocator,
    tool_name: []const u8,
    raw_output: []const u8,
    max_bytes: usize,
) error{OutOfMemory}!PreparedInlineResult {
    const prepared = try prepareModelOutputWithTruncation(
        alloc,
        tool_name,
        raw_output,
        max_bytes,
    );
    return .{
        .model_output = prepared.model_output,
        .memory = .{
            .output_handle = null,
            .preview = null,
            .output_bytes = raw_output.len,
            .stored_output_bytes = prepared.model_output.len,
            .truncated = prepared.truncated,
        },
    };
}

const TruncateOptions = struct {
    text: []const u8,
    max_bytes: usize,
    marker: []const u8,
    trace_scope: []const u8 = "tool",
    trace_label: []const u8 = "result",
};

/// What `truncateText` keeps of a text: all of it, or, when it is longer
/// than `max_bytes`, a start that ends on a UTF-8 boundary and leaves room
/// for the marker. Borrows `text`.
const TruncatedParts = struct {
    kept: []const u8,
    cut: bool,
};

fn truncatedParts(text: []const u8, max_bytes: usize, marker: []const u8) TruncatedParts {
    if (text.len <= max_bytes) return .{ .kept = text, .cut = false };
    const prefix_cap = if (max_bytes > marker.len) max_bytes - marker.len else 0;
    return .{ .kept = text[0..text_utils.utf8BackwardBoundary(text, prefix_cap)], .cut = true };
}

fn truncateText(arena: std.mem.Allocator, opts: TruncateOptions) ![]const u8 {
    const parts = truncatedParts(opts.text, opts.max_bytes, opts.marker);
    if (!parts.cut) return parts.kept;

    debug_trace.logfDynamic(
        opts.trace_scope,
        "model-facing tool result truncated label={s} original_bytes={d} cap_bytes={d}",
        .{ opts.trace_label, opts.text.len, opts.max_bytes },
    );

    if (parts.kept.len == 0) return try arena.dupe(u8, text_utils.utf8PrefixByBytes(opts.marker, opts.max_bytes));
    return try std.mem.concat(arena, u8, &.{ parts.kept, opts.marker });
}

test "prepareModelOutput preserves secret-shaped assignments verbatim" {
    const alloc = std.testing.allocator;
    const raw = "token=abcdefghijklmnopqrstuvwxyz";
    const output = try prepareModelOutput(alloc, "mcp__server__tool", raw, default_max_tool_result_bytes);
    defer alloc.free(@constCast(output));

    try std.testing.expectEqualStrings(raw, output);
}

test "prepareModelOutput preserves quoted sensitive assignments verbatim" {
    const alloc = std.testing.allocator;
    const raw = "API_KEY=\"secret-value-123456\"";
    const output = try prepareModelOutput(alloc, "run_command", raw, default_max_tool_result_bytes);
    defer alloc.free(@constCast(output));

    try std.testing.expectEqualStrings(raw, output);
}

test "prepareInlineResult preserves assignments without reclassifying lengths" {
    const alloc = std.testing.allocator;
    const raw = "AI_GATEWAY_KEY=abcdefghijklmnop";
    const prepared = try prepareInlineResult(
        alloc,
        "mcp__server__tool",
        raw,
        default_max_tool_result_bytes,
    );
    defer alloc.free(prepared.model_output);

    try std.testing.expectEqualStrings(raw, prepared.model_output);
    try std.testing.expect(!prepared.memory.truncated);
    try std.testing.expectEqual(raw.len, prepared.memory.output_bytes);
    try std.testing.expectEqual(raw.len, prepared.memory.stored_output_bytes);
}

test "prepareModelOutput caps chatty output with explicit marker" {
    const alloc = std.testing.allocator;
    var bytes: [256]u8 = @splat('x');
    const output = try prepareModelOutput(alloc, "grep_files", bytes[0..], 128);
    defer alloc.free(@constCast(output));

    try std.testing.expect(output.len <= 128);
    try std.testing.expect(std.mem.find(u8, output, "... [tool result truncated for grep_files: original 256 bytes; cap is 128 bytes]") != null);
    // The text ends with the marker, written from the words `tool_result_cut_marker` shares with the reader.
    const marker = tool_result_cut_marker.cut_marker_start ++ "grep_files: original 256 bytes; cap is 128" ++ tool_result_cut_marker.cut_marker_end;
    try std.testing.expect(std.mem.endsWith(u8, output, marker));
}

test "prepareModelOutput keeps complete codepoints at the cap" {
    const alloc = std.testing.allocator;
    const text = "x" ++ text_utils.repeat("\xc3\xa9", 300);
    for ([_]usize{ 128, 129 }) |cap| {
        const output = try prepareModelOutput(alloc, "grep_files", text, cap);
        defer alloc.free(@constCast(output));
        try std.testing.expect(output.len <= cap);
        const marker_start = std.mem.find(u8, output, "\n... [tool result truncated").?;
        const prefix = output[0..marker_start];
        try std.testing.expect(std.unicode.utf8ValidateSlice(prefix));
        try std.testing.expect(std.mem.endsWith(u8, prefix, "\xc3\xa9"));
    }
}

test "w11 clipLineAroundMatch centers matches and keeps valid UTF-8 boundaries" {
    // Short line passes through unchanged.
    const short = clipLineAroundMatch("hello world", 6, 5, 100);
    try std.testing.expectEqual(@as(usize, 0), short.start);
    try std.testing.expectEqual(@as(usize, 11), short.end);
    try std.testing.expect(!short.clipped_head and !short.clipped_tail);

    // Match at start: no leading ellipsis.
    const head_line = "NEEDLE" ++ text_utils.repeat("x", 100);
    const head = clipLineAroundMatch(head_line, 0, 6, 20);
    try std.testing.expectEqual(@as(usize, 0), head.start);
    try std.testing.expectEqual(@as(usize, 17), head.end);
    try std.testing.expect(!head.clipped_head and head.clipped_tail);
    try std.testing.expectEqual(@as(usize, 20), head.emittedBytes());

    // Match at end: no trailing ellipsis.
    const tail_line = text_utils.repeat("x", 100) ++ "NEEDLE";
    const tail = clipLineAroundMatch(tail_line, 100, 6, 20);
    try std.testing.expectEqual(@as(usize, 106), tail.end);
    try std.testing.expectEqual(@as(usize, 89), tail.start);
    try std.testing.expect(tail.clipped_head and !tail.clipped_tail);
    try std.testing.expectEqual(@as(usize, 20), tail.emittedBytes());

    // Match in middle: both ellipses and balanced context.
    const mid_line = text_utils.repeat("p", 500) ++ "NEEDLE" ++ text_utils.repeat("q", 500);
    const mid = clipLineAroundMatch(mid_line, 500, 6, 40);
    try std.testing.expect(mid.clipped_head and mid.clipped_tail);
    try std.testing.expect(mid.emittedBytes() <= 40);
    try std.testing.expect(std.mem.find(u8, mid.slice(mid_line), "ppppppNEEDLEqqqqqq") != null);

    // Multi-byte UTF-8 and trailing incomplete codepoint (index == len).
    const utf8_line = text_utils.repeat("\xf0\x9f\x98\x80", 20) ++ "HIT" ++ text_utils.repeat("\xc3\xa9", 20);
    for (0..48) |cap| {
        const c = clipLineAroundMatch(utf8_line, 80, 3, cap);
        try std.testing.expect(c.emittedBytes() <= cap);
        try std.testing.expect(std.unicode.utf8ValidateSlice(c.slice(utf8_line)));
        if (cap >= 9) try std.testing.expect(std.mem.find(u8, c.slice(utf8_line), "HIT") != null);
    }

    const truncated_tail = "abc\xe2\x98";
    try std.testing.expectEqual(@as(usize, 3), utf8ValidBackwardBoundary(truncated_tail, truncated_tail.len));
    const trimmed = clipLineAroundMatch(truncated_tail, 0, 1, 20);
    try std.testing.expectEqualStrings("abc", trimmed.slice(truncated_tail));
    try std.testing.expectEqual(@as(usize, 0), utf8ValidBackwardBoundary("\x80\xff\xc0\xaf", 4));
    try std.testing.expectEqual(@as(usize, 4), utf8ValidForwardBoundary("\x80\xff\xc0\xaf", 0));

    // Match longer than max_bytes still stays bounded.
    const long_match = "xx" ++ text_utils.repeat("M", 50) ++ "yy";
    const lm = clipLineAroundMatch(long_match, 2, 50, 16);
    try std.testing.expect(lm.emittedBytes() <= 16);
    try std.testing.expect(std.mem.startsWith(u8, lm.slice(long_match), "MMM"));

    // writeBoundedQueryJson emits valid bounded JSON with ellipsis when oversized.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeBoundedQueryJson(&out.writer, "ab\"cd\xf0\x9f\x98\x80ef", 12);
    try std.testing.expect(out.written().len <= 12);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "...\""));
    var parsed = try std.json.parseFromSlice([]const u8, std.testing.allocator, out.written(), .{});
    defer parsed.deinit();
}

const clip_line_around_match_buffer_bytes = 4096;

fn fuzzClipLineAroundMatch(_: void, smith: *std.testing.Smith) !void {
    var buffer: [clip_line_around_match_buffer_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    const raw_len_u32: u32 = @intCast(raw.len);
    const match_start: usize = smith.valueRangeAtMost(u32, 0, raw_len_u32 + 4);
    const match_len: usize = smith.valueRangeAtMost(u32, 0, raw_len_u32 + 4);
    const max_bytes: usize = smith.valueRangeAtMost(u32, 0, raw_len_u32 + 16);

    const clipped = clipLineAroundMatch(raw, match_start, match_len, max_bytes);
    try std.testing.expect(clipped.start <= clipped.end);
    try std.testing.expect(clipped.end <= raw.len);
    try std.testing.expect(clipped.emittedBytes() <= max_bytes);

    if (std.unicode.utf8ValidateSlice(raw)) {
        try std.testing.expect(std.unicode.utf8ValidateSlice(clipped.slice(raw)));
        if (raw.len <= max_bytes) {
            try std.testing.expectEqual(@as(usize, 0), clipped.start);
            try std.testing.expectEqual(raw.len, clipped.end);
            try std.testing.expect(!clipped.clipped_head and !clipped.clipped_tail);
        } else if (match_start <= raw.len and match_len <= raw.len - match_start and
            utf8ValidForwardBoundary(raw, match_start) == match_start and
            utf8ValidBackwardBoundary(raw, match_start + match_len) == match_start + match_len and
            max_bytes >= match_len + 2 * line_clip_ellipsis.len)
        {
            try std.testing.expect(clipped.start <= match_start);
            try std.testing.expect(clipped.end >= match_start + match_len);
        }
    }
}

test "clipLineAroundMatch stays bounded and preserves valid UTF-8 boundaries on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzClipLineAroundMatch, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "abc\xe2\x98",
            "prefix \xf0\x9f\x98\x80 NEEDLE \xc3\xa9 suffix",
            "\x80\xff\xc0\xaf",
        }) ++ @import("fuzz_corpus").clip_line_around_match.*),
    });
}

test "every saved input of the clip_line_around_match fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").clip_line_around_match, clip_line_around_match_buffer_bytes);
}
