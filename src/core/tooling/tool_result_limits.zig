const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_result_cut_marker = @import("../shared/tool_result_cut_marker.zig");
const types = @import("../shared/types.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const Allocator = std.mem.Allocator;

pub const default_max_tool_result_bytes: usize = 64 * 1024;
pub const unsized_tool_view_max_bytes: usize = 16 * 1024;
pub const min_configured_tool_result_bytes: usize = 1024;

pub const ToolOutputSizing = enum {
    /// Tools whose output size the model chose or requested directly (`read_file`,
    /// `web_fetch`, `read_tool_result`, etc.): shown whole up to `max_tool_result_bytes`.
    model_sized,
    /// Tools whose output size the model did not choose in advance (`shell` snapshots
    /// and direct MCP tool calls): bounded to `unsized_tool_view_max_bytes` of
    /// head+tail with a handle when stored.
    unsized_external,
};

pub fn toolOutputSizing(tool_name: []const u8) ToolOutputSizing {
    if (std.mem.eql(u8, tool_name, "shell") or types.isMcpToolName(tool_name)) {
        return .unsized_external;
    }
    return .model_sized;
}

pub fn effectiveInlineCap(max_tool_result_bytes: usize, sizing: ToolOutputSizing) usize {
    return switch (sizing) {
        .model_sized => max_tool_result_bytes,
        .unsized_external => @min(max_tool_result_bytes, unsized_tool_view_max_bytes),
    };
}

pub fn effectiveInlineCapForTool(tool_name: []const u8, max_tool_result_bytes: usize) usize {
    return effectiveInlineCap(max_tool_result_bytes, toolOutputSizing(tool_name));
}

pub fn resolveMaxToolResultBytes(setting: ?usize, default_value: usize) usize {
    return setting orelse default_value;
}

pub const PreparedModelOutput = struct {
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

/// Sanitizes `raw` and, when it exceeds `max_bytes`, keeps head + tail with a
/// middle truncation marker naming the omitted and total byte counts.
/// The caller owns `model_output`.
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

pub fn decimalDigitCount(value: usize) usize {
    var count: usize = 1;
    var remaining = value;
    while (remaining >= 10) : (remaining /= 10) {
        count += 1;
    }
    return count;
}

pub const HeadTailSplit = struct {
    head_end: usize,
    tail_start: usize,
    omitted_bytes: usize,
};

/// Splits `text` into rune-safe head and tail slices leaving room for a middle
/// marker of at most `marker_max_bytes` bytes. Returns null when `max_bytes`
/// cannot fit the marker alongside any content.
pub fn planHeadTailSplit(text: []const u8, max_bytes: usize, marker_max_bytes: usize) ?HeadTailSplit {
    if (text.len <= max_bytes or max_bytes <= marker_max_bytes) return null;
    const retained_bytes = max_bytes - marker_max_bytes;
    const head_bytes = (retained_bytes + 1) / 2;
    const tail_bytes = retained_bytes - head_bytes;
    const head_end = text_utils.utf8BackwardBoundary(text, head_bytes);
    const tail_start = text_utils.utf8ForwardBoundary(text, text.len - tail_bytes);
    return .{
        .head_end = head_end,
        .tail_start = tail_start,
        .omitted_bytes = tail_start - head_end,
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

pub const TruncateOptions = struct {
    text: []const u8,
    max_bytes: usize,
    marker: []const u8,
    trace_scope: []const u8 = "tool",
    trace_label: []const u8 = "result",
};

/// What `truncateText` keeps of a text: all of it, or, when it is longer
/// than `max_bytes`, a start that ends on a UTF-8 boundary and leaves room
/// for the marker. Borrows `text`.
pub const TruncatedParts = struct {
    kept: []const u8,
    cut: bool,
};

pub fn truncatedParts(text: []const u8, max_bytes: usize, marker: []const u8) TruncatedParts {
    if (text.len <= max_bytes) return .{ .kept = text, .cut = false };
    const prefix_cap = if (max_bytes > marker.len) max_bytes - marker.len else 0;
    return .{ .kept = text[0..text_utils.utf8BackwardBoundary(text, prefix_cap)], .cut = true };
}

pub fn truncateText(arena: std.mem.Allocator, opts: TruncateOptions) ![]const u8 {
    const parts = truncatedParts(opts.text, opts.max_bytes, opts.marker);
    if (!parts.cut) return parts.kept;

    debug_trace.logfDynamic(
        opts.trace_scope,
        "model-facing tool result truncated label={s} original_bytes={d} cap_bytes={d}",
        .{ opts.trace_label, opts.text.len, opts.max_bytes },
    );

    if (parts.kept.len == 0) return try arena.dupe(u8, opts.marker);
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

test "prepareModelOutputHeadTailWithTruncation keeps head, tail, and valid utf8 within cap" {
    const alloc = std.testing.allocator;
    const text = "HEAD_" ++ text_utils.repeat("\xc3\xa9", 1000) ++ "_TAIL";
    for ([_]usize{ 512, 513, 1024, 1025 }) |cap| {
        const prepared = try prepareModelOutputHeadTailWithTruncation(alloc, "read_file", text, cap);
        defer alloc.free(prepared.model_output);
        try std.testing.expect(prepared.truncated);
        try std.testing.expect(prepared.model_output.len <= cap);
        try std.testing.expect(std.unicode.utf8ValidateSlice(prepared.model_output));
        try std.testing.expect(std.mem.startsWith(u8, prepared.model_output, "HEAD_\xc3\xa9"));
        try std.testing.expect(std.mem.endsWith(u8, prepared.model_output, "\xc3\xa9_TAIL"));
        try std.testing.expect(std.mem.find(u8, prepared.model_output, "omitted ") != null);
    }
}
