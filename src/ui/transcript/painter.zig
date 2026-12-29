// Host contract:
// - fields: shadow_vt, layout, viewport_top_row, owned_top_row,
//   pending_scroll_compact, min_visible_viewport_rows,
//   viewport_clear_pending, replaceable_row,
//   last_paint_bottom_reserved_rows, last_visible_transcript_*,
//   last_viewport_selection, paint_trace, has_painted_transcript,
//   footer_viewport, full_transcript
// - notebook fields (`self.notebook.*`): transcript, entries,
//   replaceable_last_line, replaceable_start, last_rendered_cols
// - methods: ensurePaintReservation, beginPaint, endPaint,
//   resetCursorTracking, advanceCursor,
//   footerTopRowForExtra

const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const types = @import("../../core/shared/types.zig");
const render_engine = @import("../render_engine.zig");
const source_preparation = @import("source_preparation.zig");
const transcript_release = @import("../../core/output/transcript_release.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const io_mod = @import("../../core/shared/io.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const frame_surface = render_engine.frame_surface;
const paint_plan = render_engine.paint_plan;
const transcript_blocks = render_engine.transcript_blocks;
const viewport_selection = render_engine.viewport_selection;

const HardLineStarts = viewport_selection.HardLineStarts;
const LineRef = viewport_selection.LineRef;
const TranscriptBuffer = viewport_selection.TranscriptBuffer;
const TranscriptRef = viewport_selection.TranscriptRef;
const VisibleTranscriptLine = viewport_selection.VisibleTranscriptLine;
const VisibleTranscriptBatch = viewport_selection.VisibleTranscriptBatch;
const ViewportSelection = viewport_selection.ViewportSelection;
const buildHardLineStarts = viewport_selection.buildHardLineStarts;
const hardLineRefAt = viewport_selection.hardLineRefAt;
const selectedSourceLineIndex = viewport_selection.selectedSourceLineIndex;
const visibleFromTranscript = viewport_selection.visibleFromTranscript;
const buildViewportSelection = viewport_selection.buildViewportSelection;
const isVisuallyBlankLine = transcript_blocks.isVisuallyBlankLine;
const nextCursorColForLine = transcript_blocks.nextCursorColForLine;
const skipVisualRowsInLine = transcript_blocks.skipVisualRowsInLine;
const visualRowsForLine = transcript_blocks.visualRowsForLine;

const blank_transcript_row_bytes = "\x1b[2K";

const ResizeHistoryPolicy = enum {
    apply,
    skip,
};

const RenderedTranscriptRow = struct {
    row: u16,
    line_index: usize,
    bytes: []const u8,
    rows_painted: u16,
    partial_skip_rows: u16,
};

const RenderedTranscriptRows = struct {
    rows: std.ArrayList(RenderedTranscriptRow) = .empty,
    owned_bytes: std.ArrayList([]u8) = .empty,
    last_visible_line: []const u8 = "",
    last_visible_row: u16 = 0,
    last_visible_row_blank: bool = false,
    last_line_is_folded: bool = false,
    replaceable_start_row: u16 = 0,
    replaceable_line_index: usize = 0,
    painted_rows: u16 = 0,

    fn deinit(self: *RenderedTranscriptRows, alloc: Allocator) void {
        for (self.owned_bytes.items) |bytes| alloc.free(bytes);
        self.owned_bytes.deinit(alloc);
        self.rows.deinit(alloc);
    }

    fn rememberOwnedBytes(self: *RenderedTranscriptRows, alloc: Allocator, bytes: []u8) ![]const u8 {
        errdefer alloc.free(bytes);
        try self.owned_bytes.append(alloc, bytes);
        return bytes;
    }
};

fn applyRenderedRowsToSelection(selection: *ViewportSelection, rendered_rows: *const RenderedTranscriptRows) void {
    selection.last_visible_row = rendered_rows.last_visible_row;
    selection.last_visible_row_blank = rendered_rows.last_visible_row_blank;
    selection.replaceable_start_row = rendered_rows.replaceable_start_row;
    if (rendered_rows.last_visible_row > 0) {
        selection.bottom_row = rendered_rows.last_visible_row;
    }
}

const ViewportCursorResult = struct {
    cursor_row: u16,
    cursor_col: u16,
    replaceable_row: u16,
    /// The view's last row is ended: its line ends with a line feed, or it
    /// is folded. A reset replay ends that line (`prepareResetReplayDocumentWithSkip`).
    last_row_ended: bool = false,
    /// The last row is ended, but the cursor stays at the end of its text,
    /// because the row is the area's last: the line end is still owed, so an
    /// append from the cursor writes it first.
    line_end_owed: bool = false,
};

const TranscriptPreparationSource = source_preparation.TranscriptPreparationSource;

const MeasuredHistoryEndpoint = struct {
    span_start_flow_offset: usize,
    flow_offset: usize,
    hard_row_cols: u16,
};

pub const MeasuredHistoryOrigin = struct {
    source_cols: u16,
    source_visual_offset: u32,
    endpoint: ?MeasuredHistoryEndpoint = null,
};

pub const MeasuredHistoryOriginProjection = struct {
    origin: MeasuredHistoryOrigin,
    current_cols: u16,
};

const MeasuredResizeTargetProvenance = enum {
    none,
    stable,
    recovering,
};

fn renderTranscriptRows(
    self: anytype,
    alloc: Allocator,
    batch: VisibleTranscriptBatch,
    line_visual_rows: []const u16,
    total_lines: usize,
    start_line: usize,
    partial_skip_rows: u16,
    top_row: u16,
    bottom_row: u16,
    max_visual_rows: ?u16,
    projection_resume_bytes: []const u8,
    projection_start_flow_offset: ?usize,
) !RenderedTranscriptRows {
    var rendered: RenderedTranscriptRows = .{
        .replaceable_start_row = top_row,
        .replaceable_line_index = total_lines,
    };
    errdefer rendered.deinit(alloc);

    var current_row: u32 = top_row;
    var line_index: usize = start_line;
    var remaining_visual_rows = max_visual_rows;
    if (remaining_visual_rows == null and projection_start_flow_offset != null) {
        remaining_visual_rows = bottom_row - top_row + 1;
    }
    while (line_index < total_lines and
        current_row <= @as(u32, bottom_row) and
        (remaining_visual_rows == null or remaining_visual_rows.? > 0)) : (line_index += 1)
    {
        const vis = batch.lines[line_index];
        const is_partial_tail = line_index == start_line and partial_skip_rows > 0;
        const line_rows = line_visual_rows[line_index];
        std.debug.assert(!is_partial_tail or partial_skip_rows < line_rows);
        const exact_tail = if (line_index == start_line) switch (vis) {
            .transcript => |line| projectionTailFromFlowOffset(
                batch,
                line.ref.ref,
                projection_start_flow_offset,
            ),
        } else null;
        const available_rows: u16 = if (exact_tail) |tail|
            visualRowsForLine(tail, self.layout.cols)
        else if (is_partial_tail)
            line_rows - partial_skip_rows
        else
            line_rows;
        const rows_painted = if (remaining_visual_rows) |remaining|
            @min(available_rows, remaining)
        else
            available_rows;
        const projection_truncates_line = rows_painted < available_rows;
        const paint_row: u16 = @intCast(current_row);

        switch (vis) {
            .transcript => |line| {
                const text = batch.resolve(vis);
                const tail = exact_tail orelse
                    transcriptRowBytes(self, text, is_partial_tail, partial_skip_rows);
                const visible_bytes = if (projection_truncates_line)
                    tail[0..skipVisualRowsInLine(tail, self.layout.cols, rows_painted)]
                else
                    tail;
                const paint_bytes = if (visible_bytes.len == 0)
                    blank_transcript_row_bytes
                else if (isVisuallyBlankLine(visible_bytes)) blk: {
                    const materialized = try std.mem.concat(
                        alloc,
                        u8,
                        &.{ visible_bytes, blank_transcript_row_bytes },
                    );
                    break :blk try rendered.rememberOwnedBytes(alloc, materialized);
                } else visible_bytes;
                var emitted_bytes = paint_bytes;
                if (line_index == start_line and projection_resume_bytes.len > 0) {
                    const resumed = try alloc.alloc(
                        u8,
                        projection_resume_bytes.len + paint_bytes.len,
                    );
                    @memcpy(resumed[0..projection_resume_bytes.len], projection_resume_bytes);
                    @memcpy(resumed[projection_resume_bytes.len..], paint_bytes);
                    emitted_bytes = try rendered.rememberOwnedBytes(alloc, resumed);
                }
                const cursor_line = if (projection_truncates_line or exact_tail != null)
                    visible_bytes
                else
                    text;
                const blank = isVisuallyBlankLine(if (exact_tail != null)
                    cursor_line
                else
                    text);
                logRenderedTranscriptRow(paint_row, rows_painted, line_index, "transcript", if (is_partial_tail) partial_skip_rows else 0, text);
                try rendered.rows.append(alloc, .{
                    .row = paint_row,
                    .line_index = line_index,
                    .bytes = emitted_bytes,
                    .rows_painted = rows_painted,
                    .partial_skip_rows = if (is_partial_tail) partial_skip_rows else 0,
                });
                if (self.notebook.replaceable_last_line and line.ref.ref.start <= self.notebook.replaceable_start) {
                    rendered.replaceable_line_index = line_index;
                }
                rendered.last_visible_line = cursor_line;
                rendered.last_line_is_folded = false;
                rendered.last_visible_row_blank = blank;
            },
        }

        if (line_index == rendered.replaceable_line_index) {
            rendered.replaceable_start_row = paint_row;
        }
        rendered.last_visible_row = @intCast(
            current_row + @as(u32, rows_painted) - 1,
        );
        rendered.painted_rows += rows_painted;
        current_row += @as(u32, rows_painted);
        if (remaining_visual_rows) |*remaining| remaining.* -= rows_painted;
    }

    return rendered;
}

fn projectionTailFromFlowOffset(
    batch: VisibleTranscriptBatch,
    line: LineRef,
    flow_offset: ?usize,
) ?[]const u8 {
    const offset = flow_offset orelse return null;
    const start: usize = line.start;
    const end = start + @as(usize, line.len);
    if (offset < start or offset > end) return null;
    return batch.transcript.bytes[offset..end];
}

fn transcriptRowBytes(self: anytype, text: []const u8, is_partial_tail: bool, partial_skip_rows: u16) []const u8 {
    if (!is_partial_tail or text.len == 0) return text;

    const offset = skipVisualRowsInLine(text, self.layout.cols, partial_skip_rows);
    const tail_bytes: usize = if (offset < text.len) text.len - offset else 0;
    debug_trace.logf(
        "transcript.sgr_drop_partial_tail",
        "active sgr before skip offset not walked, rows_skipped={d} cols={d} tail_bytes={d}",
        .{ partial_skip_rows, self.layout.cols, tail_bytes },
    );
    return if (offset < text.len) text[offset..] else "";
}

fn logRenderedTranscriptRow(row: u16, rows_painted: u16, line_index: usize, kind_name: []const u8, partial_skip_rows: u16, text: []const u8) void {
    debug_trace.logf(
        "paint.rows",
        "transcript_line row={d} rows={d} line_index={d} kind={s} partial_skip={d} bytes={d} hash={x}",
        .{
            row,
            rows_painted,
            line_index,
            kind_name,
            partial_skip_rows,
            text.len,
            std.hash.Wyhash.hash(0, text),
        },
    );
}

fn calculateViewportCursor(
    layout: types.Layout,
    bottom_row: u16,
    total_lines: usize,
    start_line: usize,
    repl_line_idx: usize,
    replaceable_start_row: u16,
    last_visible_line: []const u8,
    last_visible_row: u16,
    last_line_is_folded: bool,
    top_row: u16,
    transcript_ends_with_newline: bool,
    replaceable_last_line: bool,
    current_replaceable_row: u16,
) ViewportCursorResult {
    _ = bottom_row;
    var cursor_row = top_row;
    var cursor_col: u16 = 1;
    var replaceable_row = current_replaceable_row;
    if (total_lines == 0) return .{ .cursor_row = cursor_row, .cursor_col = cursor_col, .replaceable_row = replaceable_row };

    const last_row_ended = last_line_is_folded or transcript_ends_with_newline;
    const line_end_owed = last_row_ended and last_visible_row >= layout.content_bottom;
    if (last_row_ended and !line_end_owed) {
        cursor_row = last_visible_row + 1;
        cursor_col = 1;
    } else {
        cursor_row = last_visible_row;
        cursor_col = nextCursorColForLine(last_visible_line, layout.cols);
    }
    if (cursor_row < 1) cursor_row = 1;
    if (cursor_col < 1) cursor_col = 1;
    if (replaceable_last_line) {
        replaceable_row = if (repl_line_idx < start_line or repl_line_idx >= total_lines) top_row else replaceable_start_row;
    }
    return .{
        .cursor_row = cursor_row,
        .cursor_col = cursor_col,
        .replaceable_row = replaceable_row,
        .last_row_ended = last_row_ended,
        .line_end_owed = line_end_owed,
    };
}

pub fn visualOffsetForSelection(line_visual_rows: []const u16, selection: ViewportSelection) u32 {
    var offset: u32 = 0;
    const end = @min(selection.start_line, line_visual_rows.len);
    for (line_visual_rows[0..end]) |rows| offset += rows;
    return offset + selection.partial_skip_rows;
}

pub fn totalVisualRows(line_visual_rows: []const u16) u32 {
    var total: u32 = 0;
    for (line_visual_rows) |rows| total += rows;
    return total;
}

const VisualRowPosition = struct {
    line: usize,
    intra_line_rows: u16,
};

fn compareVisualOffset(target: u32, offset: u32) std.math.Order {
    return std.math.order(target, offset);
}

fn sourceStartPosition(
    prepared: *const PreparedTranscriptSurfacePaint,
    visual_offset: u32,
) ?VisualRowPosition {
    const offsets = prepared.source_visual_row_offsets;
    if (offsets.len == prepared.sourceVisualRows().len + 1 and offsets.len > 0) {
        if (visual_offset > offsets[offsets.len - 1]) return null;
        const line = std.sort.upperBound(
            u32,
            offsets,
            visual_offset,
            compareVisualOffset,
        ) - 1;
        return .{
            .line = line,
            .intra_line_rows = if (line < prepared.sourceVisualRows().len)
                @intCast(visual_offset - offsets[line])
            else
                0,
        };
    }

    var remaining = visual_offset;
    for (prepared.sourceVisualRows(), 0..) |rows, line| {
        if (remaining < rows) return .{ .line = line, .intra_line_rows = @intCast(remaining) };
        remaining -= rows;
    }
    if (remaining == 0) return .{ .line = prepared.sourceVisualRows().len, .intra_line_rows = 0 };
    return null;
}

fn sourceEndPosition(
    prepared: *const PreparedTranscriptSurfacePaint,
    visual_end: u32,
) ?VisualRowPosition {
    if (visual_end == 0) return .{ .line = 0, .intra_line_rows = 0 };
    const offsets = prepared.source_visual_row_offsets;
    if (offsets.len == prepared.sourceVisualRows().len + 1 and offsets.len > 1) {
        if (visual_end > offsets[offsets.len - 1]) return null;
        const line = std.sort.lowerBound(
            u32,
            offsets[1..],
            visual_end,
            compareVisualOffset,
        );
        return .{
            .line = line,
            .intra_line_rows = @intCast(visual_end - offsets[line]),
        };
    }

    var remaining = visual_end;
    for (prepared.sourceVisualRows(), 0..) |rows, line| {
        if (remaining <= rows) return .{ .line = line, .intra_line_rows = @intCast(remaining) };
        remaining -= rows;
    }
    return null;
}

const MeasuredSourceRow = struct {
    start: usize,
    end: usize,
    next: usize,
};

fn selectionFlowOffset(
    batch: VisibleTranscriptBatch,
    selection: ViewportSelection,
    cols: u16,
) ?usize {
    if (selection.start_line > batch.lines.len) return null;
    if (selection.start_line == batch.lines.len) return batch.transcript.bytes.len;
    const line = switch (batch.lines[selection.start_line]) {
        .transcript => |value| value,
    };
    const text = line.ref.resolve(batch.transcript);
    return @as(usize, line.ref.ref.start) +
        skipVisualRowsInLine(text, cols, selection.partial_skip_rows);
}

fn nextTranscriptLineOffset(
    batch: VisibleTranscriptBatch,
    line_index: usize,
    fallback: usize,
) ?usize {
    if (line_index + 1 >= batch.lines.len) return fallback;
    return switch (batch.lines[line_index + 1]) {
        .transcript => |line| line.ref.ref.start,
    };
}

fn collectMeasuredSourceRows(
    alloc: Allocator,
    batch: VisibleTranscriptBatch,
    hard_row_cols: u16,
    span_start: usize,
    span_end: usize,
) !?[]MeasuredSourceRow {
    if (hard_row_cols == 0 or span_start > span_end or span_end > batch.transcript.bytes.len) {
        return null;
    }

    var groups: std.ArrayList(MeasuredSourceRow) = .empty;
    defer groups.deinit(alloc);
    for (batch.lines, 0..) |visible, line_index| {
        const line = switch (visible) {
            .transcript => |value| value,
        };
        const text = line.ref.resolve(batch.transcript);
        const line_start: usize = line.ref.ref.start;
        const rows = visualRowsForLine(text, hard_row_cols);
        var row: u16 = 0;
        while (row < rows) : (row += 1) {
            const local_start = skipVisualRowsInLine(text, hard_row_cols, row);
            const local_end = skipVisualRowsInLine(text, hard_row_cols, row + 1);
            const group_start = line_start + local_start;
            const group_end = line_start + local_end;
            const group_next = if (row + 1 == rows)
                nextTranscriptLineOffset(batch, line_index, group_end) orelse
                    return null
            else
                group_end;

            if (group_next <= span_start) continue;
            if (group_start >= span_end) break;
            const effective_start = @max(group_start, span_start);
            const effective_end = @min(group_end, span_end);
            const effective_next = @min(group_next, span_end);
            if (effective_start > effective_end or effective_end > effective_next) return null;
            try groups.append(alloc, .{
                .start = effective_start,
                .end = effective_end,
                .next = effective_next,
            });
            if (effective_next == span_end) {
                return try groups.toOwnedSlice(alloc);
            }
        }
    }
    if (span_start == span_end) return try groups.toOwnedSlice(alloc);
    return null;
}

/// Finds the byte offset after `rows` visual rows. Shared endpoint logic keeps
/// forward and reverse projection walks inverse.
fn flowOffsetAfterMeasuredRows(
    batch: VisibleTranscriptBatch,
    groups: []const MeasuredSourceRow,
    target_cols: u16,
    span_start: usize,
    rows: u32,
) ?usize {
    var remaining = rows;
    var offset = span_start;
    for (groups) |group| {
        const bytes = batch.transcript.bytes[group.start..group.end];
        const group_rows = visualRowsForLine(bytes, target_cols);
        if (remaining < group_rows) {
            return group.start + skipVisualRowsInLine(
                bytes,
                target_cols,
                @intCast(remaining),
            );
        }
        remaining -= group_rows;
        offset = group.next;
        if (remaining == 0) break;
    }
    return if (remaining == 0) offset else null;
}

fn advanceMeasuredHistoryEndpoint(
    alloc: Allocator,
    batch: VisibleTranscriptBatch,
    selection: ViewportSelection,
    source_cols: u16,
    target_cols: u16,
    rows: u32,
) !?MeasuredHistoryEndpoint {
    const span_start = selectionFlowOffset(batch, selection, source_cols) orelse return null;
    return advanceMeasuredHistoryEndpointFromFlowOffset(
        alloc,
        batch,
        source_cols,
        target_cols,
        span_start,
        batch.transcript.bytes.len,
        rows,
    );
}

fn advanceMeasuredHistoryEndpointFromFlowOffset(
    alloc: Allocator,
    batch: VisibleTranscriptBatch,
    source_cols: u16,
    target_cols: u16,
    span_start: usize,
    span_end: usize,
    rows: u32,
) !?MeasuredHistoryEndpoint {
    const groups = (try collectMeasuredSourceRows(
        alloc,
        batch,
        source_cols,
        span_start,
        span_end,
    )) orelse return null;
    defer alloc.free(groups);

    const flow_offset = flowOffsetAfterMeasuredRows(
        batch,
        groups,
        target_cols,
        span_start,
        rows,
    ) orelse return null;
    return .{
        .span_start_flow_offset = span_start,
        .flow_offset = flow_offset,
        .hard_row_cols = source_cols,
    };
}

fn measuredHistoryFlowOffsetForVisualOffset(
    alloc: Allocator,
    batch: VisibleTranscriptBatch,
    source_cols: u16,
    visual_offset: u32,
) !?usize {
    const span_end = measuredHistorySourceSpanEnd(batch);
    const groups = (try collectMeasuredSourceRows(
        alloc,
        batch,
        source_cols,
        0,
        span_end,
    )) orelse return null;
    defer alloc.free(groups);

    const index: usize = @intCast(visual_offset);
    if (index > groups.len) return null;
    if (index == groups.len) return span_end;
    return groups[index].start;
}

fn measuredHistorySourceSpanEnd(batch: VisibleTranscriptBatch) usize {
    const bytes = batch.transcript.bytes;
    return if (bytes.len > 0 and bytes[bytes.len - 1] == '\n')
        bytes.len - 1
    else
        bytes.len;
}

fn advanceMeasuredHistoryVisualOffset(
    alloc: Allocator,
    batch: VisibleTranscriptBatch,
    source_cols: u16,
    target_cols: u16,
    visual_offset: u32,
    rows: u32,
) !?MeasuredHistoryEndpoint {
    const span_start = (try measuredHistoryFlowOffsetForVisualOffset(
        alloc,
        batch,
        source_cols,
        visual_offset,
    )) orelse return null;
    return advanceMeasuredHistoryEndpointFromFlowOffset(
        alloc,
        batch,
        source_cols,
        target_cols,
        span_start,
        measuredHistorySourceSpanEnd(batch),
        rows,
    );
}

fn rewindMeasuredHistoryEndpoint(
    alloc: Allocator,
    batch: VisibleTranscriptBatch,
    endpoint: MeasuredHistoryEndpoint,
    target_cols: u16,
    rows: u32,
) !?usize {
    const groups = (try collectMeasuredSourceRows(
        alloc,
        batch,
        endpoint.hard_row_cols,
        endpoint.span_start_flow_offset,
        endpoint.flow_offset,
    )) orelse return null;
    defer alloc.free(groups);

    var total: u32 = 0;
    for (groups) |group| {
        const bytes = batch.transcript.bytes[group.start..group.end];
        total += visualRowsForLine(bytes, target_cols);
    }
    if (rows > total) return null;
    return flowOffsetAfterMeasuredRows(
        batch,
        groups,
        target_cols,
        endpoint.span_start_flow_offset,
        total - rows,
    );
}

pub fn advanceMeasuredHistoryOriginForCommittedRows(
    flow: []const u8,
    origin: ?MeasuredHistoryOrigin,
    target_cols: u16,
    rows: u16,
) ?MeasuredHistoryOrigin {
    var advanced = origin orelse return null;
    if (rows == 0) return advanced;
    const endpoint = advanced.endpoint orelse return advanced;
    advanced.endpoint = if (advanceFlowOffset(
        flow,
        endpoint,
        target_cols,
        rows,
    )) |flow_offset|
        .{
            .span_start_flow_offset = endpoint.span_start_flow_offset,
            .flow_offset = flow_offset,
            .hard_row_cols = endpoint.hard_row_cols,
        }
    else
        null;
    return advanced;
}

fn advanceFlowOffset(
    flow: []const u8,
    endpoint: MeasuredHistoryEndpoint,
    cols: u16,
    rows: u16,
) ?usize {
    if (cols == 0 or endpoint.hard_row_cols == 0 or
        endpoint.span_start_flow_offset > endpoint.flow_offset or
        endpoint.flow_offset > flow.len)
    {
        return null;
    }

    var offset = endpoint.flow_offset;
    var remaining: u32 = rows;
    var line_start: usize = 0;
    while (line_start < flow.len and remaining > 0) {
        const newline = std.mem.findScalar(u8, flow[line_start..], '\n');
        const line_end = if (newline) |index| line_start + index else flow.len;
        const line = flow[line_start..line_end];
        const source_rows = visualRowsForLine(line, endpoint.hard_row_cols);

        var source_row: u16 = 0;
        while (source_row < source_rows and remaining > 0) : (source_row += 1) {
            const local_start =
                skipVisualRowsInLine(line, endpoint.hard_row_cols, source_row);
            const local_end =
                skipVisualRowsInLine(line, endpoint.hard_row_cols, source_row + 1);
            const group_start = line_start + local_start;
            const group_end = line_start + local_end;
            const group_next = if (source_row + 1 == source_rows and line_end < flow.len)
                line_end + 1
            else
                group_end;

            if (group_next <= endpoint.span_start_flow_offset or group_next <= offset) {
                continue;
            }
            const clipped_start = @max(group_start, endpoint.span_start_flow_offset);
            if (group_start == group_end) {
                if (offset <= clipped_start) {
                    remaining -= 1;
                    offset = group_next;
                }
                continue;
            }
            const segment_start = @max(clipped_start, offset);
            if (segment_start >= group_end) {
                offset = @max(offset, group_next);
                continue;
            }

            const segment = flow[segment_start..group_end];
            const segment_rows = visualRowsForLine(segment, cols);
            if (remaining < segment_rows) {
                offset = segment_start +
                    skipVisualRowsInLine(segment, cols, @intCast(remaining));
                remaining = 0;
                break;
            }
            remaining -= segment_rows;
            offset = group_next;
        }

        if (newline == null) break;
        line_start = line_end + 1;
    }
    return if (remaining == 0) offset else null;
}

fn visualOffsetForExactFlowOffset(
    batch: VisibleTranscriptBatch,
    line_visual_rows: []const u16,
    cols: u16,
    flow_offset: usize,
) ?u32 {
    const projection = visualProjectionForFlowOffset(
        batch,
        line_visual_rows,
        cols,
        flow_offset,
    ) orelse return null;
    return if (projection.exact) projection.visual_offset else null;
}

const FlowOffsetProjection = struct {
    visual_offset: u32,
    exact: bool,
};

/// Counts visible non-whitespace bytes in `bytes`, skipping ANSI CSI/OSC/ESC
/// sequences and ASCII whitespace (`' '`, `'\t'`, `'\r'`, `'\n'`). This count
/// is invariant across width rewrapping where soft line breaks, indentation,
/// and SGR/OSC continuation sequences are inserted or removed (`RULES.md` A4).
pub fn countVisibleNonSpaceBytes(bytes: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b == 0x1b) {
            i = skipAnsiEscapeSequence(bytes, i);
            continue;
        }
        if (b != ' ' and b != '\t' and b != '\r' and b != '\n') {
            count += 1;
        }
        i += 1;
    }
    return count;
}

fn skipAnsiEscapeSequence(bytes: []const u8, start: usize) usize {
    if (start + 1 >= bytes.len) return bytes.len;
    switch (bytes[start + 1]) {
        '[' => {
            var i = start + 2;
            while (i < bytes.len) : (i += 1) {
                if (bytes[i] >= 0x40 and bytes[i] <= 0x7e) return i + 1;
            }
            return bytes.len;
        },
        ']' => {
            var i = start + 2;
            while (i < bytes.len) : (i += 1) {
                if (bytes[i] == 0x07) return i + 1;
                if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '\\') return i + 2;
            }
            return bytes.len;
        },
        else => return @min(start + 2, bytes.len),
    }
}

/// Counts total visual rows occupied by `\n`-delimited `bytes` at width `cols`.
pub fn visualRowsInBytes(bytes: []const u8, cols: u16) u32 {
    if (bytes.len == 0 or cols == 0) return 0;
    var total: u32 = 0;
    var line_start: usize = 0;
    while (line_start < bytes.len) {
        const nl = std.mem.findScalarPos(u8, bytes, line_start, '\n');
        const line_end = nl orelse bytes.len;
        total += visualRowsForLine(bytes[line_start..line_end], cols);
        line_start = if (nl) |pos| pos + 1 else bytes.len;
    }
    return total;
}

/// Maps a committed visible-non-whitespace byte count onto the starting visual
/// row in `flow` at width `cols` so the resume floor stays exact even when a
/// width change while stopped rewraps lines and inserts indentation (`RULES.md` A4).
pub fn visualOffsetAfterVisibleNonSpaceBytesInFlow(
    flow: []const u8,
    cols: u16,
    target_non_space: usize,
) u32 {
    if (target_non_space == 0 or cols == 0 or flow.len == 0) return 0;
    var seen: usize = 0;
    var visual_offset: u32 = 0;
    var line_start: usize = 0;
    while (line_start < flow.len) {
        const nl = std.mem.findScalarPos(u8, flow, line_start, '\n');
        const line_end = nl orelse flow.len;
        const line = flow[line_start..line_end];
        const rows = visualRowsForLine(line, cols);
        const line_count = countVisibleNonSpaceBytes(line);
        if (seen + line_count < target_non_space) {
            seen += line_count;
            visual_offset += rows;
            line_start = if (nl) |pos| pos + 1 else flow.len;
            continue;
        }
        if (seen + line_count == target_non_space) {
            return visual_offset + rows;
        }
        // Boundary falls inside a single wrapped line: advance to the first
        // visual row whose cumulative visible non-space bytes cover `target_non_space`.
        var row: u16 = 0;
        var prev_off: usize = 0;
        while (row < rows) : (row += 1) {
            const next_off = if (row + 1 < rows)
                skipVisualRowsInLine(line, cols, row + 1)
            else
                line.len;
            const seg = line[prev_off..@min(next_off, line.len)];
            seen += countVisibleNonSpaceBytes(seg);
            prev_off = @min(next_off, line.len);
            if (seen >= target_non_space) return visual_offset + row + 1;
        }
        return visual_offset + rows;
    }
    return visual_offset;
}

/// Returns the byte offset in `bytes` where visual row `target_visual_offset`
/// starts at width `cols`, using the same wrapping measurement as the painter
/// (`RULES.md` A4).
pub fn flowOffsetForVisualOffsetInBytes(
    bytes: []const u8,
    cols: u16,
    target_visual_offset: u32,
) usize {
    if (target_visual_offset == 0 or cols == 0 or bytes.len == 0) return 0;
    var remaining = target_visual_offset;
    var line_start: usize = 0;
    while (line_start < bytes.len) {
        const nl = std.mem.findScalarPos(u8, bytes, line_start, '\n');
        const line_end = nl orelse bytes.len;
        const line = bytes[line_start..line_end];
        const rows = visualRowsForLine(line, cols);
        if (remaining < rows) {
            return line_start + skipVisualRowsInLine(line, cols, @intCast(remaining));
        }
        remaining -= rows;
        line_start = if (nl) |pos| pos + 1 else bytes.len;
        if (remaining == 0) return line_start;
    }
    return bytes.len;
}

fn visualProjectionForFlowOffset(
    batch: VisibleTranscriptBatch,
    line_visual_rows: []const u16,
    cols: u16,
    flow_offset: usize,
) ?FlowOffsetProjection {
    if (line_visual_rows.len != batch.lines.len) return null;

    var visual_offset: u32 = 0;
    for (batch.lines, line_visual_rows) |visible, line_rows| {
        const line = switch (visible) {
            .transcript => |value| value,
        };
        const text = line.ref.resolve(batch.transcript);
        const line_start: usize = line.ref.ref.start;
        const line_end = line_start + text.len;
        if (text.len == 0 and flow_offset == line_start) {
            return .{
                .visual_offset = visual_offset,
                .exact = true,
            };
        }
        if (flow_offset >= line_start and flow_offset < line_end) {
            var row: u16 = 0;
            while (row < line_rows) : (row += 1) {
                const row_start =
                    line_start + skipVisualRowsInLine(text, cols, row);
                const row_end =
                    line_start + skipVisualRowsInLine(text, cols, row + 1);
                if (flow_offset < row_start) return null;
                if (flow_offset < row_end) {
                    return .{
                        .visual_offset = visual_offset + row,
                        .exact = flow_offset == row_start,
                    };
                }
            }
            return null;
        }
        if (flow_offset == line_end and line_end == batch.transcript.bytes.len) {
            return .{
                .visual_offset = visual_offset + line_rows,
                .exact = true,
            };
        }
        visual_offset += line_rows;
    }
    return if (flow_offset == batch.transcript.bytes.len)
        .{ .visual_offset = visual_offset, .exact = true }
    else
        null;
}

fn normalizeSplitSelection(
    selection: *ViewportSelection,
    line_visual_rows: []const u16,
) void {
    if (selection.split_active) {
        selection.start_line = selection.split_suffix_start_line;
        selection.partial_skip_rows = 0;
        selection.split_active = false;
        selection.split_prefix_lines = 0;
        selection.split_suffix_start_line = 0;
    }
    selection.line_count = line_visual_rows.len;
}

fn setSelectionVisualOffset(
    selection: *ViewportSelection,
    line_visual_rows: []const u16,
    target_offset: u32,
) void {
    normalizeSplitSelection(selection, line_visual_rows);
    var remaining = @min(target_offset, totalVisualRows(line_visual_rows));
    var line_index: usize = 0;
    while (line_index < line_visual_rows.len and remaining >= line_visual_rows[line_index]) : (line_index += 1) {
        remaining -= line_visual_rows[line_index];
    }
    selection.start_line = line_index;
    selection.partial_skip_rows = if (line_index < line_visual_rows.len)
        @intCast(remaining)
    else
        0;
}

fn applyResizeHistoryOffset(
    selection: *ViewportSelection,
    line_visual_rows: []const u16,
    target_offset: u32,
) bool {
    if (target_offset == 0 or line_visual_rows.len == 0) return false;
    normalizeSplitSelection(selection, line_visual_rows);
    const current_offset = visualOffsetForSelection(line_visual_rows, selection.*);
    const applied_offset = @max(current_offset, target_offset);
    if (applied_offset == current_offset) return false;
    setSelectionVisualOffset(selection, line_visual_rows, applied_offset);
    return true;
}

fn offsetBySignedRows(base: u32, delta: i32) u32 {
    if (delta >= 0) {
        return base +| @as(u32, @intCast(delta));
    }
    return base -| @as(u32, @intCast(-@as(i64, delta)));
}

fn preserveWelcomeReplayBoundary(
    target_offset: u32,
    row_delta: i32,
    welcome_boundary: ?transcript_blocks.LeadingWelcomeBoundary,
    line_visual_rows: []const u16,
) u32 {
    if (target_offset == 0 or row_delta == 0) return target_offset;
    const boundary = welcome_boundary orelse return target_offset;
    var welcome_offset: u32 = 0;
    for (line_visual_rows[0..@min(boundary.full_cut_line, line_visual_rows.len)]) |rows| {
        welcome_offset += rows;
    }
    if (target_offset >= welcome_offset) return target_offset;
    if (row_delta > 0) return welcome_offset;

    var tail_offset: u32 = 0;
    for (line_visual_rows[0..@min(boundary.tail_replay_line, line_visual_rows.len)]) |rows| {
        tail_offset += rows;
    }
    return tail_offset;
}

fn unusedRowsForSelection(
    line_visual_rows: []const u16,
    selection: ViewportSelection,
    visible_rows: u16,
) u16 {
    if (selection.start_line >= line_visual_rows.len) return visible_rows;
    var remaining = visible_rows;
    var line_index = selection.start_line;
    var skip_rows = selection.partial_skip_rows;
    while (line_index < line_visual_rows.len) : (line_index += 1) {
        const rows = line_visual_rows[line_index] -| skip_rows;
        skip_rows = 0;
        if (rows > remaining) return 0;
        remaining -= rows;
    }
    return remaining;
}

/// A kept append state: the presentation the flow holds at `flow_offset`. A
/// projection resume advances from it instead of feeding the flow from 0, but
/// no row draws it, since the append's start is rarely where a paint starts
/// (`src/ui/resize_tests.zig` "a heading streamed on a full screen leaves the
/// plain rows above it without underline").
const ProjectionSeed = struct {
    flow_offset: usize,
    /// Owned by the seed.
    resume_bytes: []u8 = &.{},
    cursor_col: u16 = 1,
    pending_wrap: bool = false,

    fn deinit(self: ProjectionSeed, alloc: Allocator) void {
        if (self.resume_bytes.len > 0) alloc.free(self.resume_bytes);
    }
};

pub const PreparedTranscriptSurfacePaint = struct {
    bytes: []u8 = &.{},
    visible_lines: std.ArrayList(VisibleTranscriptLine) = .empty,
    line_visual_rows: std.ArrayList(u16) = .empty,
    line_provenance: std.ArrayList(transcript_blocks.LineProvenance) = .empty,
    source_visible_lines: []const VisibleTranscriptLine = &.{},
    source_line_visual_rows: []const u16 = &.{},
    source_line_provenance: []const transcript_blocks.LineProvenance = &.{},
    source_visual_row_offsets: []const u32 = &.{},
    flow_prefix: source_preparation.FlowPrefixIdentity = .{},
    selected_visible_lines: std.ArrayList(VisibleTranscriptLine) = .empty,
    selected_line_visual_rows: std.ArrayList(u16) = .empty,
    selected_line_provenance: std.ArrayList(transcript_blocks.LineProvenance) = .empty,
    row_provenance: std.ArrayList(transcript_blocks.RowProvenance) = .empty,
    use_selected: bool = false,
    selection: ViewportSelection,
    projection_area: render_engine.frame_layout.FrameRect = .empty(),
    projection_visual_rows: ?u16 = null,
    projection_ends_with_newline: ?bool = null,
    projection_cursor: ?ViewportCursorResult = null,
    /// The presentation state where the paint starts, which its first row
    /// draws from; resolved for that start only.
    projection_resume_bytes: []u8 = &.{},
    projection_resume_flow_offset: ?usize = null,
    projection_resume_cursor_col: u16 = 1,
    projection_resume_pending_wrap: bool = false,
    projection_seed: ?ProjectionSeed = null,
    projection_start_flow_offset: ?usize = null,
    total_lines: usize = 0,
    transcript_ends_with_newline: bool = false,
    replaceable_last_line: bool = false,
    replaceable_start: usize = 0,
    replaceable_row: u16 = 1,
    trace_transcript_frame: bool = false,
    trace_visible_rows: u16 = 0,
    measured_history_origin: ?MeasuredHistoryOrigin = null,
    measured_history_origin_consumed: bool = false,
    measured_resize_target_provenance: MeasuredResizeTargetProvenance = .none,
    // Owned copy of the source's finality boundary candidates; the scroll
    // planner selects the release floor from these against frame-fresh
    // producer facts. Empty candidates mean the whole flow is final.
    finality_candidates: transcript_release.Candidates = .{},
    cursor: ViewportCursorResult = .{ .cursor_row = 1, .cursor_col = 1, .replaceable_row = 1 },
    /// The screen proof of the frame that plans from this paint, measured
    /// by its first reader, so the planner, the retained body and seal read
    /// one proof (`TranscriptRuntime.measureFrameProof`). Null when no frame
    /// plans from this paint.
    frame_proof: ?*FrameProofCell = null,

    pub fn deinit(self: *PreparedTranscriptSurfacePaint, alloc: Allocator) void {
        self.finality_candidates.deinit(alloc);
        if (self.frame_proof) |cell| cell.destroy();
        self.visible_lines.deinit(alloc);
        self.line_visual_rows.deinit(alloc);
        self.line_provenance.deinit(alloc);
        self.selected_visible_lines.deinit(alloc);
        self.selected_line_visual_rows.deinit(alloc);
        self.selected_line_provenance.deinit(alloc);
        self.row_provenance.deinit(alloc);
        if (self.projection_resume_bytes.len > 0) {
            alloc.free(self.projection_resume_bytes);
        }
        if (self.projection_seed) |seed| seed.deinit(alloc);
    }

    fn batch(self: *const PreparedTranscriptSurfacePaint) VisibleTranscriptBatch {
        return .{
            .transcript = .{ .bytes = self.bytes },
            .lines = if (self.use_selected) self.selected_visible_lines.items else self.sourceVisibleLines(),
        };
    }

    pub fn sourceVisibleLines(self: *const PreparedTranscriptSurfacePaint) []const VisibleTranscriptLine {
        return if (self.source_visible_lines.len > 0)
            self.source_visible_lines
        else
            self.visible_lines.items;
    }

    fn visualRows(self: *const PreparedTranscriptSurfacePaint) []const u16 {
        return if (self.use_selected) self.selected_line_visual_rows.items else self.sourceVisualRows();
    }

    pub fn sourceVisualRows(self: *const PreparedTranscriptSurfacePaint) []const u16 {
        return if (self.source_line_visual_rows.len > 0)
            self.source_line_visual_rows
        else
            self.line_visual_rows.items;
    }

    pub fn sourceTotalVisualRows(self: *const PreparedTranscriptSurfacePaint) u32 {
        if (self.source_visual_row_offsets.len > 0) {
            return self.source_visual_row_offsets[self.source_visual_row_offsets.len - 1];
        }
        return totalVisualRows(self.sourceVisualRows());
    }

    pub fn sourceVisualOffset(self: *const PreparedTranscriptSurfacePaint) u32 {
        return self.sourceVisualOffsetFor(self.selection);
    }

    fn sourceVisualOffsetFor(
        self: *const PreparedTranscriptSurfacePaint,
        selection: ViewportSelection,
    ) u32 {
        if (!selection.split_active and
            self.source_visual_row_offsets.len == self.sourceVisualRows().len + 1 and
            selection.start_line < self.source_visual_row_offsets.len)
        {
            return self.source_visual_row_offsets[selection.start_line] +
                selection.partial_skip_rows;
        }
        return visualOffsetForSelection(self.sourceVisualRows(), selection);
    }

    fn lineProvenance(self: *const PreparedTranscriptSurfacePaint) []const transcript_blocks.LineProvenance {
        return if (self.use_selected)
            self.selected_line_provenance.items
        else if (self.source_line_provenance.len > 0)
            self.source_line_provenance
        else
            self.line_provenance.items;
    }

    pub fn projectionArea(self: *const PreparedTranscriptSurfacePaint) render_engine.frame_layout.FrameRect {
        if (!self.projection_area.isEmpty()) return self.projection_area;
        if (self.selection.top_row == 0 or self.selection.bottom_row < self.selection.top_row) {
            return .empty();
        }
        return .{
            .top = self.selection.top_row,
            .bottom = self.selection.bottom_row,
        };
    }
};

pub fn preparePreselectedTranscriptSurfacePaintFromSourceForArea(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    source: *const TranscriptPreparationSource,
    area: render_engine.frame_layout.FrameRect,
) !PreparedTranscriptSurfacePaint {
    return prepareTranscriptSurfacePaintInternal(
        self,
        alloc,
        metrics,
        0,
        area,
        source,
        false,
        false,
        .skip,
        null,
    );
}

pub fn prepareTranscriptSurfacePaintFromSourceForFrame(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    source: *const TranscriptPreparationSource,
    area: render_engine.frame_layout.FrameRect,
    allow_projection_rebase: bool,
) !PreparedTranscriptSurfacePaint {
    return prepareTranscriptSurfacePaintInternal(
        self,
        alloc,
        metrics,
        0,
        area,
        source,
        false,
        allow_projection_rebase,
        .apply,
        null,
    );
}

pub fn prepareIndexedFullTranscriptSurfacePaintForArea(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    source: *const TranscriptPreparationSource,
    area: render_engine.frame_layout.FrameRect,
    visual_offset: u32,
) !PreparedTranscriptSurfacePaint {
    return prepareTranscriptSurfacePaintInternal(
        self,
        alloc,
        metrics,
        0,
        area,
        source,
        false,
        false,
        .skip,
        visual_offset,
    );
}

const MeasuredEndpointMapping = struct {
    visual_offset: ?u32 = null,
    start_flow_offset: ?usize = null,
    trace_status: []const u8,
};

fn mapMeasuredEndpointTarget(
    prepared: *PreparedTranscriptSurfacePaint,
    cols: u16,
    endpoint: MeasuredHistoryEndpoint,
) MeasuredEndpointMapping {
    prepared.measured_history_origin.?.endpoint = endpoint;
    const projection = visualProjectionForFlowOffset(
        prepared.batch(),
        prepared.sourceVisualRows(),
        cols,
        endpoint.flow_offset,
    ) orelse return .{ .trace_status = "mapping_inexact" };
    if (projection.exact) {
        return .{ .visual_offset = projection.visual_offset, .trace_status = "exact" };
    }
    return .{
        .visual_offset = projection.visual_offset,
        .start_flow_offset = endpoint.flow_offset,
        .trace_status = "containing_row",
    };
}

fn resolveResizeHistoryTarget(
    self: anytype,
    alloc: Allocator,
    prepared: *PreparedTranscriptSurfacePaint,
    transcript_bytes: []const u8,
    source: *const TranscriptPreparationSource,
    start_flow_offset: *?usize,
) !?u32 {
    if (comptime !@hasField(@TypeOf(self.*), "resize_history_row_delta")) return null;
    const row_delta = self.resize_history_row_delta orelse return null;
    const reset_pending = if (comptime @hasField(@TypeOf(self.*), "terminal_reset_pending"))
        self.terminal_reset_pending
    else
        false;
    if (comptime @hasField(@TypeOf(self.*), "transcript_commit_state")) {
        if (reset_pending and self.transcript_commit_state == .invalid) return null;
    }

    var committed_offset: u32 = 0;
    var exact_measured_target: ?u32 = null;
    var origin_projection: ?MeasuredHistoryOriginProjection = null;
    if (comptime @hasDecl(@TypeOf(self.*), "measuredHistoryOriginForFlow")) {
        origin_projection = self.measuredHistoryOriginForFlow(transcript_bytes);
    }
    var trace_endpoint_status: []const u8 = "none";
    var trace_origin_action: []const u8 = "signed_fallback";
    var trace_source_cols: u16 = 0;
    var trace_current_cols: u16 = 0;
    var trace_source_visual_offset: u32 = 0;
    var recovery_accepted_visual_offset: ?u32 = null;
    var recovery_source_cols: u16 = 0;
    if (comptime @hasDecl(@TypeOf(self.*), "measuredResizeProjectionForFlow")) {
        if (self.measuredResizeProjectionForFlow(transcript_bytes)) |projection| {
            switch (projection) {
                .stable => {},
                .recovering => |recovering| {
                    recovery_accepted_visual_offset =
                        recovering.accepted_visual_offset;
                    recovery_source_cols = recovering.source_cols;
                },
            }
        }
    }
    if (comptime @hasDecl(@TypeOf(self.*), "stableTranscriptProjectionForFlow")) {
        if (self.stableTranscriptProjectionForFlow(transcript_bytes)) |stable| {
            prepared.measured_resize_target_provenance = .stable;
            // A stable anchor's view is never split: a split view commits
            // as no anchor (`TranscriptRuntime.consumeTranscriptTransition`).
            committed_offset = prepared.sourceVisualOffsetFor(stable.selection);
            if (row_delta > 0 and self.committed_frame_layout.terminal_cols > 0) {
                prepared.measured_history_origin = .{
                    .source_cols = self.committed_frame_layout.terminal_cols,
                    .source_visual_offset = stable.visual_offset,
                };
                if (try advanceMeasuredHistoryEndpoint(
                    alloc,
                    prepared.batch(),
                    stable.selection,
                    self.committed_frame_layout.terminal_cols,
                    self.layout.cols,
                    @intCast(row_delta),
                )) |endpoint| {
                    const mapping = mapMeasuredEndpointTarget(prepared, self.layout.cols, endpoint);
                    exact_measured_target = mapping.visual_offset;
                    if (mapping.start_flow_offset) |flow_offset| start_flow_offset.* = flow_offset;
                    trace_endpoint_status = mapping.trace_status;
                } else {
                    trace_endpoint_status = "unavailable";
                }
                trace_origin_action = "retain";
                trace_source_cols = self.committed_frame_layout.terminal_cols;
                trace_current_cols = self.committed_frame_layout.terminal_cols;
                trace_source_visual_offset = stable.visual_offset;
            } else if (row_delta < 0) {
                prepared.measured_history_origin_consumed = true;
                trace_origin_action = "consume";
                if (stable.measured_history_origin) |origin| {
                    trace_source_cols = origin.source_cols;
                    trace_current_cols = self.committed_frame_layout.terminal_cols;
                    trace_source_visual_offset = origin.source_visual_offset;
                    trace_endpoint_status = if (origin.endpoint != null)
                        "exact"
                    else
                        "unavailable";
                    if (origin.endpoint) |endpoint| {
                        const flow_offset = try rewindMeasuredHistoryEndpoint(
                            alloc,
                            prepared.batch(),
                            endpoint,
                            self.layout.cols,
                            @intCast(-@as(i64, row_delta)),
                        );
                        if (flow_offset) |exact_flow_offset| {
                            exact_measured_target = visualOffsetForExactFlowOffset(
                                prepared.batch(),
                                prepared.sourceVisualRows(),
                                self.layout.cols,
                                exact_flow_offset,
                            );
                        }
                    }
                }
            }
        } else if (comptime @hasDecl(@TypeOf(self.*), "committedStableHistoryVisualOffset")) {
            // When a live width-changing resize rewraps `transcript_bytes`
            // mid-stream so it no longer starts with `anchor.flow`, keep the
            // committed scrollback row floor when `row_delta <= 0` and native
            // scrollback still exceeds the terminal's height growth, instead of
            // falling back to 0 (which underflows `offsetBySignedRows(0, delta)`
            // to 0 and duplicates rows already in terminal scrollback).
            if (row_delta <= 0 and
                self.committed_frame_layout.terminal_cols > 0 and
                self.committed_frame_layout.terminal_cols != self.layout.cols)
            {
                const row_growth: u32 = self.layout.rows -| self.committed_frame_layout.terminal_rows;
                if (self.committedStableHistoryVisualOffset()) |history_offset| {
                    if (history_offset > row_growth) {
                        committed_offset = history_offset;
                    }
                }
            }
        }
    }
    if (recovery_accepted_visual_offset) |accepted_visual_offset| {
        trace_origin_action = "recovery_rebase";
        trace_source_cols = recovery_source_cols;
        trace_current_cols = recovery_source_cols;
        trace_source_visual_offset = accepted_visual_offset;

        if (row_delta > 0) {
            prepared.measured_history_origin = .{
                .source_cols = recovery_source_cols,
                .source_visual_offset = accepted_visual_offset,
            };
            if (try advanceMeasuredHistoryVisualOffset(
                alloc,
                prepared.batch(),
                recovery_source_cols,
                self.layout.cols,
                accepted_visual_offset,
                @intCast(row_delta),
            )) |endpoint| {
                const mapping = mapMeasuredEndpointTarget(prepared, self.layout.cols, endpoint);
                exact_measured_target = mapping.visual_offset;
                if (mapping.start_flow_offset) |flow_offset| start_flow_offset.* = flow_offset;
                trace_endpoint_status = mapping.trace_status;
            } else {
                trace_endpoint_status = "unavailable";
            }
        }

        if (exact_measured_target == null) {
            if (try measuredHistoryFlowOffsetForVisualOffset(
                alloc,
                prepared.batch(),
                recovery_source_cols,
                accepted_visual_offset,
            )) |flow_offset| {
                if (visualOffsetForExactFlowOffset(
                    prepared.batch(),
                    prepared.sourceVisualRows(),
                    self.layout.cols,
                    flow_offset,
                )) |mapped_offset| {
                    committed_offset = mapped_offset;
                    trace_endpoint_status = "base_exact";
                }
            }
        }
        if (exact_measured_target != null or committed_offset != 0 or
            accepted_visual_offset == 0)
        {
            prepared.measured_resize_target_provenance = .recovering;
        }
    }
    if (row_delta == 0) {
        if (origin_projection) |projection| {
            const origin = projection.origin;
            trace_source_cols = origin.source_cols;
            trace_current_cols = projection.current_cols;
            trace_source_visual_offset = origin.source_visual_offset;
            trace_endpoint_status = if (origin.endpoint != null)
                "exact"
            else
                "unavailable";
            if (self.layout.cols == origin.source_cols and
                self.layout.cols > projection.current_cols)
            {
                prepared.measured_history_origin_consumed = true;
                const total_visual_rows = prepared.sourceTotalVisualRows();
                if (origin.source_visual_offset < total_visual_rows) {
                    trace_origin_action = "restore";
                    debug_trace.logf(
                        "resize",
                        "viewport_history_origin row_delta={d} endpoint={s} action={s} source_cols={d} current_cols={d} target_cols={d} source_visual_offset={d} committed_offset={d}",
                        .{
                            row_delta,
                            trace_endpoint_status,
                            trace_origin_action,
                            trace_source_cols,
                            trace_current_cols,
                            self.layout.cols,
                            trace_source_visual_offset,
                            committed_offset,
                        },
                    );
                    return origin.source_visual_offset;
                }
                trace_origin_action = "rebase";
                debug_trace.logf(
                    "resize",
                    "viewport_history_origin row_delta={d} endpoint={s} action={s} source_cols={d} current_cols={d} target_cols={d} source_visual_offset={d} total_visual_rows={d}",
                    .{
                        row_delta,
                        trace_endpoint_status,
                        trace_origin_action,
                        trace_source_cols,
                        trace_current_cols,
                        self.layout.cols,
                        trace_source_visual_offset,
                        total_visual_rows,
                    },
                );
                return null;
            }
        }
    }
    if (recovery_accepted_visual_offset != null and
        prepared.measured_resize_target_provenance != .recovering)
    {
        return null;
    }
    const measured_target = exact_measured_target orelse
        offsetBySignedRows(committed_offset, row_delta);
    debug_trace.logf(
        "resize",
        "viewport_history_origin row_delta={d} endpoint={s} action={s} source_cols={d} current_cols={d} target_cols={d} source_visual_offset={d} committed_offset={d}",
        .{
            row_delta,
            trace_endpoint_status,
            trace_origin_action,
            trace_source_cols,
            trace_current_cols,
            self.layout.cols,
            trace_source_visual_offset,
            committed_offset,
        },
    );
    var target = preserveWelcomeReplayBoundary(
        measured_target,
        row_delta,
        source.welcome_boundary,
        prepared.sourceVisualRows(),
    );
    // Provisional assistant tail rows never enter terminal history
    // (`tests/tla/assistant_stream/BlockHandoff.tla` HistoryExactlyOnce), so
    // a shrink-measured delta from a taller pre-shrink preview cannot push the
    // viewport past the tail start and leave the screen blank.
    if (source.finality.assistant_tail_start) |tail_start| {
        const tail_visual_offset = visualRowsBeforeFlowOffset(prepared, tail_start);
        target = @min(target, tail_visual_offset);
    }
    const total_visual_rows = prepared.sourceTotalVisualRows();
    const overshoot = total_visual_rows > 0 and target >= total_visual_rows;
    if (overshoot) target = total_visual_rows - 1;
    if ((overshoot and reset_pending) or target != measured_target) {
        start_flow_offset.* = null;
        if (prepared.measured_history_origin) |*origin| origin.endpoint = null;
    }
    return if (overshoot and reset_pending) null else target;
}

pub fn visualRowsBeforeFlowOffset(
    prepared: *const PreparedTranscriptSurfacePaint,
    flow_offset: usize,
) u32 {
    if (flow_offset == 0) return 0;
    if (flow_offset >= prepared.bytes.len) return prepared.sourceTotalVisualRows();
    const lines = prepared.sourceVisibleLines();
    const offsets = prepared.source_visual_row_offsets;
    if (offsets.len == lines.len + 1) {
        var lo: usize = 0;
        var hi: usize = lines.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (lines[mid]) {
                .transcript => |t| {
                    if (t.ref.ref.start < flow_offset) lo = mid + 1 else hi = mid;
                },
            }
        }
        return offsets[lo];
    }
    const visual_rows = prepared.sourceVisualRows();
    var rows: u32 = 0;
    for (lines, 0..) |line, index| {
        switch (line) {
            .transcript => |t| if (t.ref.ref.start >= flow_offset) return rows,
        }
        if (index < visual_rows.len) rows += visual_rows[index];
    }
    return rows;
}

fn prepareTranscriptSurfacePaintInternal(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    bottom_reserved_rows: u16,
    solved_area: ?render_engine.frame_layout.FrameRect,
    source: *const TranscriptPreparationSource,
    commit_runtime_state: bool,
    allow_projection_rebase: bool,
    resize_history_policy: ResizeHistoryPolicy,
    forced_visual_offset: ?u32,
) !PreparedTranscriptSurfacePaint {
    _ = metrics;
    if (commit_runtime_state) try self.ensurePaintReservation(alloc);

    const transcript_bytes = source.bytes;
    const effective_replaceable_last_line = source.replaceable_last_line;
    const effective_replaceable_start = source.replaceable_start;
    const effective_replaceable_row = source.replaceable_row;

    const initial_top = if (solved_area) |area|
        area.top
    else
        @max(if (self.viewport_top_row < 1) 1 else self.viewport_top_row, self.owned_top_row);
    const max_reserved = if (self.layout.content_bottom > 1) self.layout.content_bottom - 1 else 0;
    const reserved_bottom_rows = if (solved_area != null) 0 else @min(bottom_reserved_rows, max_reserved);
    const reserved_bottom: u16 = if (solved_area) |area|
        @min(area.bottom, self.layout.rows)
    else
        self.layout.content_bottom - reserved_bottom_rows;
    const initial_bottom: u16 = reserved_bottom;
    const empty_selection: ViewportSelection = .{
        .top_row = initial_top,
        .bottom_row = if (initial_bottom >= initial_top) initial_bottom else initial_top,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = 0,
        .last_visible_row = 0,
        .last_visible_row_blank = false,
        .tail_kind = null,
        .replaceable_start_row = effective_replaceable_row,
        .split_active = false,
        .split_prefix_lines = 0,
        .split_suffix_start_line = 0,
    };

    if (transcript_bytes.len == 0) {
        if (commit_runtime_state) self.last_paint_bottom_reserved_rows = 0;
        return .{
            .selection = empty_selection,
            .projection_area = if (initial_bottom >= initial_top)
                .{ .top = initial_top, .bottom = initial_bottom }
            else
                .empty(),
            .replaceable_last_line = effective_replaceable_last_line,
            .replaceable_start = effective_replaceable_start,
            .replaceable_row = effective_replaceable_row,
            .cursor = .{
                .cursor_row = empty_selection.top_row,
                .cursor_col = 1,
                .replaceable_row = effective_replaceable_row,
            },
        };
    }

    const paint_entry_len = if (commit_runtime_state) self.beginPaint() else 0;
    defer if (commit_runtime_state) self.endPaint(paint_entry_len);

    var prepared = PreparedTranscriptSurfacePaint{
        .bytes = @constCast(transcript_bytes),
        .flow_prefix = source.flow_prefix,
        .selection = empty_selection,
        .replaceable_last_line = effective_replaceable_last_line,
        .replaceable_start = effective_replaceable_start,
        .replaceable_row = effective_replaceable_row,
        .cursor = .{
            .cursor_row = empty_selection.top_row,
            .cursor_col = 1,
            .replaceable_row = effective_replaceable_row,
        },
    };
    errdefer prepared.deinit(alloc);
    prepared.finality_candidates = try source.finality.clone(alloc);
    const transcript_buf = TranscriptBuffer{ .bytes = prepared.bytes };

    debug_trace.logf("render", "viewport_enter layout={d}x{d} content_bottom={d} viewport_top={d} cursor={d},{d} replaceable={{last={s} row={d} start={d}}} transcript_bytes={d} entries={d}", .{ self.layout.cols, self.layout.rows, self.layout.content_bottom, self.viewport_top_row, self.cursor_row, self.cursor_col, if (effective_replaceable_last_line) "true" else "false", effective_replaceable_row, effective_replaceable_start, prepared.bytes.len, self.notebook.entries.items.len });

    var owned_hard_lines: ?HardLineStarts = null;
    const hard_lines = if (source.hard_line_starts.len > 0)
        HardLineStarts{
            .starts = source.hard_line_starts,
            .ends_with_newline = source.hard_lines_end_with_newline,
        }
    else blk: {
        owned_hard_lines = try buildHardLineStarts(alloc, transcript_buf.bytes);
        break :blk owned_hard_lines.?;
    };
    defer if (owned_hard_lines) |lines| lines.deinit(alloc);

    var top_row: u16 = initial_top;
    const bottom_row: u16 = initial_bottom;
    if (bottom_row < top_row) {
        if (commit_runtime_state) self.pending_scroll_compact = true;
        debug_trace.logf("render", "viewport_skip bottom={d} < top={d} (band collapsed)", .{ bottom_row, top_row });
        return prepared;
    }
    prepared.projection_area = .{ .top = top_row, .bottom = bottom_row };

    const transcript_line_count = hard_lines.len();
    const total_lines = transcript_line_count;
    var visible_rows: u16 = bottom_row - top_row + 1;

    const capture_line_provenance = source.line_provenance.len > 0;
    var repl_line_idx: usize = total_lines;
    const precomputed_plain_lines =
        !effective_replaceable_last_line and
        total_lines == transcript_line_count and
        source.transcript_visible_lines.len == transcript_line_count and
        source.transcript_line_visual_rows.len == transcript_line_count and
        (!capture_line_provenance or source.line_provenance.len == transcript_line_count);
    if (precomputed_plain_lines) {
        prepared.source_visible_lines = source.transcript_visible_lines;
        prepared.source_line_visual_rows = source.transcript_line_visual_rows;
        prepared.source_line_provenance = source.line_provenance;
        prepared.source_visual_row_offsets = source.transcript_visual_row_offsets;
    } else {
        try prepared.visible_lines.ensureTotalCapacity(alloc, total_lines);
        try prepared.line_visual_rows.ensureTotalCapacity(alloc, total_lines);
        if (capture_line_provenance) {
            try prepared.line_provenance.ensureTotalCapacity(alloc, total_lines);
        }
        var transcript_index: usize = 0;
        while (transcript_index < transcript_line_count) : (transcript_index += 1) {
            const ref = hardLineRefAt(hard_lines, transcript_buf.bytes.len, transcript_index);
            const transcript_ref = TranscriptRef{ .ref = ref };
            const text = transcript_ref.resolve(transcript_buf);
            const vr = if (source.transcript_line_visual_rows.len == transcript_line_count)
                source.transcript_line_visual_rows[transcript_index]
            else
                visualRowsForLine(text, self.layout.cols);
            const visible_index = prepared.visible_lines.items.len;
            prepared.visible_lines.appendAssumeCapacity(visibleFromTranscript(ref));
            prepared.line_visual_rows.appendAssumeCapacity(vr);
            if (capture_line_provenance) {
                prepared.line_provenance.appendAssumeCapacity(
                    if (transcript_index < source.line_provenance.len)
                        source.line_provenance[transcript_index]
                    else
                        .unattributed,
                );
            }

            if (effective_replaceable_last_line and hard_lines.starts[transcript_index] <= effective_replaceable_start) {
                repl_line_idx = visible_index;
            }
        }
    }

    const selection_result = buildViewportSelection(.{
        .top_row = top_row,
        .bottom_row = bottom_row,
        .line_visual_rows = prepared.sourceVisualRows(),
        .visible_rows = visible_rows,
        .welcome_cut_line = source.welcome_cut_line,
        .replaceable_line_index = repl_line_idx,
        .tail_kind = source.tail_kind,
    });
    var viewport_selection_snapshot = selection_result.selection;
    var rows_budget = selection_result.rows_budget_unused;
    var welcome_decision = selection_result.welcome_decision;
    var measured_start_flow_offset: ?usize = null;
    const resize_history_target: ?u32 = if (resize_history_policy == .apply)
        try resolveResizeHistoryTarget(
            self,
            alloc,
            &prepared,
            transcript_bytes,
            source,
            &measured_start_flow_offset,
        )
    else
        null;
    if (resize_history_target) |target_offset| {
        if (applyResizeHistoryOffset(
            &viewport_selection_snapshot,
            prepared.sourceVisualRows(),
            target_offset,
        )) {
            rows_budget = unusedRowsForSelection(
                prepared.sourceVisualRows(),
                viewport_selection_snapshot,
                visible_rows,
            );
            welcome_decision = .none;
            const row_delta = self.resize_history_row_delta.?;
            debug_trace.logf(
                "resize",
                "viewport_history_prefix_omitted target_offset={d} row_delta={d} start_line={d} partial_skip_rows={d}",
                .{
                    target_offset,
                    row_delta,
                    viewport_selection_snapshot.start_line,
                    viewport_selection_snapshot.partial_skip_rows,
                },
            );
            if (measured_start_flow_offset) |flow_offset| {
                prepared.projection_start_flow_offset = flow_offset;
                try replacePreparedProjectionResumeBytesForFlowOffset(
                    alloc,
                    &prepared,
                    self.layout.cols,
                    flow_offset,
                );
            }
        }
    }
    if (comptime @hasDecl(@TypeOf(self.*), "stableTranscriptProjectionForFlow")) {
        if (!viewport_selection_snapshot.split_active and
            self.resize_history_row_delta == null and
            self.committed_frame_layout.terminal_cols == self.layout.cols)
        {
            if (self.stableTranscriptProjectionForFlow(transcript_bytes)) |stable| {
                const exact_history_reflow =
                    stable.flow_unchanged and
                    stable.measured_history_origin != null and
                    stable.visual_offset == stable.history_visual_offset;
                const settled_history_reflow =
                    stable.flow_unchanged and
                    stable.visual_offset == stable.history_visual_offset and
                    source.tail_kind != .assistant_turn;
                const repaint_required = self.render_requests.attemptHasInvalidations();
                const invalidation_allows_preservation =
                    !repaint_required or
                    settled_history_reflow;
                const next_offset = prepared.sourceVisualOffsetFor(viewport_selection_snapshot);
                if (allow_projection_rebase and
                    !stable.flow_unchanged and
                    self.committed_frame_layout.terminal_rows == self.layout.rows and
                    invalidation_allows_preservation and
                    next_offset < stable.history_visual_offset)
                {
                    // The rows above the floor are already in scrollback, so
                    // the rows this leaves unused stay below the transcript.
                    // Moving the projection down would put a blank band under
                    // scrollback (`src/ui/resize_tests.zig` "question
                    // cancellation after an earlier resize keeps the transcript
                    // in place").
                    setSelectionVisualOffset(
                        &viewport_selection_snapshot,
                        prepared.sourceVisualRows(),
                        stable.history_visual_offset,
                    );
                    rows_budget = unusedRowsForSelection(
                        prepared.sourceVisualRows(),
                        viewport_selection_snapshot,
                        visible_rows,
                    );
                    welcome_decision = .none;
                    debug_trace.logf(
                        "scroll",
                        "transcript_projection_history_floor source_offset={d} natural_offset={d}",
                        .{ stable.history_visual_offset, next_offset },
                    );
                }
                if (invalidation_allows_preservation and
                    (!allow_projection_rebase or
                        exact_history_reflow or
                        settled_history_reflow))
                {
                    const committed = stable.selection;
                    if (committed.start_line < viewport_selection_snapshot.line_count and
                        next_offset < stable.visual_offset)
                    {
                        viewport_selection_snapshot.start_line = committed.start_line;
                        viewport_selection_snapshot.partial_skip_rows = committed.partial_skip_rows;
                        const stable_occupied_rows =
                            stable.occupied_last_row -| stable.selection.top_row +| 1;
                        // Only a cancel projection that already ends on the
                        // body bottom is kept there. A repaint never moves a
                        // higher one down, which would open a blank band
                        // under scrollback.
                        const align_stable_cancel_to_bottom =
                            stable.occupied_last_row == bottom_row and
                            settled_history_reflow and
                            source.tail_kind == .cancel_notice and
                            stable_occupied_rows > 0 and
                            stable_occupied_rows < visible_rows;
                        if (align_stable_cancel_to_bottom) {
                            top_row = bottom_row - stable_occupied_rows + 1;
                            visible_rows = stable_occupied_rows;
                            prepared.projection_area.top = top_row;
                            viewport_selection_snapshot.top_row = top_row;
                        }
                        debug_trace.logf(
                            "scroll",
                            "transcript_projection_preserved source_offset={d} natural_offset={d} start_line={d} partial_skip_rows={d}",
                            .{
                                stable.visual_offset,
                                next_offset,
                                committed.start_line,
                                committed.partial_skip_rows,
                            },
                        );
                    }
                }
            }
        }
    }
    if (forced_visual_offset) |visual_offset| {
        const remaining_visual_rows = projectionRemainingVisualRows(
            &prepared,
            visual_offset,
        ) orelse return error.InvalidTranscriptTransition;
        const projection_rows = @min(
            remaining_visual_rows,
            @as(u32, visible_rows),
        );
        if (projection_rows == 0) return error.InvalidTranscriptTransition;
        const visual_end = visual_offset + projection_rows;
        const start = sourceStartPosition(&prepared, visual_offset) orelse
            return error.InvalidTranscriptTransition;
        const boundary = preparedProjectionBoundary(
            &prepared,
            self.layout.cols,
            visual_end,
        ) orelse return error.InvalidTranscriptTransition;
        try replacePreparedProjectionResumeBytes(
            alloc,
            &prepared,
            self.layout.cols,
            visual_offset,
        );
        prepared.projection_visual_rows = @intCast(projection_rows);
        prepared.projection_ends_with_newline = boundary.line_terminated;
        viewport_selection_snapshot.start_line = start.line;
        viewport_selection_snapshot.partial_skip_rows = start.intra_line_rows;
        viewport_selection_snapshot.line_count = prepared.sourceVisibleLines().len;
        viewport_selection_snapshot.last_visible_row = 0;
        viewport_selection_snapshot.last_visible_row_blank = false;
        viewport_selection_snapshot.replaceable_start_row = top_row;
        rows_budget = visible_rows - @as(u16, @intCast(projection_rows));
        welcome_decision = .none;
    }
    const start_line = viewport_selection_snapshot.start_line;
    const partial_skip_rows = viewport_selection_snapshot.partial_skip_rows;
    const render_total_lines = viewport_selection_snapshot.line_count;

    if (viewport_selection_snapshot.split_active) {
        try prepared.selected_visible_lines.ensureTotalCapacity(alloc, render_total_lines);
        try prepared.selected_line_visual_rows.ensureTotalCapacity(alloc, render_total_lines);
        if (capture_line_provenance) {
            try prepared.selected_line_provenance.ensureTotalCapacity(alloc, render_total_lines);
        }
        var selected_index: usize = 0;
        while (selected_index < render_total_lines) : (selected_index += 1) {
            const source_index = selectedSourceLineIndex(viewport_selection_snapshot, selected_index).?;
            prepared.selected_visible_lines.appendAssumeCapacity(prepared.sourceVisibleLines()[source_index]);
            prepared.selected_line_visual_rows.appendAssumeCapacity(prepared.sourceVisualRows()[source_index]);
            if (capture_line_provenance) {
                prepared.selected_line_provenance.appendAssumeCapacity(
                    prepared.lineProvenance()[source_index],
                );
            }
        }
        prepared.use_selected = true;
    }

    switch (welcome_decision) {
        .none => {},
        .pinned_welcome => debug_trace.logf(
            "render",
            "viewport_pin_welcome cut_line={d} suffix_start={d} total_lines={d} selected_lines={d} rows_budget_unused={d}",
            .{
                viewport_selection_snapshot.split_prefix_lines,
                viewport_selection_snapshot.split_suffix_start_line,
                selection_result.original_total_lines,
                render_total_lines,
                rows_budget,
            },
        ),
        .dropped_partial_welcome => debug_trace.logf(
            "render",
            "viewport_drop_partial_welcome start_line={d} cut_line={d} total_lines={d}",
            .{
                selection_result.natural_start_line,
                selection_result.welcome_cut_line.?,
                selection_result.original_total_lines,
            },
        ),
    }

    debug_trace.logf("render", "viewport_select start_line={d} total_lines={d} visible_rows={d} rows_budget_unused={d} partial_skip_rows={d}", .{ start_line, render_total_lines, visible_rows, rows_budget, partial_skip_rows });
    const trace_transcript_frame = !self.paint_trace.transcript_initialized or
        self.paint_trace.transcript_top != top_row or
        self.paint_trace.transcript_bottom != bottom_row or
        self.paint_trace.transcript_start_line != start_line or
        self.paint_trace.transcript_total_lines != render_total_lines or
        self.paint_trace.transcript_visible_rows != visible_rows or
        self.paint_trace.transcript_partial_skip_rows != partial_skip_rows or
        self.paint_trace.transcript_entries != self.notebook.entries.items.len;
    prepared.trace_transcript_frame = trace_transcript_frame;
    prepared.trace_visible_rows = visible_rows;
    if (trace_transcript_frame) {
        debug_trace.logf(
            "paint",
            "transcript_select top={d} bottom={d} start_line={d} total_lines={d} visible_rows={d} partial_skip_rows={d} rows_budget_unused={d} hard_lines={d} entries={d} bytes={d}",
            .{
                top_row,
                bottom_row,
                start_line,
                render_total_lines,
                visible_rows,
                partial_skip_rows,
                rows_budget,
                transcript_line_count,
                self.notebook.entries.items.len,
                transcript_buf.bytes.len,
            },
        );
    }

    prepared.selection = viewport_selection_snapshot;
    prepared.total_lines = render_total_lines;
    prepared.transcript_ends_with_newline = hard_lines.ends_with_newline;
    const render_context = .{
        .layout = self.layout,
        .notebook = .{
            .replaceable_last_line = effective_replaceable_last_line,
            .replaceable_start = effective_replaceable_start,
        },
        .replaceable_row = effective_replaceable_row,
    };
    if (commit_runtime_state) {
        try refreshPreparedTranscriptState(self, alloc, &prepared);
    } else {
        try refreshPreparedTranscriptState(&render_context, alloc, &prepared);
    }
    return prepared;
}

fn refreshPreparedTranscriptState(
    self: anytype,
    alloc: Allocator,
    prepared: *PreparedTranscriptSurfacePaint,
) !void {
    if (prepared.total_lines == 0) return;

    const viewport = prepared.selection;
    var rendered_rows = try renderTranscriptRows(
        self,
        alloc,
        prepared.batch(),
        prepared.visualRows(),
        prepared.total_lines,
        viewport.start_line,
        viewport.partial_skip_rows,
        viewport.top_row,
        viewport.bottom_row,
        prepared.projection_visual_rows,
        prepared.projection_resume_bytes,
        prepared.projection_start_flow_offset,
    );
    defer rendered_rows.deinit(alloc);

    applyRenderedRowsToSelection(&prepared.selection, &rendered_rows);
    try updatePreparedRowProvenance(alloc, prepared, &rendered_rows);
    prepared.cursor = calculateViewportCursor(
        self.layout,
        viewport.bottom_row,
        prepared.total_lines,
        viewport.start_line,
        rendered_rows.replaceable_line_index,
        rendered_rows.replaceable_start_row,
        rendered_rows.last_visible_line,
        rendered_rows.last_visible_row,
        rendered_rows.last_line_is_folded,
        viewport.top_row,
        prepared.projection_ends_with_newline orelse
            prepared.transcript_ends_with_newline,
        self.notebook.replaceable_last_line,
        self.replaceable_row,
    );

    debug_trace.logf(
        "render",
        "viewport_prepared cursor={d},{d} last_visible_row={d} replaceable_row={d} reserved_rows={d}",
        .{ prepared.cursor.cursor_row, prepared.cursor.cursor_col, rendered_rows.last_visible_row, prepared.cursor.replaceable_row, @as(u16, 0) },
    );
}

fn updatePreparedRowProvenance(
    alloc: Allocator,
    prepared: *PreparedTranscriptSurfacePaint,
    rendered_rows: *const RenderedTranscriptRows,
) !void {
    prepared.row_provenance.clearRetainingCapacity();
    const line_provenance = prepared.lineProvenance();
    if (line_provenance.len == 0) return;

    for (rendered_rows.rows.items) |rendered| {
        const source = if (rendered.line_index < line_provenance.len)
            line_provenance[rendered.line_index]
        else
            .unattributed;
        var offset: u16 = 0;
        while (offset < rendered.rows_painted) : (offset += 1) {
            try prepared.row_provenance.append(alloc, .{
                .row = rendered.row + offset,
                .source = source,
            });
        }
    }
}

pub fn reprojectPreparedTranscriptForVisualOffset(
    alloc: Allocator,
    layout: types.Layout,
    prepared: *PreparedTranscriptSurfacePaint,
    area: render_engine.frame_layout.FrameRect,
    visual_offset: u32,
) !void {
    if (prepared.selection.split_active or
        prepared.use_selected or
        area.isEmpty() or
        area.top == 0 or
        area.bottom > layout.content_bottom)
    {
        return error.InvalidTranscriptTransition;
    }

    prepared.projection_visual_rows = null;
    prepared.projection_ends_with_newline = null;
    prepared.projection_cursor = null;
    try replacePreparedProjectionResumeBytes(
        alloc,
        prepared,
        layout.cols,
        visual_offset,
    );
    const remaining_visual_rows =
        projectionRemainingVisualRows(prepared, visual_offset) orelse
        return error.InvalidTranscriptTransition;
    if (remaining_visual_rows > area.height()) {
        return error.InvalidTranscriptTransition;
    }

    const start = sourceStartPosition(prepared, visual_offset) orelse
        return error.InvalidTranscriptTransition;

    prepared.selection.top_row = area.top;
    prepared.selection.bottom_row = area.bottom;
    prepared.selection.start_line = start.line;
    prepared.selection.partial_skip_rows = start.intra_line_rows;
    prepared.selection.last_visible_row = 0;
    prepared.selection.last_visible_row_blank = false;
    prepared.selection.replaceable_start_row = area.top;

    if (prepared.total_lines == 0) {
        if (visual_offset != 0) return error.InvalidTranscriptTransition;
        prepared.cursor = .{
            .cursor_row = area.top,
            .cursor_col = 1,
            .replaceable_row = prepared.replaceable_row,
        };
        return;
    }

    const render_context = .{
        .layout = layout,
        .notebook = .{
            .replaceable_last_line = prepared.replaceable_last_line,
            .replaceable_start = prepared.replaceable_start,
        },
        .replaceable_row = prepared.replaceable_row,
    };
    try refreshPreparedTranscriptState(
        &render_context,
        alloc,
        prepared,
    );
    if (prepared.selection.last_visible_row > area.bottom) {
        return error.InvalidTranscriptTransition;
    }
}

const PreparedTranscriptProjection = struct {
    flow_end: ?usize,
};

pub fn preparedTranscriptStagedFlowEndExactness(
    prepared: *const PreparedTranscriptSurfacePaint,
    cols: u16,
    area: render_engine.frame_layout.FrameRect,
    visual_offset: u32,
) ?bool {
    if (prepared.selection.split_active or
        prepared.use_selected or
        area.isEmpty() or
        area.top == 0)
    {
        return null;
    }
    const remaining_visual_rows =
        projectionRemainingVisualRows(prepared, visual_offset) orelse return null;
    const projection_rows = @min(
        remaining_visual_rows,
        @as(u32, area.height()),
    );
    if (projection_rows == 0) return null;
    const boundary = preparedProjectionBoundary(
        prepared,
        cols,
        visual_offset + projection_rows,
    ) orelse return null;
    return boundary.flow_end != null;
}

pub fn preparedTranscriptFlowOffsetForVisualOffset(
    prepared: *const PreparedTranscriptSurfacePaint,
    cols: u16,
    visual_offset: u32,
) ?usize {
    const boundary = preparedProjectionBoundary(
        prepared,
        cols,
        visual_offset,
    ) orelse return null;
    return boundary.flow_end;
}

pub fn stagePreparedTranscriptForVisualOffset(
    alloc: Allocator,
    layout: types.Layout,
    prepared: *PreparedTranscriptSurfacePaint,
    area: render_engine.frame_layout.FrameRect,
    visual_offset: u32,
) !PreparedTranscriptProjection {
    if (prepared.selection.split_active or
        prepared.use_selected or
        area.isEmpty() or
        area.top == 0 or
        area.bottom > layout.content_bottom)
    {
        return error.InvalidTranscriptTransition;
    }

    const remaining_visual_rows =
        projectionRemainingVisualRows(prepared, visual_offset) orelse
        return error.InvalidTranscriptTransition;
    const projection_rows = @min(
        remaining_visual_rows,
        @as(u32, area.height()),
    );
    if (projection_rows == 0) return error.InvalidTranscriptTransition;
    const visual_end = visual_offset + projection_rows;

    const start = sourceStartPosition(prepared, visual_offset) orelse
        return error.InvalidTranscriptTransition;
    if (start.line == prepared.sourceVisualRows().len) {
        return error.InvalidTranscriptTransition;
    }

    const boundary = preparedProjectionBoundary(prepared, layout.cols, visual_end) orelse
        return error.InvalidTranscriptTransition;
    try replacePreparedProjectionResumeBytes(
        alloc,
        prepared,
        layout.cols,
        visual_offset,
    );
    prepared.projection_area = area;
    prepared.projection_visual_rows = @intCast(projection_rows);
    prepared.projection_ends_with_newline = boundary.line_terminated;
    prepared.projection_cursor = null;
    prepared.selection.top_row = area.top;
    prepared.selection.bottom_row = area.bottom;
    prepared.selection.start_line = start.line;
    prepared.selection.partial_skip_rows = start.intra_line_rows;
    prepared.selection.line_count = prepared.sourceVisibleLines().len;
    prepared.selection.last_visible_row = 0;
    prepared.selection.last_visible_row_blank = false;
    prepared.selection.replaceable_start_row = area.top;

    const render_context = .{
        .layout = layout,
        .notebook = .{
            .replaceable_last_line = prepared.replaceable_last_line,
            .replaceable_start = prepared.replaceable_start,
        },
        .replaceable_row = prepared.replaceable_row,
    };
    try refreshPreparedTranscriptState(
        &render_context,
        alloc,
        prepared,
    );
    if (prepared.selection.last_visible_row > area.bottom) {
        return error.InvalidTranscriptTransition;
    }
    if (remaining_visual_rows > projection_rows and
        prepared.selection.last_visible_row < layout.rows)
    {
        prepared.cursor = .{
            .cursor_row = prepared.selection.last_visible_row + 1,
            .cursor_col = 1,
            .replaceable_row = prepared.cursor.replaceable_row,
        };
        prepared.projection_cursor = prepared.cursor;
    }
    return .{
        .flow_end = boundary.flow_end,
    };
}

const PreparedProjectionBoundary = struct {
    flow_end: ?usize,
    line_terminated: bool,
};

const PreparedControlBoundary = struct {
    resume_bytes: []u8 = &.{},
    steady_bytes: []u8 = &.{},
    cursor_col: u16 = 1,
    pending_wrap: bool = false,

    pub fn deinit(self: *PreparedControlBoundary, alloc: Allocator) void {
        if (self.resume_bytes.len > 0) alloc.free(self.resume_bytes);
        if (self.steady_bytes.len > 0) alloc.free(self.steady_bytes);
    }
};

/// What a grid that reads the transcript's own bytes does with a link or a
/// cell's marks past the engine's limits: it drops them, as a terminal shows
/// them, so a long link or a mark flood in the transcript never ends a
/// resize, a scroll, or a reset.
const transcript_over_limit = .drop;

/// A one-row grid that reads the transcript's own bytes and applies each
/// byte at once. The caller owns it.
fn transcriptStateGrid(alloc: Allocator, cols: u16) !vt_emulator.Grid {
    var state = try vt_emulator.Grid.init(alloc, cols, 1);
    state.defer_sync_updates = false;
    state.over_limit = transcript_over_limit;
    return state;
}

fn prepareControlBoundary(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    raw_offset: usize,
) !PreparedControlBoundary {
    return prepareControlBoundaryInterruptible(alloc, bytes, cols, raw_offset, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn prepareControlBoundaryInterruptible(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    raw_offset: usize,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !PreparedControlBoundary {
    if (raw_offset > bytes.len) return error.InvalidTranscriptTransition;

    var state = try transcriptStateGrid(alloc, cols);
    defer state.deinit();
    if (!try tryFeedControlOnlyPrefix(&state, bytes[0..raw_offset], checkpoint)) {
        try feedStateInterruptible(&state, bytes[0..raw_offset], checkpoint);
    }
    if (!state.atControlSequenceBoundary()) {
        return error.InvalidTranscriptTransition;
    }

    return captureControlBoundary(alloc, &state);
}

fn prepareControlBoundaryFullForOracle(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    raw_offset: usize,
) !PreparedControlBoundary {
    if (raw_offset > bytes.len) return error.InvalidTranscriptTransition;
    var state = try transcriptStateGrid(alloc, cols);
    defer state.deinit();
    try state.feed(bytes[0..raw_offset]);
    if (!state.atControlSequenceBoundary()) {
        return error.InvalidTranscriptTransition;
    }
    return captureControlBoundary(alloc, &state);
}

/// Fast path for computing the presentation boundary (SGR + OSC-8 + cursor
/// column/pending_wrap) at the end of `slice` when `state` starts at a control
/// sequence boundary. Everything before the last `\n` only affects the final
/// presentation state through SGR (`CSI ... m`) and OSC (`ESC ] ... BEL/ST`)
/// sequences because `\n` resets `cursor_col = 1` and `pending_wrap = false`
/// on a one-row `transcriptStateGrid`. Returns `false` if any other escape
/// sequence appears before the last `\n`, letting the caller fall back to a
/// full VT feed.
fn tryFeedControlOnlyPrefix(
    state: *vt_emulator.Grid,
    slice: []const u8,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !bool {
    if (!state.atControlSequenceBoundary()) return false;
    const last_nl = std.mem.findScalarLast(u8, slice, '\n') orelse return false;
    const prefix = slice[0..last_nl];
    if (prefix.len < 512) return false;

    // Validate all ESC sequences in `prefix` before mutating `state`, so a
    // fallback never sees a partially mutated state.
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, prefix, pos, 0x1b)) |esc| {
        const seq_end = controlOnlySequenceEnd(prefix, esc) orelse return false;
        pos = seq_end;
    }

    pos = 0;
    while (std.mem.findScalarPos(u8, prefix, pos, 0x1b)) |esc| {
        const seq_end = controlOnlySequenceEnd(prefix, esc).?;
        try build_checkpoint.consume(checkpoint, seq_end - pos);
        try state.feed(prefix[esc..seq_end]);
        pos = seq_end;
    }
    try build_checkpoint.consume(checkpoint, last_nl - pos + 1);
    try state.feed("\n");
    try feedStateInterruptible(state, slice[last_nl + 1 ..], checkpoint);
    return true;
}

/// If `bytes[esc..]` starts a complete SGR (`ESC [ ... m`) or OSC (`ESC ] ...
/// BEL` / `ESC ] ... ESC \`) sequence that neither reads nor depends on cursor
/// position or cell contents, returns the index right after it.
fn controlOnlySequenceEnd(bytes: []const u8, esc: usize) ?usize {
    if (esc + 1 >= bytes.len) return null;
    switch (bytes[esc + 1]) {
        '[' => {
            var i = esc + 2;
            while (i < bytes.len) : (i += 1) {
                const b = bytes[i];
                if (b >= 0x40 and b <= 0x7e) {
                    return if (b == 'm') i + 1 else null;
                }
                if (b < 0x20 or b > 0x3f) return null;
            }
            return null;
        },
        ']' => {
            var i = esc + 2;
            while (i < bytes.len) : (i += 1) {
                const b = bytes[i];
                if (b == 0x07) return i + 1;
                if (b == 0x18 or b == 0x1a) return null;
                if (b == 0x1b) {
                    if (i + 1 < bytes.len and bytes[i + 1] == '\\') return i + 2;
                    return null;
                }
            }
            return null;
        },
        else => return null,
    }
}

/// The bytes a state grid reads between two polls for input.
const state_feed_chunk_bytes: usize = 4096;

/// Feeds `bytes` to a state grid, polling `checkpoint` for input after each
/// chunk. The grid reads a sequence split between chunks as it reads one
/// split between two terminal reads.
fn feedStateInterruptible(
    state: *vt_emulator.Grid,
    bytes: []const u8,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    if (checkpoint == null) return state.feed(bytes);
    var start: usize = 0;
    while (start < bytes.len) {
        const end = @min(bytes.len, start + state_feed_chunk_bytes);
        try state.feed(bytes[start..end]);
        try build_checkpoint.consume(checkpoint, end - start);
        start = end;
    }
}

/// The emulator's presentation state after `bytes[0..raw_offset]`. When
/// `known` lies at or before `raw_offset` it resumes there and feeds only the
/// bytes after it; the caller guarantees `bytes[0..known.offset]` are the
/// bytes `known` was computed from. Caller owns the result.
pub fn controlBoundaryAt(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    raw_offset: usize,
    known: ?KnownControlBoundary,
) !PreparedControlBoundary {
    return controlBoundaryAtInterruptible(alloc, bytes, cols, raw_offset, known, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

/// `controlBoundaryAt`, polling `checkpoint` for input while it feeds:
/// `error.InputPending` when input waits.
pub fn controlBoundaryAtInterruptible(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    raw_offset: usize,
    known: ?KnownControlBoundary,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !PreparedControlBoundary {
    const from = if (known) |value| if (value.offset <= raw_offset) value else null else null;
    var boundary = if (from) |value|
        try advanceControlBoundary(alloc, bytes, cols, value, raw_offset, checkpoint)
    else
        try prepareControlBoundaryInterruptible(alloc, bytes, cols, raw_offset, checkpoint);
    errdefer boundary.deinit(alloc);
    if (source_preparation.prefix_oracle and from != null) {
        try checkControlBoundaryAgainstFull(bytes, cols, raw_offset, &boundary);
    }
    return boundary;
}

/// The control boundary at `raw_offset`, from one known at an earlier offset
/// of the same bytes: restores it and feeds only `bytes[known.offset..raw_offset]`.
fn advanceControlBoundary(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    known: KnownControlBoundary,
    raw_offset: usize,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !PreparedControlBoundary {
    if (known.offset > raw_offset or raw_offset > bytes.len) return error.InvalidTranscriptTransition;

    var state = try transcriptStateGrid(alloc, cols);
    defer state.deinit();
    try state.restorePresentationBoundary(
        known.boundary.resume_bytes,
        known.boundary.cursor_col,
        known.boundary.pending_wrap,
    );
    if (!try tryFeedControlOnlyPrefix(&state, bytes[known.offset..raw_offset], checkpoint)) {
        try feedStateInterruptible(&state, bytes[known.offset..raw_offset], checkpoint);
    }
    if (!state.atControlSequenceBoundary()) {
        return error.InvalidTranscriptTransition;
    }

    return captureControlBoundary(alloc, &state);
}

/// The state a full feed of a flow's first bytes gives, which the oracles
/// compare each resumed state with. Its bytes belong to `oracle_feeds`.
const OracleFeed = struct {
    resume_bytes: []const u8,
    steady_bytes: []const u8,
    cursor_col: u16,
    pending_wrap: bool,
};

/// A flow's first bytes, by two hashes of them, their length and the width,
/// and whether the grid that feeds them keeps colors
/// (`vt_emulator.colors_enabled`).
const OracleFeedKey = struct {
    hash: u64,
    check: u64,
    len: usize,
    cols: u16,
    colors_enabled: bool,
};

/// The full feeds the oracles made, for the test run (test builds only). A
/// full feed depends only on the bytes it feeds and the width, so the same
/// bytes give the same state, and each resumed state is still compared with
/// it; only the feed is not made again. Two prefixes with the same key
/// would give one of them the other's state, and the compare would then fail
/// the test, not pass it.
var oracle_feeds: std.AutoHashMapUnmanaged(OracleFeedKey, OracleFeed) = .empty;
var oracle_feed_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var oracle_feed_lock: std.Io.Mutex = .init;

/// The state a full feed of `bytes[0..raw_offset]` at `cols` gives, fed
/// once per test run.
fn oracleFullFeed(bytes: []const u8, cols: u16, raw_offset: usize) !OracleFeed {
    if (raw_offset > bytes.len) return error.InvalidTranscriptTransition;
    const prefix = bytes[0..raw_offset];
    const key: OracleFeedKey = .{
        .hash = std.hash.Wyhash.hash(0, prefix),
        .check = std.hash.Wyhash.hash(0x9e3779b97f4a7c15, prefix),
        .len = raw_offset,
        .cols = cols,
        .colors_enabled = vt_emulator.colors_enabled,
    };
    oracle_feed_lock.lockUncancelable(io_mod.getIo());
    defer oracle_feed_lock.unlock(io_mod.getIo());
    if (oracle_feeds.get(key)) |feed| return feed;
    // The feed allocates from its own arena, not the caller's allocator, so
    // a test that counts or fails the caller's allocations sees the same
    // ones whether the feed was made before or not.
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    const counted = vt_emulator.test_fed_bytes;
    defer vt_emulator.test_fed_bytes = counted;
    const full = try prepareControlBoundaryFullForOracle(scratch.allocator(), bytes, cols, raw_offset);
    const arena = oracle_feed_arena.allocator();
    const feed: OracleFeed = .{
        .resume_bytes = try arena.dupe(u8, full.resume_bytes),
        .steady_bytes = try arena.dupe(u8, full.steady_bytes),
        .cursor_col = full.cursor_col,
        .pending_wrap = full.pending_wrap,
    };
    try oracle_feeds.put(std.heap.page_allocator, key, feed);
    return feed;
}

/// The oracle for an advanced boundary: feeds the whole prefix and compares.
/// A mismatch fails a test; otherwise the full boundary wins.
fn checkControlBoundaryAgainstFull(
    bytes: []const u8,
    cols: u16,
    raw_offset: usize,
    advanced: *const PreparedControlBoundary,
) !void {
    const full = try oracleFullFeed(bytes, cols, raw_offset);
    if (std.mem.eql(u8, full.resume_bytes, advanced.resume_bytes) and
        std.mem.eql(u8, full.steady_bytes, advanced.steady_bytes) and
        full.cursor_col == advanced.cursor_col and
        full.pending_wrap == advanced.pending_wrap) return;
    debug_trace.logf(
        "render",
        "control boundary oracle mismatch offset={d} full_resume={d} advanced_resume={d} full_col={d} advanced_col={d}",
        .{ raw_offset, full.resume_bytes.len, advanced.resume_bytes.len, full.cursor_col, advanced.cursor_col },
    );
    return error.TranscriptOracleMismatch;
}

fn captureControlBoundary(
    alloc: Allocator,
    state: *const vt_emulator.Grid,
) !PreparedControlBoundary {
    var resume_writer: std.Io.Writer.Allocating = .init(alloc);
    defer resume_writer.deinit();
    try state.writePresentationResume(&resume_writer.writer);

    var steady_writer: std.Io.Writer.Allocating = .init(alloc);
    defer steady_writer.deinit();
    try state.writePresentationSteady(&steady_writer.writer);

    var result = PreparedControlBoundary{
        .cursor_col = state.cursor_col,
        .pending_wrap = state.pending_wrap,
    };
    errdefer result.deinit(alloc);
    if (resume_writer.written().len > 0) {
        result.resume_bytes = try resume_writer.toOwnedSlice();
    }
    if (steady_writer.written().len > 0) {
        result.steady_bytes = try steady_writer.toOwnedSlice();
    }
    return result;
}

pub const TranscriptDocumentControlCursor = struct {
    state: vt_emulator.Grid,
    bytes: []const u8,
    raw_offset: usize = 0,

    pub fn init(
        alloc: Allocator,
        bytes: []const u8,
        cols: u16,
    ) !TranscriptDocumentControlCursor {
        return .{
            .state = try transcriptStateGrid(alloc, cols),
            .bytes = bytes,
        };
    }

    pub fn deinit(self: *TranscriptDocumentControlCursor) void {
        self.state.deinit();
        self.* = undefined;
    }

    pub fn prepareAppendBytes(
        self: *TranscriptDocumentControlCursor,
        alloc: Allocator,
        raw_start: usize,
        raw_end: usize,
        close_endpoint: bool,
    ) ![]u8 {
        if (raw_start < self.raw_offset or raw_start > raw_end or raw_end > self.bytes.len) {
            return error.InvalidTranscriptTransition;
        }

        try self.state.feed(self.bytes[self.raw_offset..raw_start]);
        if (!self.state.atControlSequenceBoundary()) {
            return error.InvalidTranscriptTransition;
        }
        var start = try captureControlBoundary(alloc, &self.state);
        defer start.deinit(alloc);

        try self.state.feed(self.bytes[raw_start..raw_end]);
        self.raw_offset = raw_end;
        if (!self.state.atControlSequenceBoundary()) {
            return error.InvalidTranscriptTransition;
        }
        var end = if (close_endpoint)
            try captureControlBoundary(alloc, &self.state)
        else
            PreparedControlBoundary{};
        defer end.deinit(alloc);

        return assembleTranscriptDocumentAppendBytes(
            alloc,
            self.bytes[raw_start..raw_end],
            start,
            end,
        );
    }
};

fn assembleTranscriptDocumentAppendBytes(
    alloc: Allocator,
    raw_bytes: []const u8,
    start: PreparedControlBoundary,
    end: PreparedControlBoundary,
) ![]u8 {
    if (start.resume_bytes.len == 0 and
        end.steady_bytes.len == 0 and
        std.mem.findScalar(u8, raw_bytes, '\n') == null)
    {
        return &.{};
    }

    const parts = [_][]const u8{
        start.resume_bytes,
        raw_bytes,
        end.steady_bytes,
    };
    var extra_carriage_returns: usize = 0;
    var previous_was_carriage_return = false;
    for (parts) |part| {
        for (part) |byte| {
            if (byte == '\n' and !previous_was_carriage_return) {
                extra_carriage_returns += 1;
            }
            previous_was_carriage_return = byte == '\r';
        }
    }
    const result = try alloc.alloc(
        u8,
        start.resume_bytes.len + raw_bytes.len + end.steady_bytes.len +
            extra_carriage_returns,
    );
    var offset: usize = 0;
    previous_was_carriage_return = false;
    for (parts) |part| {
        for (part) |byte| {
            if (byte == '\n' and !previous_was_carriage_return) {
                result[offset] = '\r';
                offset += 1;
            }
            result[offset] = byte;
            offset += 1;
            previous_was_carriage_return = byte == '\r';
        }
    }
    return result;
}

fn replacePreparedProjectionResumeBytes(
    alloc: Allocator,
    prepared: *PreparedTranscriptSurfacePaint,
    cols: u16,
    visual_offset: u32,
) !void {
    const boundary = preparedProjectionBoundary(prepared, cols, visual_offset) orelse
        return error.InvalidTranscriptTransition;
    try replacePreparedProjectionResumeBytesForFlowOffset(
        alloc,
        prepared,
        cols,
        boundary.flow_end,
    );
}

fn replacePreparedProjectionResumeBytesForFlowOffset(
    alloc: Allocator,
    prepared: *PreparedTranscriptSurfacePaint,
    cols: u16,
    flow_offset: ?usize,
) !void {
    if (flow_offset) |offset| {
        if (prepared.projection_resume_flow_offset) |resolved_offset| {
            if (resolved_offset == offset) return;
        }
        if (projectionResumeBase(prepared, offset)) |base| {
            var advanced = try advanceControlBoundary(
                alloc,
                prepared.bytes,
                cols,
                base,
                offset,
                null,
            );
            defer advanced.deinit(alloc);
            if (source_preparation.prefix_oracle) {
                try checkControlBoundaryAgainstFull(prepared.bytes, cols, offset, &advanced);
            }
            if (prepared.projection_resume_bytes.len > 0) {
                alloc.free(prepared.projection_resume_bytes);
            }
            prepared.projection_resume_bytes = advanced.resume_bytes;
            advanced.resume_bytes = &.{};
            prepared.projection_resume_flow_offset = offset;
            prepared.projection_resume_cursor_col = advanced.cursor_col;
            prepared.projection_resume_pending_wrap = advanced.pending_wrap;
            return;
        }
    }

    var control = if (flow_offset) |offset|
        try prepareControlBoundary(alloc, prepared.bytes, cols, offset)
    else
        PreparedControlBoundary{};
    defer control.deinit(alloc);

    const resume_bytes = control.resume_bytes;
    control.resume_bytes = &.{};
    if (prepared.projection_resume_bytes.len > 0) {
        alloc.free(prepared.projection_resume_bytes);
    }
    prepared.projection_resume_bytes = resume_bytes;
    prepared.projection_resume_flow_offset = null;
    prepared.projection_resume_cursor_col = 1;
    prepared.projection_resume_pending_wrap = false;
}

pub const PresentationBoundary = struct {
    resume_bytes: []const u8 = &.{},
    cursor_col: u16 = 1,
    pending_wrap: bool = false,
};

/// A known presentation state at or before `flow_offset`: the resolved resume
/// or the seed, whichever is later.
fn projectionResumeBase(prepared: *const PreparedTranscriptSurfacePaint, flow_offset: usize) ?KnownControlBoundary {
    var base: ?KnownControlBoundary = null;
    if (prepared.projection_resume_flow_offset) |resolved_offset| {
        if (resolved_offset <= flow_offset) base = .{
            .offset = resolved_offset,
            .boundary = .{
                .resume_bytes = prepared.projection_resume_bytes,
                .cursor_col = prepared.projection_resume_cursor_col,
                .pending_wrap = prepared.projection_resume_pending_wrap,
            },
        };
    }
    if (prepared.projection_seed) |seed| {
        const seed_is_later = if (base) |resolved| seed.flow_offset > resolved.offset else true;
        if (seed.flow_offset <= flow_offset and seed_is_later) base = .{
            .offset = seed.flow_offset,
            .boundary = .{
                .resume_bytes = seed.resume_bytes,
                .cursor_col = seed.cursor_col,
                .pending_wrap = seed.pending_wrap,
            },
        };
    }
    return base;
}

pub fn seedPreparedPresentationBoundary(
    alloc: Allocator,
    prepared: *PreparedTranscriptSurfacePaint,
    flow_offset: usize,
    boundary: PresentationBoundary,
) !void {
    const owned = try alloc.dupe(u8, boundary.resume_bytes);
    if (prepared.projection_seed) |seed| seed.deinit(alloc);
    prepared.projection_seed = .{
        .flow_offset = flow_offset,
        .resume_bytes = owned,
        .cursor_col = boundary.cursor_col,
        .pending_wrap = boundary.pending_wrap,
    };
}

/// The presentation state after the first `offset` bytes of a flow, computed
/// earlier for these same bytes at the same width.
pub const KnownControlBoundary = struct {
    offset: usize,
    boundary: PresentationBoundary,
};

/// Where a frame keeps its screen proof once a reader measured it. The
/// readers see the paint as const, so the paint holds a pointer to it.
pub const FrameProofCell = struct {
    alloc: Allocator,
    measured: bool = false,
    oom: bool = false,
    proof: ?MeasuredScreenProof = null,

    pub fn create(alloc: Allocator) !*FrameProofCell {
        const cell = try alloc.create(FrameProofCell);
        cell.* = .{ .alloc = alloc };
        return cell;
    }

    /// Forgets the proof, so the next reader measures it again.
    pub fn clear(self: *FrameProofCell) void {
        if (self.proof) |*proof| proof.deinit(self.alloc);
        self.proof = null;
        self.measured = false;
        self.oom = false;
    }

    pub fn destroy(self: *FrameProofCell) void {
        self.clear();
        self.alloc.destroy(self);
    }
};

/// How many screen rows from `area_top` hold the visual rows of `flow` from
/// `first_row` at `cols` columns, at most `max_rows` (`run`), with the
/// presentation state at `first_row` (`state`), as the runtime measured them
/// for one frame. Owns the state's resume bytes.
const MeasuredScreenProof = struct {
    flow: []const u8,
    first_row: u32,
    area_top: u16,
    max_rows: u16,
    cols: u16,
    run: u16,
    state: ?KnownControlBoundary = null,

    pub fn deinit(self: *MeasuredScreenProof, alloc: Allocator) void {
        if (self.state) |state| if (state.boundary.resume_bytes.len > 0) alloc.free(state.boundary.resume_bytes);
        self.* = undefined;
    }

    /// The run this proof gives for the same rows with at most `max_rows`
    /// of them, or null when it measured other rows. Fewer rows of the same
    /// wire are the first rows of the same grid, so the run is the measured
    /// one, cut to `max_rows`.
    pub fn runFor(self: MeasuredScreenProof, flow: []const u8, first_row: u32, area_top: u16, max_rows: u16, cols: u16) ?u16 {
        if (flow.ptr != self.flow.ptr or flow.len != self.flow.len) return null;
        if (first_row != self.first_row or area_top != self.area_top or cols != self.cols) return null;
        if (max_rows > self.max_rows) return null;
        return @min(self.run, max_rows);
    }
};

test "an append resumed from a known boundary equals one from the whole flow" {
    const alloc = std.testing.allocator;
    // Colors that span lines, an open hyperlink, wide runes that wrap at a
    // narrow width, and a line exactly as wide as the terminal (pending wrap).
    const flow = "\x1b[1;38;5;81mbold blue\nstill blue\x1b[0m plain\n" ++
        "\x1b]8;id=fx-7;https://example.com\x1b\\link text\n more link\x1b]8;;\x1b\\ after\n" ++
        "\xe7\x95\x8c\xe7\x95\x8c\xe7\x95\x8c\xe7\x95\x8c caf\xc3\xa9 \xe7\x95\x8c\n" ++
        "0123456789\x1b[7mreversed\x1b[27m\n0123456789\n" ++
        "\x1b[3mitalic\nwrapped across rows and rows and rows\x1b[0m tail";
    var compared: usize = 0;
    for ([_]u16{ 10, 13, 80 }) |cols| {
        var known_at: usize = 0;
        while (known_at <= flow.len) : (known_at += 3) {
            var known = prepareControlBoundary(alloc, flow, cols, known_at) catch |err| switch (err) {
                error.InvalidTranscriptTransition => continue,
                else => return err,
            };
            defer known.deinit(alloc);
            var raw_start = known_at;
            while (raw_start <= flow.len) : (raw_start += 5) {
                const raw_end = @min(flow.len, raw_start + 17);
                var full = prepareTranscriptDocumentAppendForTest(alloc, flow, cols, raw_start, raw_end, true) catch |err| switch (err) {
                    error.InvalidTranscriptTransition => continue,
                    else => return err,
                };
                defer full.deinit(alloc);
                var start = try controlBoundaryAt(alloc, flow, cols, raw_start, .{
                    .offset = known_at,
                    .boundary = .{ .resume_bytes = known.resume_bytes, .cursor_col = known.cursor_col, .pending_wrap = known.pending_wrap },
                });
                defer start.deinit(alloc);
                var resumed = try prepareResumeDocumentAppend(alloc, flow, cols, raw_start, raw_end, true, .{
                    .resume_bytes = start.resume_bytes,
                    .cursor_col = start.cursor_col,
                    .pending_wrap = start.pending_wrap,
                }, true);
                defer resumed.deinit(alloc);
                try std.testing.expectEqualStrings(full.bytes, resumed.bytes);
                try std.testing.expectEqualStrings(full.endpoint_resume_bytes, resumed.endpoint_resume_bytes);
                try std.testing.expectEqual(full.start_pending_wrap, resumed.start_pending_wrap);
                try std.testing.expectEqual(full.endpoint_pending_wrap, resumed.endpoint_pending_wrap);
                try std.testing.expectEqual(full.endpoint_cursor_col, resumed.endpoint_cursor_col);
                compared += 1;
            }
        }
    }
    try std.testing.expect(compared > 500);
}

test "a projection resume advances from the later known state at or before its offset" {
    const alloc = std.testing.allocator;
    var prepared = PreparedTranscriptSurfacePaint{
        .selection = .{ .top_row = 1, .bottom_row = 1, .start_line = 0, .partial_skip_rows = 0, .line_count = 0 },
    };
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(?KnownControlBoundary, null), projectionResumeBase(&prepared, 40));

    prepared.projection_resume_bytes = try alloc.dupe(u8, "\x1b[1m");
    prepared.projection_resume_flow_offset = 10;
    prepared.projection_resume_cursor_col = 3;
    const resolved = projectionResumeBase(&prepared, 40).?;
    try std.testing.expectEqual(@as(usize, 10), resolved.offset);
    try std.testing.expectEqualStrings("\x1b[1m", resolved.boundary.resume_bytes);
    try std.testing.expectEqual(@as(u16, 3), resolved.boundary.cursor_col);

    try seedPreparedPresentationBoundary(alloc, &prepared, 20, .{ .resume_bytes = "\x1b[4m", .pending_wrap = true });
    const seeded = projectionResumeBase(&prepared, 40).?;
    try std.testing.expectEqual(@as(usize, 20), seeded.offset);
    try std.testing.expectEqualStrings("\x1b[4m", seeded.boundary.resume_bytes);
    try std.testing.expect(seeded.boundary.pending_wrap);

    try std.testing.expectEqual(@as(usize, 10), projectionResumeBase(&prepared, 15).?.offset);
    try std.testing.expectEqual(@as(?KnownControlBoundary, null), projectionResumeBase(&prepared, 5));

    prepared.projection_resume_flow_offset = 30;
    try std.testing.expectEqual(@as(usize, 30), projectionResumeBase(&prepared, 40).?.offset);
}

test "document append preparation emits terminal-ready newlines" {
    const cases = [_]struct {
        input: []const u8,
        expected: []const u8,
    }{
        .{ .input = "one\ntwo\n", .expected = "one\r\ntwo\r\n" },
        .{ .input = "one\r\ntwo\r", .expected = "one\r\ntwo\r" },
    };
    for (cases) |case| {
        var prepared = try prepareTranscriptDocumentAppendForTest(
            std.testing.allocator,
            case.input,
            80,
            0,
            case.input.len,
            false,
        );
        defer prepared.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.expected, prepared.bytes);
    }

    var prepared = try prepareTranscriptDocumentAppendForTest(
        std.testing.allocator,
        "no newline",
        80,
        0,
        "no newline".len,
        false,
    );
    defer prepared.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), prepared.bytes.len);
}

test "document append preparation preserves presentation boundaries" {
    const open = "\x1b]8;id=fx-42;https://example.com\x1b\\";
    const raw = "old\nnew";
    const close = "\x1b]8;;\x1b\\";
    const source = open ++ raw ++ close;
    var prepared = try prepareTranscriptDocumentAppendForTest(
        std.testing.allocator,
        source,
        80,
        open.len,
        open.len + raw.len,
        true,
    );
    defer prepared.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(open ++ "old\r\nnew" ++ close, prepared.bytes);
}

pub const PreparedResumeDocumentAppend = struct {
    bytes: []u8 = &.{},
    document_len: usize = 0,
    start_pending_wrap: bool = false,
    endpoint_resume_bytes: []u8 = &.{},
    endpoint_pending_wrap: bool = false,
    endpoint_cursor_col: u16 = 1,
    checkpoint_resume_bytes: []u8 = &.{},
    checkpoint_pending_wrap: bool = false,
    checkpoint_cursor_col: u16 = 1,
    checkpoint_captured: bool = false,
    skip: ?render_engine.frame_scroll_plan.DocumentSkip = null,

    pub fn document(self: PreparedResumeDocumentAppend) []const u8 {
        return self.bytes[0..self.document_len];
    }

    pub fn deinit(self: *PreparedResumeDocumentAppend, alloc: Allocator) void {
        if (self.bytes.len > 0) alloc.free(self.bytes);
        if (self.endpoint_resume_bytes.len > 0) alloc.free(self.endpoint_resume_bytes);
        if (self.checkpoint_resume_bytes.len > 0) alloc.free(self.checkpoint_resume_bytes);
        self.* = undefined;
    }
};

const ResumeDocumentAppendOptions = struct {
    /// Optional raw byte offset inside `(raw_start, raw_end)` where the caller
    /// wants the presentation boundary snapshotted (e.g. the new viewport top)
    /// so the next frame's screen proof starts there without re-feeding.
    checkpoint_offset: ?usize = null,
    /// Optional raw byte offset inside `(raw_start, raw_end)` ending the
    /// scrolled-off prefix that `DocumentSkip` may omit from downstream VT grids.
    skip_end_raw: ?usize = null,
    /// Terminal height required to guarantee the rows after `skip_end_raw`
    /// scroll every skipped row off the screen.
    screen_rows: ?u16 = null,
};

pub fn prepareResumeDocumentAppend(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    raw_start: usize,
    raw_end: usize,
    close_endpoint: bool,
    start: PresentationBoundary,
    materialize_bytes: bool,
) !PreparedResumeDocumentAppend {
    return prepareResumeDocumentAppendWithOptions(
        alloc,
        bytes,
        cols,
        raw_start,
        raw_end,
        close_endpoint,
        start,
        materialize_bytes,
        .{},
    );
}

fn canStartAppendSkip(state: vt_emulator.Grid) bool {
    return state.appliesNextByteAtOnce() and
        state.cursor_col == 1 and
        !state.pending_wrap and
        state.autowrap and
        state.current_style.eql(.{}) and
        state.active_hyperlink_params.len == 0;
}

pub fn prepareResumeDocumentAppendWithOptions(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    raw_start: usize,
    raw_end: usize,
    close_endpoint: bool,
    start: PresentationBoundary,
    materialize_bytes: bool,
    options: ResumeDocumentAppendOptions,
) !PreparedResumeDocumentAppend {
    if (raw_start > raw_end or raw_end > bytes.len) {
        return error.InvalidTranscriptTransition;
    }

    var state = try transcriptStateGrid(alloc, cols);
    defer state.deinit();
    try state.restorePresentationBoundary(
        start.resume_bytes,
        start.cursor_col,
        start.pending_wrap,
    );

    const checkpoint_target: ?usize = if (options.checkpoint_offset) |offset|
        if (offset > raw_start and offset < raw_end) offset else null
    else
        null;
    const skip_end_target: ?usize = if (materialize_bytes and options.screen_rows != null)
        if (options.skip_end_raw) |offset|
            if (offset > raw_start and offset < raw_end) offset else null
        else
            null
    else
        null;

    var checkpoint_writer: std.Io.Writer.Allocating = .init(alloc);
    defer checkpoint_writer.deinit();
    var checkpoint_cursor_col: u16 = 1;
    var checkpoint_pending_wrap = false;
    var checkpoint_captured = false;

    const Feeder = struct {
        state: *vt_emulator.Grid,
        bytes: []const u8,
        cursor: usize,
        checkpoint_target: ?usize,
        checkpoint_writer: *std.Io.Writer.Allocating,
        checkpoint_cursor_col: *u16,
        checkpoint_pending_wrap: *bool,
        checkpoint_captured: *bool,

        fn feedTo(self: *@This(), target: usize, advances: ?*u32) !void {
            if (target <= self.cursor) return;
            if (self.checkpoint_target) |cp| {
                if (!self.checkpoint_captured.* and cp > self.cursor and cp <= target) {
                    try self.feedChunk(self.bytes[self.cursor..cp], advances);
                    if (self.state.atControlSequenceBoundary()) {
                        try self.state.writePresentationResume(&self.checkpoint_writer.writer);
                        self.checkpoint_cursor_col.* = self.state.cursor_col;
                        self.checkpoint_pending_wrap.* = self.state.pending_wrap;
                        self.checkpoint_captured.* = true;
                    }
                    self.cursor = cp;
                }
            }
            if (self.cursor < target) {
                try self.feedChunk(self.bytes[self.cursor..target], advances);
                self.cursor = target;
            }
        }

        fn feedChunk(self: *@This(), chunk: []const u8, advances: ?*u32) !void {
            if (advances) |count| {
                try feedCountingAdvances(self.state, chunk, count);
            } else {
                try self.state.feed(chunk);
            }
        }
    };

    var feeder = Feeder{
        .state = &state,
        .bytes = bytes,
        .cursor = raw_start,
        .checkpoint_target = checkpoint_target,
        .checkpoint_writer = &checkpoint_writer,
        .checkpoint_cursor_col = &checkpoint_cursor_col,
        .checkpoint_pending_wrap = &checkpoint_pending_wrap,
        .checkpoint_captured = &checkpoint_captured,
    };

    var skip_start_raw: ?usize = null;
    var skip_end_raw: usize = 0;
    var skip_rows: u32 = 0;
    var after_rows: u32 = 0;
    var skip_valid = false;
    var skip_resume_writer: std.Io.Writer.Allocating = .init(alloc);
    defer skip_resume_writer.deinit();

    if (skip_end_target) |skip_end| {
        if (canStartAppendSkip(state)) {
            skip_start_raw = raw_start;
        } else {
            var search = raw_start;
            var attempts: usize = 0;
            while (search < skip_end and attempts < 8) : (attempts += 1) {
                const rel_nl = std.mem.findScalar(u8, bytes[search..skip_end], '\n') orelse break;
                const next_line = search + rel_nl + 1;
                try feeder.feedTo(next_line, null);
                if (canStartAppendSkip(state)) {
                    skip_start_raw = next_line;
                    break;
                }
                search = next_line;
            }
        }
        if (skip_start_raw) |skip_start| {
            if (skip_start < skip_end and std.mem.find(u8, bytes[skip_start..skip_end], "\x1b]8;") == null) {
                try feeder.feedTo(skip_end, &skip_rows);
                if (skip_rows > 0 and skip_rows <= std.math.maxInt(u16) and
                    state.appliesNextByteAtOnce() and state.autowrap and
                    state.cursor_col == 1 and !state.pending_wrap and
                    state.active_hyperlink_params.len == 0)
                {
                    try state.writePresentationResume(&skip_resume_writer.writer);
                    skip_end_raw = skip_end;
                    skip_valid = true;
                }
            }
        }
    }

    try feeder.feedTo(raw_end, if (skip_valid) &after_rows else null);
    if (!state.atControlSequenceBoundary()) return error.InvalidTranscriptTransition;
    if (skip_valid and after_rows < options.screen_rows.?) skip_valid = false;

    const raw_bytes = bytes[raw_start..raw_end];

    var resume_writer: std.Io.Writer.Allocating = .init(alloc);
    defer resume_writer.deinit();
    try state.writePresentationResume(&resume_writer.writer);
    var steady_writer: std.Io.Writer.Allocating = .init(alloc);
    defer steady_writer.deinit();
    if (close_endpoint) try state.writePresentationSteady(&steady_writer.writer);

    var result = PreparedResumeDocumentAppend{
        .start_pending_wrap = start.pending_wrap,
        .endpoint_pending_wrap = state.pending_wrap,
        .endpoint_cursor_col = state.cursor_col,
        .checkpoint_pending_wrap = checkpoint_pending_wrap,
        .checkpoint_cursor_col = checkpoint_cursor_col,
        .checkpoint_captured = checkpoint_captured,
    };
    errdefer result.deinit(alloc);
    if (resume_writer.written().len > 0) {
        result.endpoint_resume_bytes = try resume_writer.toOwnedSlice();
    }
    if (checkpoint_captured and checkpoint_writer.written().len > 0) {
        result.checkpoint_resume_bytes = try checkpoint_writer.toOwnedSlice();
    }
    const steady_bytes = steady_writer.written();
    const parts = [_][]const u8{ start.resume_bytes, raw_bytes, steady_bytes };
    var extra_carriage_returns: usize = 0;
    var previous_was_carriage_return = false;
    for (parts) |part| {
        for (part) |byte| {
            if (byte == '\n' and !previous_was_carriage_return) {
                extra_carriage_returns += 1;
            }
            previous_was_carriage_return = byte == '\r';
        }
    }
    if (materialize_bytes and
        (start.resume_bytes.len > 0 or steady_bytes.len > 0 or
            std.mem.findScalar(u8, raw_bytes, '\n') != null))
    {
        const doc_len = start.resume_bytes.len + raw_bytes.len + steady_bytes.len + extra_carriage_returns;
        const skip_resume = if (skip_valid) skip_resume_writer.written() else &.{};
        result.bytes = try alloc.alloc(u8, doc_len + skip_resume.len);
        result.document_len = doc_len;
        var offset: usize = 0;
        previous_was_carriage_return = false;
        const rel_skip_start = if (skip_valid) skip_start_raw.? - raw_start else 0;
        const rel_skip_end = if (skip_valid) skip_end_raw - raw_start else 0;
        var mat_skip_start: usize = 0;
        var mat_skip_end: usize = 0;
        for (parts, 0..) |part, part_index| {
            for (part, 0..) |byte, byte_index| {
                if (skip_valid and part_index == 1) {
                    if (byte_index == rel_skip_start) mat_skip_start = offset;
                    if (byte_index == rel_skip_end) mat_skip_end = offset;
                }
                if (byte == '\n' and !previous_was_carriage_return) {
                    result.bytes[offset] = '\r';
                    offset += 1;
                }
                result.bytes[offset] = byte;
                offset += 1;
                previous_was_carriage_return = byte == '\r';
            }
            if (skip_valid and part_index == 1 and rel_skip_end == part.len) {
                mat_skip_end = offset;
            }
        }
        std.debug.assert(offset == doc_len);
        if (skip_valid) {
            if (skip_resume.len > 0) @memcpy(result.bytes[doc_len..], skip_resume);
            result.skip = .{
                .start = mat_skip_start,
                .len = mat_skip_end,
                .rows = @intCast(skip_rows),
                .rows_after = after_rows,
                .cols = cols,
                .resume_bytes = result.bytes[doc_len..],
            };
        }
    }
    return result;
}

/// A reset replay document and its `DocumentSkip`. `bytes` owns the
/// document, `bytes[0..document_len]`, followed by the skip's resume bytes.
const ResetReplayDocument = struct {
    bytes: []u8 = &.{},
    document_len: usize = 0,
    skip: ?render_engine.frame_scroll_plan.DocumentSkip = null,

    pub fn document(self: ResetReplayDocument) []const u8 {
        return self.bytes[0..self.document_len];
    }
};

/// The reset replay document, and with `screen_rows`, the rows at its start
/// that the rest of it scrolls off a screen that tall (`DocumentSkip`), so
/// the grids that check a reset frame need not feed them
/// (`src/ui/render_engine/terminal_diff.zig` `feedWithSkip`).
/// `rows_below_last_row` is how many screen rows are under the row the
/// frame paints the flow's last row on: the document moves the cursor down
/// exactly that many rows after its last row, so the rows it scrolls are
/// the rows the frame counts above the screen. A line feed that ends the
/// last line is one of them, also when the cursor stays on that row because
/// it is the transcript area's last. `last_row_ended` is the
/// frame's cursor result's (`ViewportCursorResult.last_row_ended`).
pub fn prepareResetReplayDocumentWithSkip(
    self: anytype,
    alloc: Allocator,
    transcript_bytes: []const u8,
    visible_lines: []const VisibleTranscriptLine,
    line_visual_rows: []const u16,
    last_row_ended: bool,
    rows_below_last_row: u16,
    screen_rows: ?u16,
) !ResetReplayDocument {
    if (visible_lines.len != line_visual_rows.len) {
        return error.InvalidTranscriptTransition;
    }
    const visual_rows = totalVisualRows(line_visual_rows);
    if (visual_rows == 0) return .{};
    const ends_last_line = rows_below_last_row > 0 and last_row_ended;
    const padding_rows = rows_below_last_row - @intFromBool(ends_last_line);
    // The skip ends at the last line end that leaves at least a screen of
    // rows, with `reset_skip_spare_rows` to spare, after it.
    const skip_limit: ?u32 = if (screen_rows) |rows| blk: {
        const total = @as(u64, visual_rows) + padding_rows;
        break :blk if (total > @as(u64, rows) + reset_skip_spare_rows)
            @intCast(@min(total - rows - reset_skip_spare_rows, std.math.maxInt(u16)))
        else
            null;
    } else null;
    var advances: u32 = 0;
    var skip_len: ?usize = null;
    var skip_rows: u32 = 0;
    var skip_resume: std.Io.Writer.Allocating = .init(alloc);
    defer skip_resume.deinit();

    const batch = VisibleTranscriptBatch{
        .transcript = .{ .bytes = transcript_bytes },
        .lines = visible_lines,
    };
    var output: std.Io.Writer.Allocating = .init(alloc);
    errdefer output.deinit();
    var presentation = try vt_emulator.Grid.init(alloc, self.layout.cols, 1);
    defer presentation.deinit();
    presentation.over_limit = transcript_over_limit;

    var remaining_visual_rows = visual_rows;
    var start_line: usize = 0;
    var partial_skip_rows: u16 = 0;
    while (remaining_visual_rows > 0) {
        const render_limit: u16 = @intCast(@min(
            remaining_visual_rows,
            @as(u32, std.math.maxInt(u16)),
        ));
        var rendered = try renderTranscriptRows(
            self,
            alloc,
            batch,
            line_visual_rows,
            visible_lines.len,
            start_line,
            partial_skip_rows,
            1,
            render_limit,
            render_limit,
            &.{},
            null,
        );
        defer rendered.deinit(alloc);
        if (rendered.painted_rows == 0) return error.InvalidTranscriptTransition;

        const rendered_visual_rows: u32 = rendered.painted_rows;
        if (rendered_visual_rows > remaining_visual_rows) {
            return error.InvalidTranscriptTransition;
        }
        const final_render = rendered_visual_rows == remaining_visual_rows;
        for (rendered.rows.items, 0..) |row, row_index| {
            try output.writer.writeAll(row.bytes);
            try feedCountingAdvances(&presentation, row.bytes, &advances);

            const line_rows = line_visual_rows[row.line_index];
            const line_complete = row.partial_skip_rows + row.rows_painted == line_rows;
            const final_source_line = final_render and
                row_index + 1 == rendered.rows.items.len and
                row.line_index + 1 == visible_lines.len;
            const terminate_line = line_complete and (!final_source_line or ends_last_line);
            if (terminate_line) {
                try output.writer.writeAll("\r\n");
                try feedCountingAdvances(&presentation, "\r\n", &advances);
                const next_rows: u32 = if (row.line_index + 1 < line_visual_rows.len) line_visual_rows[row.line_index + 1] else 0;
                if (endsResetSkip(presentation, skip_limit, advances, next_rows)) {
                    skip_len = output.written().len;
                    skip_rows = advances;
                    skip_resume.clearRetainingCapacity();
                    try presentation.writePresentationResume(&skip_resume.writer);
                }
            }
        }

        try advanceResetReplayDocumentCursor(
            line_visual_rows,
            &start_line,
            &partial_skip_rows,
            rendered.painted_rows,
        );
        remaining_visual_rows -= rendered_visual_rows;
    }

    var padding_row: u16 = 0;
    while (padding_row < padding_rows) : (padding_row += 1) {
        try output.writer.writeAll("\r\n");
        try feedCountingAdvances(&presentation, "\r\n", &advances);
    }

    try presentation.writePresentationSteady(&output.writer);
    const document_len = output.written().len;
    const keep_skip = if (skip_len) |len|
        skip_rows > 0 and skip_rows <= std.math.maxInt(u16) and
            advances - skip_rows >= screen_rows.? and
            std.mem.find(u8, output.written()[0..len], "\x1b]8;") == null
    else
        false;
    if (keep_skip) try output.writer.writeAll(skip_resume.written());
    const bytes = try output.toOwnedSlice();
    return .{
        .bytes = bytes,
        .document_len = document_len,
        .skip = if (keep_skip) .{
            .len = skip_len.?,
            .rows = @intCast(skip_rows),
            .rows_after = advances - skip_rows,
            .cols = self.layout.cols,
            .resume_bytes = bytes[document_len..],
        } else null,
    };
}

/// Rows a reset replay skip leaves after it beyond a screen. The last line
/// may end without a row advance, and `keep_skip` checks the exact count.
const reset_skip_spare_rows: u64 = 2;

/// Whether a reset replay skip may end at this line end: the last one
/// within `skip_limit` advances, where only the presentation that
/// `writePresentationResume` writes carries over to the rows after it.
fn endsResetSkip(presentation: vt_emulator.Grid, skip_limit: ?u32, advances: u32, next_rows: u32) bool {
    const limit = skip_limit orelse return false;
    return advances <= limit and (next_rows == 0 or advances + next_rows > limit) and
        presentation.appliesNextByteAtOnce() and presentation.autowrap;
}

/// Feeds `bytes` into the 1-row `presentation` grid, where every row
/// advance scrolls, and adds the advances to `advances`.
fn feedCountingAdvances(presentation: *vt_emulator.Grid, bytes: []const u8, advances: *u32) !void {
    var stats: vt_emulator.FeedStats = .{};
    try presentation.feedWithStats(bytes, &stats);
    advances.* += stats.scroll_rows;
}

fn advanceResetReplayDocumentCursor(
    line_visual_rows: []const u16,
    start_line: *usize,
    partial_skip_rows: *u16,
    rows: u16,
) !void {
    var remaining = rows;
    while (remaining > 0) {
        if (start_line.* >= line_visual_rows.len) return error.InvalidTranscriptTransition;
        const line_rows = line_visual_rows[start_line.*];
        if (line_rows == 0 or partial_skip_rows.* >= line_rows) {
            return error.InvalidTranscriptTransition;
        }
        const available_rows = line_rows - partial_skip_rows.*;
        if (remaining < available_rows) {
            partial_skip_rows.* += remaining;
            return;
        }
        remaining -= available_rows;
        start_line.* += 1;
        partial_skip_rows.* = 0;
    }
}

test "a control boundary inside a character split across reads is refused" {
    const alloc = std.testing.allocator;
    // The engine holds the two bytes of an unfinished character, which a
    // boundary's resume bytes, column, and wrap state cannot carry: resumed
    // from there, `cd` would land one column left of where a full feed puts it.
    const bytes = "ab\xe7\x95cd\n";
    try std.testing.expectError(error.InvalidTranscriptTransition, controlBoundaryAt(alloc, bytes, 20, 4, null));
}

test "a reset replay skip leaves the same screen as feeding the whole document" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    // Colors and backgrounds that span lines, wide runes, a line exactly as
    // wide as the terminal, empty lines, and lines that wrap.
    for (0..40) |index| switch (index % 5) {
        0 => try text.print(alloc, "\x1b[1;38;5;81;48;5;236mbold {d}\n", .{index}),
        1 => try text.print(alloc, "still blue\x1b[0m \xe7\x95\x8c\xe7\x95\x8c {d}\n", .{index}),
        2 => try text.appendSlice(alloc, "0123456789\n"),
        3 => try text.appendSlice(alloc, "\n"),
        else => try text.print(alloc, "\x1b[7;44mwrapped across rows and rows {d}\x1b[27;49m\n", .{index}),
    };
    try text.appendSlice(alloc, "tail");
    var batch = try transcriptTestBatch(alloc, text.items, 10);
    defer batch.deinit(alloc);
    var host = TestTranscriptPainterHost.init(alloc, testLayout(10, 8, 4));
    defer host.deinit();

    const replay = try prepareResetReplayDocumentWithSkip(&host, alloc, batch.transcript_bytes, batch.lines, batch.line_visual_rows, false, 2, 8);
    defer if (replay.bytes.len > 0) alloc.free(replay.bytes);
    const skip = replay.skip orelse return error.TestExpectedSkip;
    try std.testing.expect(skip.rows > 0);
    try std.testing.expect(skip.rows_after >= 8);

    var whole = try vt_emulator.Grid.init(alloc, 10, 8);
    defer whole.deinit();
    var whole_stats: vt_emulator.FeedStats = .{};
    try whole.feedWithStats(replay.document(), &whole_stats);
    var skipped = try vt_emulator.Grid.init(alloc, 10, 8);
    defer skipped.deinit();
    var skipped_stats: vt_emulator.FeedStats = .{};
    skipped.skipRowAdvances(skip.rows, &skipped_stats);
    try skipped.feedWithStats(skip.resume_bytes, &skipped_stats);
    try skipped.feedWithStats(replay.document()[skip.len..], &skipped_stats);
    try std.testing.expect(skipped.sameVisibleState(whole));
    try std.testing.expectEqual(whole_stats.scroll_rows, skipped_stats.scroll_rows);

    // A hyperlink in the rows a skip would cover keeps the whole document,
    // because a grid numbers its hyperlinks in the order it meets them.
    var linked: std.ArrayList(u8) = .empty;
    defer linked.deinit(alloc);
    try linked.appendSlice(alloc, "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\\n");
    try linked.appendSlice(alloc, text.items);
    var linked_batch = try transcriptTestBatch(alloc, linked.items, 10);
    defer linked_batch.deinit(alloc);
    const linked_replay = try prepareResetReplayDocumentWithSkip(&host, alloc, linked_batch.transcript_bytes, linked_batch.lines, linked_batch.line_visual_rows, false, 2, 8);
    defer if (linked_replay.bytes.len > 0) alloc.free(linked_replay.bytes);
    try std.testing.expect(linked_replay.skip == null);
}

test "reset replay document fills an unused terminal tail without scrolling blanks" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(alloc, "head\ntail", 10);
    defer batch.deinit(alloc);

    var host = TestTranscriptPainterHost.init(alloc, testLayout(10, 8, 4));
    defer host.deinit();
    const replay = (try prepareResetReplayDocumentWithSkip(
        &host,
        alloc,
        batch.transcript_bytes,
        batch.lines,
        batch.line_visual_rows,
        false,
        2,
        null,
    )).bytes;
    defer if (replay.len > 0) alloc.free(replay);

    var terminal = try vt_emulator.Grid.init(alloc, 10, 4);
    defer terminal.deinit();
    var stats: vt_emulator.FeedStats = .{};
    try terminal.feedWithStats(replay, &stats);
    try std.testing.expectEqual(@as(u16, 0), stats.scroll_rows);
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try terminal.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("head", row.items);
    row.clearRetainingCapacity();
    try terminal.rowTextTrimmed(2, &row);
    try std.testing.expectEqualStrings("tail", row.items);
}

test "reset replay document crosses the u16 row chunk boundary" {
    const alloc = std.testing.allocator;
    const head = try alloc.alloc(u8, std.math.maxInt(u16));
    defer alloc.free(head);
    @memset(head, 'x');
    const transcript = try std.mem.concat(alloc, u8, &.{ head, "\ntail" });
    defer alloc.free(transcript);
    var batch = try transcriptTestBatch(alloc, transcript, 1);
    defer batch.deinit(alloc);
    try std.testing.expectEqual(
        @as(u32, std.math.maxInt(u16)) + 4,
        totalVisualRows(batch.line_visual_rows),
    );

    var host = TestTranscriptPainterHost.init(alloc, testLayout(1, 8, 4));
    defer host.deinit();
    const replay = (try prepareResetReplayDocumentWithSkip(
        &host,
        alloc,
        batch.transcript_bytes,
        batch.lines,
        batch.line_visual_rows,
        false,
        0,
        null,
    )).bytes;
    defer if (replay.len > 0) alloc.free(replay);

    try std.testing.expect(std.mem.find(u8, replay, "tail") != null);
}

fn preparedProjectionBoundary(
    prepared: *const PreparedTranscriptSurfacePaint,
    cols: u16,
    visual_end: u32,
) ?PreparedProjectionBoundary {
    const line_visual_rows = prepared.sourceVisualRows();
    const visible_lines = prepared.sourceVisibleLines();
    if (line_visual_rows.len != visible_lines.len) return null;
    if (visual_end == 0) {
        return .{ .flow_end = 0, .line_terminated = false };
    }
    if (prepared.source_visual_row_offsets.len == line_visual_rows.len + 1) {
        const position = sourceEndPosition(prepared, visual_end) orelse return null;
        if (position.line >= visible_lines.len) return null;
        const line = switch (visible_lines[position.line]) {
            .transcript => |value| value,
        };
        const text = line.ref.resolve(.{ .bytes = prepared.bytes });
        const start: usize = line.ref.ref.start;
        if (position.intra_line_rows < line_visual_rows[position.line]) {
            return .{
                .flow_end = start + skipVisualRowsInLine(
                    text,
                    cols,
                    position.intra_line_rows,
                ),
                .line_terminated = false,
            };
        }
        var end = start + line.ref.ref.len;
        if (end < prepared.bytes.len and prepared.bytes[end] == '\n') end += 1;
        return .{
            .flow_end = end,
            .line_terminated = end > start and prepared.bytes[end - 1] == '\n',
        };
    }

    var remaining = visual_end;
    for (visible_lines, line_visual_rows) |visible, line_rows| {
        if (remaining > line_rows) {
            remaining -= line_rows;
            continue;
        }

        return switch (visible) {
            .transcript => |line| blk: {
                const text = line.ref.resolve(.{ .bytes = prepared.bytes });
                const start: usize = line.ref.ref.start;
                if (remaining < line_rows) {
                    const local_end = skipVisualRowsInLine(
                        text,
                        cols,
                        @intCast(remaining),
                    );
                    break :blk .{
                        .flow_end = start + local_end,
                        .line_terminated = false,
                    };
                }

                var end = start + line.ref.ref.len;
                if (end < prepared.bytes.len and prepared.bytes[end] == '\n') {
                    end += 1;
                }
                break :blk .{
                    .flow_end = end,
                    .line_terminated = end > start and
                        prepared.bytes[end - 1] == '\n',
                };
            },
        };
    }
    if (remaining != 0) return null;
    return .{
        .flow_end = prepared.bytes.len,
        .line_terminated = prepared.transcript_ends_with_newline,
    };
}

fn projectionRemainingVisualRows(
    prepared: *const PreparedTranscriptSurfacePaint,
    visual_offset: u32,
) ?u32 {
    const total_rows = prepared.sourceTotalVisualRows();
    if (visual_offset > total_rows) return null;
    return total_rows - visual_offset;
}

pub fn preparedTranscriptProjectionExceedsArea(
    prepared: *const PreparedTranscriptSurfacePaint,
    area: render_engine.frame_layout.FrameRect,
    visual_offset: u32,
) bool {
    if (area.isEmpty()) return false;
    const remaining_visual_rows =
        projectionRemainingVisualRows(prepared, visual_offset) orelse return false;
    return remaining_visual_rows > area.height();
}

pub fn paintPreparedTranscriptIntoSurface(
    self: anytype,
    alloc: Allocator,
    surface: *frame_surface.FrameSurface,
    prepared: *const PreparedTranscriptSurfacePaint,
) !void {
    const render_context = .{
        .layout = self.layout,
        .notebook = .{
            .replaceable_last_line = prepared.replaceable_last_line,
            .replaceable_start = prepared.replaceable_start,
        },
        .replaceable_row = prepared.replaceable_row,
    };
    try paintTranscriptIntoSurfaceWithLimit(
        &render_context,
        alloc,
        surface,
        prepared.batch(),
        prepared.visualRows(),
        prepared.total_lines,
        prepared.projection_ends_with_newline orelse
            prepared.transcript_ends_with_newline,
        prepared.projection_visual_rows,
        prepared.projection_resume_bytes,
        prepared.projection_start_flow_offset,
    );
    if (prepared.projection_cursor) |cursor| {
        surface.cursor_target = .{
            .row = cursor.cursor_row,
            .col = cursor.cursor_col,
            .visible = true,
        };
    }
}

fn paintTranscriptIntoSurfaceWithLimit(
    self: anytype,
    alloc: Allocator,
    surface: *frame_surface.FrameSurface,
    batch: VisibleTranscriptBatch,
    line_visual_rows: []const u16,
    total_lines: usize,
    transcript_ends_with_newline: bool,
    max_visual_rows: ?u16,
    projection_resume_bytes: []const u8,
    projection_start_flow_offset: ?usize,
) !void {
    if (total_lines == 0) return;
    const viewport = surface.plan.viewport;

    var rendered_rows = try renderTranscriptRows(
        self,
        alloc,
        batch,
        line_visual_rows,
        total_lines,
        viewport.start_line,
        viewport.partial_skip_rows,
        viewport.top_row,
        viewport.bottom_row,
        max_visual_rows,
        projection_resume_bytes,
        projection_start_flow_offset,
    );
    defer rendered_rows.deinit(alloc);

    for (rendered_rows.rows.items) |rendered| {
        const last_row = rendered.row + rendered.rows_painted - 1;
        if (!surface.plan.transcript_band.containsRow(rendered.row) or
            !surface.plan.transcript_band.containsRow(last_row))
        {
            return error.WriteOutsideBand;
        }
        const write_result = try surface.writeAnsiBand(rendered.row, rendered.rows_painted, rendered.bytes, .transcript, .same_owner);
        if (write_result.rows_touched != rendered.rows_painted or
            write_result.first_row != rendered.row or
            write_result.last_row != last_row)
        {
            return error.AnsiBandOverflow;
        }
    }

    const cursor = calculateViewportCursor(
        self.layout,
        viewport.bottom_row,
        total_lines,
        viewport.start_line,
        rendered_rows.replaceable_line_index,
        rendered_rows.replaceable_start_row,
        rendered_rows.last_visible_line,
        rendered_rows.last_visible_row,
        rendered_rows.last_line_is_folded,
        viewport.top_row,
        transcript_ends_with_newline,
        self.notebook.replaceable_last_line,
        self.replaceable_row,
    );
    surface.cursor_target = .{ .row = cursor.cursor_row, .col = cursor.cursor_col, .visible = true };
}

const TestFooterGeometry = struct {
    top: u16 = 0,
};

const TestFooterViewport = struct {
    externally_invalidated: bool = false,
    has_frame: bool = false,
    geometry: TestFooterGeometry = .{},

    fn invalidateAfterExternalClear(self: *TestFooterViewport) void {
        self.externally_invalidated = true;
    }
};

const TestPaintTrace = struct {
    transcript_log_frame: bool = false,
};

const TestTranscriptPainterHost = struct {
    alloc: Allocator,
    layout: types.Layout,
    shadow: ?*vt_emulator.Grid = null,
    emitted: std.ArrayList(u8) = .empty,
    footer_viewport: TestFooterViewport = .{},
    paint_trace: TestPaintTrace = .{},
    viewport_clear_pending: bool = false,
    owned_top_row: u16 = 1,
    last_visible_transcript_last_row: u16 = 0,
    last_visible_transcript_last_row_blank: bool = false,
    cursor_row: u16 = 1,
    cursor_col: u16 = 1,
    extra_input_rows: u16 = 0,
    notebook: struct {
        replaceable_last_line: bool = false,
        replaceable_start: usize = 0,
    } = .{},
    replaceable_row: u16 = 1,

    fn init(alloc: Allocator, layout: types.Layout) TestTranscriptPainterHost {
        return .{
            .alloc = alloc,
            .layout = layout,
            .cursor_row = if (layout.content_bottom == 0) 1 else layout.content_bottom,
        };
    }

    fn deinit(self: *TestTranscriptPainterHost) void {
        self.emitted.deinit(self.alloc);
    }

    fn emit(self: *TestTranscriptPainterHost, _: *Metrics, bytes: []const u8) !void {
        try self.emitted.appendSlice(self.alloc, bytes);
        if (self.shadow) |shadow| try shadow.feed(bytes);
    }

    fn footerTopRowForExtra(self: *TestTranscriptPainterHost, _: u16) u16 {
        return self.layout.divider_top_row;
    }
};

const TestTranscriptBatch = struct {
    transcript_bytes: []u8,
    hard_lines: ?HardLineStarts = null,
    lines: []VisibleTranscriptLine,
    line_visual_rows: []u16,
    ends_with_newline: bool = false,

    fn deinit(self: *TestTranscriptBatch, alloc: Allocator) void {
        if (self.hard_lines) |hard_lines| hard_lines.deinit(alloc);
        alloc.free(self.transcript_bytes);
        alloc.free(self.lines);
        alloc.free(self.line_visual_rows);
    }

    fn batch(self: TestTranscriptBatch) VisibleTranscriptBatch {
        return .{
            .transcript = .{ .bytes = self.transcript_bytes },
            .lines = self.lines,
        };
    }
};

fn testLayout(cols: u16, rows: u16, content_bottom: u16) types.Layout {
    return .{
        .rows = rows,
        .cols = cols,
        .content_bottom = content_bottom,
        .divider_top_row = content_bottom + 1,
        .input_row = content_bottom + 2,
    };
}

fn transcriptTestBatch(alloc: Allocator, bytes: []const u8, cols: u16) !TestTranscriptBatch {
    const owned = try alloc.dupe(u8, bytes);
    errdefer alloc.free(owned);
    const hard_lines = try buildHardLineStarts(alloc, owned);
    errdefer hard_lines.deinit(alloc);
    const line_count = hard_lines.len();
    const lines = try alloc.alloc(VisibleTranscriptLine, line_count);
    errdefer alloc.free(lines);
    const line_visual_rows = try alloc.alloc(u16, line_count);
    errdefer alloc.free(line_visual_rows);

    var index: usize = 0;
    while (index < line_count) : (index += 1) {
        const ref = hardLineRefAt(hard_lines, owned.len, index);
        lines[index] = visibleFromTranscript(ref);
        line_visual_rows[index] = visualRowsForLine(ref.resolve(owned), cols);
    }

    return .{
        .transcript_bytes = owned,
        .hard_lines = hard_lines,
        .lines = lines,
        .line_visual_rows = line_visual_rows,
        .ends_with_newline = hard_lines.ends_with_newline,
    };
}

fn testFooterRows(layout: types.Layout) render_engine.footer_layout.FooterRows {
    const bottom_divider = layout.content_bottom + 3;
    return .{
        .top = layout.divider_top_row,
        .top_divider = layout.divider_top_row,
        .banner = layout.divider_top_row,
        .banner_active = false,
        .input_base = layout.input_row,
        .picker_divider = bottom_divider,
        .picker_start = layout.rows,
        .bottom_divider = bottom_divider,
        .hint = layout.rows,
        .total_rows = layout.rows - layout.divider_top_row + 1,
    };
}

fn testPaintPlan(layout: types.Layout, selection: ViewportSelection) paint_plan.PaintPlan {
    const preserved_band = if (selection.top_row > 1)
        paint_plan.FrameBand{ .top = 1, .bottom = selection.top_row - 1, .owner = .preserved_shell }
    else
        paint_plan.FrameBand.empty(.preserved_shell);
    return .{
        .layout = layout,
        .viewport = selection,
        .footer = testFooterRows(layout),
        .activity = null,
        .preserved_band = preserved_band,
        .transcript_band = .{ .top = selection.top_row, .bottom = selection.bottom_row, .owner = .transcript },
        .activity_band = paint_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = layout.divider_top_row, .bottom = layout.rows, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = false,
        .cursor_target = null,
    };
}

fn expectTranscriptSurfacePaint(
    alloc: Allocator,
    layout: types.Layout,
    selection: ViewportSelection,
    batch: TestTranscriptBatch,
) !vt_emulator.Grid {
    var surface_shadow = try vt_emulator.Grid.init(alloc, layout.cols, layout.rows);
    defer surface_shadow.deinit();
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, testPaintPlan(layout, selection), surface_shadow);
    defer surface.deinit();
    var surface_host = TestTranscriptPainterHost.init(alloc, layout);
    defer surface_host.deinit();
    try paintTranscriptIntoSurfaceWithLimit(
        &surface_host,
        alloc,
        &surface,
        batch.batch(),
        batch.line_visual_rows,
        batch.lines.len,
        batch.ends_with_newline,
        null,
        &.{},
        null,
    );
    var target = try surface.copyToTargetGrid(alloc);
    errdefer target.deinit();

    const cursor = surface.cursor_target.?;
    try std.testing.expect(cursor.row >= selection.top_row);
    try std.testing.expect(cursor.row <= selection.bottom_row);
    try std.testing.expect(cursor.col >= 1);
    try surface.validate();

    return target;
}

fn expectGridContains(grid: *vt_emulator.Grid, alloc: Allocator, needle: []const u8) !void {
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    var row: u16 = 1;
    while (row <= grid.rows) : (row += 1) {
        row_text.clearRetainingCapacity();
        try grid.rowText(row, &row_text);
        if (std.mem.find(u8, row_text.items, needle) != null) return;
    }
    return error.ExpectedTextNotFound;
}

test "resize history offset preserves the measured intra-line endpoint" {
    const rows = [_]u16{ 1, 1, 2, 1 };
    var selection = ViewportSelection{
        .top_row = 1,
        .bottom_row = 8,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = rows.len,
    };

    try std.testing.expect(applyResizeHistoryOffset(&selection, &rows, 3));
    try std.testing.expectEqual(@as(usize, 2), selection.start_line);
    try std.testing.expectEqual(@as(u16, 1), selection.partial_skip_rows);
}

test "measured history endpoint advances through exact wrapped source rows" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(
        alloc,
        "abcdefghij\nklmnopqrst\nuvwxyz",
        10,
    );
    defer batch.deinit(alloc);

    const endpoint = (try advanceMeasuredHistoryEndpoint(
        alloc,
        batch.batch(),
        .{
            .top_row = 1,
            .bottom_row = 3,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = batch.lines.len,
        },
        10,
        5,
        1,
    )) orelse return error.TestExpectedMeasuredEndpoint;
    try std.testing.expectEqual(@as(usize, 5), endpoint.flow_offset);
    const target_rows = [_]u16{ 2, 2, 2 };
    try std.testing.expectEqual(
        @as(?u32, 1),
        visualOffsetForExactFlowOffset(
            batch.batch(),
            &target_rows,
            5,
            endpoint.flow_offset,
        ),
    );
}

test "rewinding a measured endpoint returns to the advance origin" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(
        alloc,
        "abcdefghij\nklmnopqrst\nuvwxyz",
        10,
    );
    defer batch.deinit(alloc);

    const endpoint = (try advanceMeasuredHistoryEndpoint(
        alloc,
        batch.batch(),
        .{
            .top_row = 1,
            .bottom_row = 3,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = batch.lines.len,
        },
        10,
        5,
        3,
    )) orelse return error.TestExpectedMeasuredEndpoint;
    try std.testing.expectEqual(@as(usize, 16), endpoint.flow_offset);

    const rewound = try rewindMeasuredHistoryEndpoint(
        alloc,
        batch.batch(),
        endpoint,
        5,
        3,
    );
    try std.testing.expectEqual(
        @as(?usize, endpoint.span_start_flow_offset),
        rewound,
    );

    const rewound_one = try rewindMeasuredHistoryEndpoint(
        alloc,
        batch.batch(),
        endpoint,
        5,
        1,
    );
    try std.testing.expectEqual(@as(?usize, 11), rewound_one);
}

test "empty hard line start maps to its exact visual row" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(alloc, "head\n\ntail", 10);
    defer batch.deinit(alloc);

    const projection = visualProjectionForFlowOffset(
        batch.batch(),
        batch.line_visual_rows,
        10,
        5,
    ) orelse return error.TestExpectedFlowProjection;
    try std.testing.expectEqual(@as(u32, 1), projection.visual_offset);
    try std.testing.expect(projection.exact);
    try std.testing.expectEqual(
        @as(?u32, 1),
        visualOffsetForExactFlowOffset(
            batch.batch(),
            batch.line_visual_rows,
            10,
            5,
        ),
    );
}

test "inexact measured endpoint resumes from its containing target row" {
    const alloc = std.testing.allocator;
    const record = text_utils.repeat("a", 249);
    const flow =
        record ++ "\n" ++
        record ++ "\n" ++
        record ++ "\n" ++
        record ++ "\n" ++
        record ++ "\n" ++
        record;
    var batch = try transcriptTestBatch(alloc, flow, 70);
    defer batch.deinit(alloc);

    const endpoint = (try advanceMeasuredHistoryEndpoint(
        alloc,
        batch.batch(),
        .{
            .top_row = 1,
            .bottom_row = 30,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = batch.lines.len,
        },
        120,
        70,
        29,
    )) orelse return error.TestExpectedMeasuredEndpoint;
    try std.testing.expectEqual(@as(usize, 1490), endpoint.flow_offset);

    const projection = visualProjectionForFlowOffset(
        batch.batch(),
        batch.line_visual_rows,
        70,
        endpoint.flow_offset,
    ) orelse return error.TestExpectedFlowProjection;
    try std.testing.expectEqual(@as(u32, 23), projection.visual_offset);
    try std.testing.expect(!projection.exact);

    const layout = testLayout(70, 24, 20);
    var host = TestTranscriptPainterHost.init(alloc, layout);
    defer host.deinit();
    var rendered = try renderTranscriptRows(
        &host,
        alloc,
        batch.batch(),
        batch.line_visual_rows,
        batch.lines.len,
        5,
        3,
        1,
        20,
        null,
        &.{},
        endpoint.flow_offset,
    );
    defer rendered.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 9), rendered.rows.items[0].bytes.len);
    try std.testing.expectEqualStrings(text_utils.repeat("a", 9), rendered.rows.items[0].bytes);
    try std.testing.expectEqual(@as(u16, 1), rendered.rows.items[0].rows_painted);
    try std.testing.expectEqualStrings(text_utils.repeat("a", 9), rendered.last_visible_line);
    const cursor = calculateViewportCursor(
        layout,
        20,
        batch.lines.len,
        5,
        batch.lines.len,
        1,
        rendered.last_visible_line,
        rendered.last_visible_row,
        false,
        1,
        false,
        false,
        1,
    );
    try std.testing.expectEqual(@as(u16, 1), cursor.cursor_row);
    try std.testing.expectEqual(@as(u16, 10), cursor.cursor_col);
}

test "committed measured endpoint advances by source hard-row groups" {
    const flow = text_utils.repeat("a", 21) ++ "\n" ++ text_utils.repeat("b", 21) ++ "\n";
    const advanced = advanceMeasuredHistoryOriginForCommittedRows(
        flow,
        .{
            .source_cols = 10,
            .source_visual_offset = 0,
            .endpoint = .{
                .span_start_flow_offset = 0,
                .flow_offset = 0,
                .hard_row_cols = 10,
            },
        },
        6,
        5,
    ) orelse return error.TestExpectedMeasuredHistoryOrigin;
    try std.testing.expectEqual(@as(usize, 22), advanced.endpoint.?.flow_offset);
}

test "resize history offset drops a pinned welcome split" {
    const rows = [_]u16{ 1, 1, 1, 1, 1 };
    var selection = ViewportSelection{
        .top_row = 1,
        .bottom_row = 4,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = 4,
        .split_active = true,
        .split_prefix_lines = 2,
        .split_suffix_start_line = 3,
    };

    _ = applyResizeHistoryOffset(&selection, &rows, 2);
    try std.testing.expect(!selection.split_active);
    try std.testing.expectEqual(@as(usize, 3), selection.start_line);
}

test "resize history offset applies measured rows to the committed prefix" {
    try std.testing.expectEqual(@as(u32, 8), offsetBySignedRows(8, 0));
    try std.testing.expectEqual(@as(u32, 12), offsetBySignedRows(4, 8));
    try std.testing.expectEqual(@as(u32, 0), offsetBySignedRows(4, -10));
}

test "resize history offset replays the welcome tail when history returns" {
    const rows = [_]u16{ 1, 1, 1, 1, 2, 1, 1, 2 };
    const boundary = transcript_blocks.LeadingWelcomeBoundary{
        .full_cut_line = 7,
        .tail_replay_line = 5,
    };
    try std.testing.expectEqual(
        @as(u32, 8),
        preserveWelcomeReplayBoundary(4, 4, boundary, &rows),
    );
    try std.testing.expectEqual(
        @as(u32, 6),
        preserveWelcomeReplayBoundary(4, -2, boundary, &rows),
    );
}

test "transcript surface painter renders welcome plus user rows" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(alloc, "fx welcome\n\n╭ user prompt\n╰ done", 24);
    defer batch.deinit(alloc);
    const layout = testLayout(24, 10, 6);
    var target = try expectTranscriptSurfacePaint(alloc, layout, .{
        .top_row = 1,
        .bottom_row = 6,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = batch.lines.len,
    }, batch);
    defer target.deinit();
    try expectGridContains(&target, alloc, "fx welcome");
    try expectGridContains(&target, alloc, "user prompt");
}

test "transcript surface painter renders assistant partial tail" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(alloc, "abcdefghijklmnopqrst", 5);
    defer batch.deinit(alloc);
    const layout = testLayout(5, 8, 4);
    var target = try expectTranscriptSurfacePaint(alloc, layout, .{
        .top_row = 2,
        .bottom_row = 3,
        .start_line = 0,
        .partial_skip_rows = 2,
        .line_count = batch.lines.len,
    }, batch);
    defer target.deinit();
    try expectGridContains(&target, alloc, "klmno");
    try expectGridContains(&target, alloc, "pqrst");
}

test "transcript surface painter renders soft wrap across three rows" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(alloc, "abcdefghijkl", 5);
    defer batch.deinit(alloc);
    const layout = testLayout(5, 8, 4);
    var target = try expectTranscriptSurfacePaint(alloc, layout, .{
        .top_row = 1,
        .bottom_row = 3,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = batch.lines.len,
    }, batch);
    defer target.deinit();
    try expectGridContains(&target, alloc, "abcde");
    try expectGridContains(&target, alloc, "fghij");
    try expectGridContains(&target, alloc, "kl");
}

test "transcript surface painter materializes an ANSI-only logical row" {
    const alloc = std.testing.allocator;
    const styled_notice = "\x1b[2m" ++ text_utils.repeat("x", 391) ++ "\x1b[0m";
    try std.testing.expectEqual(@as(usize, 399), styled_notice.len);

    var batch = try transcriptTestBatch(alloc, styled_notice ++ "\n\x1b[0m", 123);
    defer batch.deinit(alloc);
    try std.testing.expectEqualSlices(u16, &.{ 4, 1 }, batch.line_visual_rows);

    const layout = testLayout(123, 34, 30);
    var target = try expectTranscriptSurfacePaint(alloc, layout, .{
        .top_row = 1,
        .bottom_row = 5,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = batch.lines.len,
    }, batch);
    defer target.deinit();
    try expectGridContains(&target, alloc, "xxxxxxxx");
}

test "ANSI-only transcript bytes retain controls and materialize their planned row" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(alloc, "\x1b[0m", 123);
    defer batch.deinit(alloc);
    const layout = testLayout(123, 34, 30);
    var host = TestTranscriptPainterHost.init(alloc, layout);
    defer host.deinit();

    var rendered = try renderTranscriptRows(
        &host,
        alloc,
        batch.batch(),
        batch.line_visual_rows,
        batch.lines.len,
        0,
        0,
        1,
        1,
        null,
        &.{},
        null,
    );
    defer rendered.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 1), rendered.rows.items[0].rows_painted);
    try std.testing.expectEqualStrings("\x1b[0m\x1b[2K", rendered.rows.items[0].bytes);
}

test "transcript surface painter renders hard newline row boundaries" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(alloc, "alpha\nbeta\n\ngamma", 20);
    defer batch.deinit(alloc);
    const layout = testLayout(20, 10, 6);
    var target = try expectTranscriptSurfacePaint(alloc, layout, .{
        .top_row = 1,
        .bottom_row = 6,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = batch.lines.len,
    }, batch);
    defer target.deinit();
    try expectGridContains(&target, alloc, "alpha");
    try expectGridContains(&target, alloc, "beta");
    try expectGridContains(&target, alloc, "gamma");
}

test "transcript surface painter renders block gap rows" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(alloc, "raw block\n\nassistant block\n\n╭ user block", 28);
    defer batch.deinit(alloc);
    const layout = testLayout(28, 10, 7);
    var target = try expectTranscriptSurfacePaint(alloc, layout, .{
        .top_row = 1,
        .bottom_row = 7,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = batch.lines.len,
    }, batch);
    defer target.deinit();
    try expectGridContains(&target, alloc, "raw block");
    try expectGridContains(&target, alloc, "assistant block");
    try expectGridContains(&target, alloc, "user block");
}

test "transcript surface painter preserves OSC 8 links through target-grid diff" {
    const alloc = std.testing.allocator;
    const linked = "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\";
    var batch = try transcriptTestBatch(alloc, linked, 20);
    defer batch.deinit(alloc);
    const layout = testLayout(20, 8, 4);
    var target = try expectTranscriptSurfacePaint(alloc, layout, .{
        .top_row = 1,
        .bottom_row = 4,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = batch.lines.len,
    }, batch);
    defer target.deinit();

    const target_cell = target.cellAt(1, 1).?;
    try std.testing.expect(target_cell.style.hyperlink_id != 0);
    try std.testing.expectEqualStrings("https://example.com", target.hyperlinkUrl(target_cell.style.hyperlink_id).?);

    var diff_prev = try vt_emulator.Grid.init(alloc, layout.cols, layout.rows);
    defer diff_prev.deinit();
    var diff_buf: std.ArrayList(u8) = .empty;
    defer diff_buf.deinit(alloc);
    var writer = std.Io.Writer.Allocating.fromArrayList(alloc, &diff_buf);
    try vt_emulator.Grid.diffBandHoldingStyle(diff_prev, target, 1, 1, diff_prev.current_style, &writer.writer);
    diff_buf = writer.toArrayList();
    try diff_prev.feed(diff_buf.items);
    const diff_cell = diff_prev.cellAt(1, 1).?;
    try std.testing.expectEqualStrings("https://example.com", diff_prev.hyperlinkUrl(diff_cell.style.hyperlink_id).?);
}

fn expectAppendBoundaryAllocation(alloc: Allocator) !void {
    const raw = "\x1b[31m\x1b]8;;https://example.com\x1b\\12345678X\nY\n";
    const start = raw.len - "X\nY\n".len;
    var prepared = prepareTranscriptDocumentAppendForTest(alloc, raw, 8, start, raw.len, true) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    defer prepared.deinit(alloc);
    try std.testing.expect(prepared.start_pending_wrap);
    try std.testing.expect(std.mem.find(u8, prepared.bytes, "X\r\nY\r\n") != null);
}

test "append pending wrap preparation allocation failures release owned boundaries" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, expectAppendBoundaryAllocation, .{});
}

test "resume document append matches full prefix replay" {
    const alloc = std.testing.allocator;
    const prefix = "\x1b[31mABCD";
    const middle = "\x1b[32mEFGH\nI";
    const flow = prefix ++ middle ++ "\x1b[0mJ";

    var start = try vt_emulator.Grid.init(alloc, 4, 1);
    defer start.deinit();
    try start.feed(prefix);
    var start_resume: std.Io.Writer.Allocating = .init(alloc);
    defer start_resume.deinit();
    try start.writePresentationResume(&start_resume.writer);

    var append = try prepareResumeDocumentAppend(
        alloc,
        flow,
        4,
        prefix.len,
        prefix.len + middle.len,
        true,
        .{
            .resume_bytes = start_resume.written(),
            .cursor_col = start.cursor_col,
            .pending_wrap = start.pending_wrap,
        },
        true,
    );
    defer append.deinit(alloc);
    var replay = try prepareTranscriptDocumentAppendForTest(
        alloc,
        flow,
        4,
        prefix.len,
        prefix.len + middle.len,
        true,
    );
    defer replay.deinit(alloc);

    try std.testing.expectEqualStrings(replay.bytes, append.bytes);
    var endpoint = try vt_emulator.Grid.init(alloc, 4, 1);
    defer endpoint.deinit();
    try endpoint.feed(flow[0 .. prefix.len + middle.len]);
    var endpoint_resume: std.Io.Writer.Allocating = .init(alloc);
    defer endpoint_resume.deinit();
    try endpoint.writePresentationResume(&endpoint_resume.writer);
    try std.testing.expectEqualStrings(endpoint_resume.written(), append.endpoint_resume_bytes);
    try std.testing.expectEqual(endpoint.cursor_col, append.endpoint_cursor_col);
    try std.testing.expectEqual(endpoint.pending_wrap, append.endpoint_pending_wrap);
}

test "transcript surface painter handles zero transcript lines" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(alloc, "", 20);
    defer batch.deinit(alloc);
    const layout = testLayout(20, 8, 4);
    const selection: ViewportSelection = .{
        .top_row = 1,
        .bottom_row = 4,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = 0,
    };
    var shadow = try vt_emulator.Grid.init(alloc, layout.cols, layout.rows);
    defer shadow.deinit();
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, testPaintPlan(layout, selection), shadow);
    defer surface.deinit();
    var host = TestTranscriptPainterHost.init(alloc, layout);
    defer host.deinit();

    try paintTranscriptIntoSurfaceWithLimit(&host, alloc, &surface, batch.batch(), batch.line_visual_rows, 0, false, null, &.{}, null);
    try std.testing.expect(surface.cursor_target == null);
}

test "transcript selection bottom follows sparse rendered rows" {
    const alloc = std.testing.allocator;
    var batch = try transcriptTestBatch(alloc, "alpha\nbeta\n", 20);
    defer batch.deinit(alloc);
    const layout = testLayout(20, 12, 8);
    var host = TestTranscriptPainterHost.init(alloc, layout);
    defer host.deinit();

    var selection = buildViewportSelection(.{
        .top_row = 1,
        .bottom_row = 8,
        .line_visual_rows = batch.line_visual_rows,
        .visible_rows = 8,
        .replaceable_line_index = batch.lines.len,
    }).selection;
    try std.testing.expectEqual(@as(u16, 8), selection.bottom_row);

    var rendered_rows = try renderTranscriptRows(
        &host,
        alloc,
        batch.batch(),
        batch.line_visual_rows,
        batch.lines.len,
        selection.start_line,
        selection.partial_skip_rows,
        selection.top_row,
        selection.bottom_row,
        null,
        &.{},
        null,
    );
    defer rendered_rows.deinit(alloc);

    applyRenderedRowsToSelection(&selection, &rendered_rows);
    try std.testing.expectEqual(rendered_rows.last_visible_row, selection.last_visible_row);
    try std.testing.expectEqual(rendered_rows.last_visible_row, selection.bottom_row);
    try std.testing.expectEqual(@as(u16, 2), selection.bottom_row);
}

test "transcript document control cursor matches independent boundary preparation" {
    const alloc = std.testing.allocator;
    const bytes = "\x1b[31mred-red\nstill-red\x1b[0m\n" ++
        "\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\\nplain";
    const ranges = [_][2]usize{
        .{ 5, 12 },
        .{ 13, 26 },
        .{ 27, 64 },
        .{ 65, 70 },
    };

    var cursor = try TranscriptDocumentControlCursor.init(alloc, bytes, 20);
    defer cursor.deinit();
    for (ranges) |range| {
        var expected = try prepareTranscriptDocumentAppendForTest(
            alloc,
            bytes,
            20,
            range[0],
            range[1],
            true,
        );
        defer expected.deinit(alloc);
        const actual = try cursor.prepareAppendBytes(
            alloc,
            range[0],
            range[1],
            true,
        );
        defer if (actual.len > 0) alloc.free(actual);
        try std.testing.expectEqualStrings(expected.bytes, actual);
    }
}

test "transcript paint row traces stay metadata only" {
    const source = @embedFile("painter.zig");
    const forbidden_preview = "pre" ++ "view=";
    try std.testing.expect(std.mem.find(u8, source, "transcript_line row=") != null);
    try std.testing.expect(std.mem.find(u8, source, forbidden_preview) == null);
}

test "the transcript's grids read past a link or a mark flood longer than the engine reads" {
    // A resize or a scroll reads the transcript's bytes again in these grids,
    // so such a link or flood must never fail them and end fx.
    const alloc = std.testing.allocator;
    const long_link = "\x1b]8;;https://example.com/" ++ text_utils.repeat("x", vt_emulator.max_string_bytes) ++ "\x1b\\";
    const bytes = "a" ++ long_link ++ "b\x1b]8;;\x1b\\e" ++ text_utils.repeat("\u{0301}", 40) ++ "f";
    var whole = try controlBoundaryAt(alloc, bytes, 20, bytes.len, null);
    defer whole.deinit(alloc);
    // From a boundary known before the link, as an append reads on.
    var start = try controlBoundaryAt(alloc, bytes, 20, 1, null);
    defer start.deinit(alloc);
    var advanced = try controlBoundaryAt(alloc, bytes, 20, bytes.len, .{ .offset = 1, .boundary = .{
        .resume_bytes = start.resume_bytes,
        .cursor_col = start.cursor_col,
        .pending_wrap = start.pending_wrap,
    } });
    defer advanced.deinit(alloc);
    try std.testing.expectEqual(whole.cursor_col, advanced.cursor_col);
    try std.testing.expectEqualStrings(whole.resume_bytes, advanced.resume_bytes);
}

test "the transcript's append and reset grids read past a link longer than the engine reads" {
    // The control cursor, the resume append, and the
    // reset replay each read the transcript's bytes in a grid of their own.
    const alloc = std.testing.allocator;
    const long_link = "\x1b]8;;https://example.com/" ++ text_utils.repeat("x", vt_emulator.max_string_bytes) ++ "\x1b\\";
    const bytes = "head\na" ++ long_link ++ "b\x1b]8;;\x1b\\c\ntail";
    const link_start = "head\na".len;
    const link_end = link_start + long_link.len;

    // The control cursor reads on from where it stopped, across the link.
    var cursor = try TranscriptDocumentControlCursor.init(alloc, bytes, 20);
    defer cursor.deinit();
    for ([_][2]usize{ .{ 0, link_start }, .{ link_start, link_end + 1 }, .{ link_end + 1, bytes.len } }) |range| {
        var expected = try prepareTranscriptDocumentAppendForTest(alloc, bytes, 20, range[0], range[1], true);
        defer expected.deinit(alloc);
        const actual = try cursor.prepareAppendBytes(alloc, range[0], range[1], true);
        defer if (actual.len > 0) alloc.free(actual);
        try std.testing.expectEqualStrings(expected.bytes, actual);
    }

    // A resume append from a boundary before the link reads across it, and
    // ends where the whole prefix does.
    var start = try controlBoundaryAt(alloc, bytes, 20, link_start, null);
    defer start.deinit(alloc);
    var append = try prepareResumeDocumentAppend(alloc, bytes, 20, link_start, bytes.len, true, .{
        .resume_bytes = start.resume_bytes,
        .cursor_col = start.cursor_col,
        .pending_wrap = start.pending_wrap,
    }, true);
    defer append.deinit(alloc);
    var replay = try prepareTranscriptDocumentAppendForTest(alloc, bytes, 20, link_start, bytes.len, true);
    defer replay.deinit(alloc);
    try std.testing.expectEqualStrings(replay.bytes, append.bytes);
    var whole = try controlBoundaryAt(alloc, bytes, 20, bytes.len, null);
    defer whole.deinit(alloc);
    try std.testing.expectEqual(whole.cursor_col, append.endpoint_cursor_col);
    try std.testing.expectEqualStrings(whole.resume_bytes, append.endpoint_resume_bytes);

    // A reset replays every row of the transcript in a grid of its own.
    var batch = try transcriptTestBatch(alloc, bytes, 20);
    defer batch.deinit(alloc);
    var host = TestTranscriptPainterHost.init(alloc, testLayout(20, 8, 4));
    defer host.deinit();
    const reset = try prepareResetReplayDocumentWithSkip(&host, alloc, batch.transcript_bytes, batch.lines, batch.line_visual_rows, false, 0, 8);
    defer if (reset.bytes.len > 0) alloc.free(reset.bytes);
    try std.testing.expect(std.mem.find(u8, reset.document(), "tail") != null);
}

/// `count` lines `line 1` to `line N`, with no line feed after the last.
fn numberedLinesForTest(alloc: Allocator, count: usize) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    for (1..count + 1) |line| {
        if (line > 1) try text.append(alloc, '\n');
        try text.print(alloc, "line {d}", .{line});
    }
    return text.toOwnedSlice(alloc);
}

test "a reset replay whose last row lands on the transcript area's last row scrolls only the rows above it" {
    // 30 lines on a 12-row screen whose transcript area ends at row 10, the
    // flow ending with a line feed: the cursor stays on row 10, the area's
    // last, but the replay's last line still ends with a line feed. The
    // replay must leave line 30 on row 10, so exactly 20 rows scroll.
    const alloc = std.testing.allocator;
    const text = try numberedLinesForTest(alloc, 30);
    defer alloc.free(text);
    var batch = try transcriptTestBatch(alloc, text, 20);
    defer batch.deinit(alloc);
    var host = TestTranscriptPainterHost.init(alloc, testLayout(20, 12, 10));
    defer host.deinit();
    const replay = try prepareResetReplayDocumentWithSkip(&host, alloc, batch.transcript_bytes, batch.lines, batch.line_visual_rows, true, 2, null);
    defer if (replay.bytes.len > 0) alloc.free(replay.bytes);

    var terminal = try vt_emulator.Grid.init(alloc, 20, 12);
    defer terminal.deinit();
    var stats: vt_emulator.FeedStats = .{};
    try terminal.feedWithStats(replay.document(), &stats);
    try std.testing.expectEqual(@as(u16, 20), stats.scroll_rows);
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    try terminal.rowTextTrimmed(10, &row_text);
    try std.testing.expectEqualStrings("line 30", row_text.items);
}

test "a reset replay moves down as many rows as before except where its last row is the area's last and ends with a line feed" {
    // The older replay moved down `rows - cursor row` after its
    // last line, and the cursor rule (`calculateViewportCursor`) keeps the
    // cursor on the last row when that row is the area's last. Every other
    // geometry must give the same line feeds as then, so the replays of a
    // theme change, a footer close, or a resume keep their bytes.
    const alloc = std.testing.allocator;
    var fault_cases: usize = 0;
    var rows: u16 = 2;
    while (rows <= 14) : (rows += 1) {
        var area_top: u16 = 1;
        while (area_top <= rows) : (area_top += 1) {
            var area_bottom: u16 = area_top;
            while (area_bottom <= rows) : (area_bottom += 1) {
                var last_row: u16 = area_top;
                while (last_row <= area_bottom) : (last_row += 1) {
                    for ([_]bool{ false, true }) |ends_with_newline| {
                        errdefer std.debug.print("rows {d} area {d}..{d} last row {d} line feed {}\n", .{ rows, area_top, area_bottom, last_row, ends_with_newline });
                        const lines: usize = @as(usize, last_row - area_top + 1) + 2;
                        const text = try numberedLinesForTest(alloc, lines);
                        defer alloc.free(text);
                        var batch = try transcriptTestBatch(alloc, text, 20);
                        defer batch.deinit(alloc);
                        const layout: types.Layout = .{ .rows = rows, .cols = 20, .content_bottom = area_bottom, .divider_top_row = rows, .input_row = rows };
                        var host = TestTranscriptPainterHost.init(alloc, layout);
                        defer host.deinit();
                        const replay = try prepareResetReplayDocumentWithSkip(&host, alloc, batch.transcript_bytes, batch.lines, batch.line_visual_rows, ends_with_newline, rows - last_row, null);
                        defer if (replay.bytes.len > 0) alloc.free(replay.bytes);
                        const new_line_feeds = std.mem.count(u8, replay.document(), "\n");

                        const cursor = calculateViewportCursor(layout, area_bottom, lines, 0, 0, area_top, "line", last_row, false, area_top, ends_with_newline, false, area_top);
                        const old_line_feeds = (lines - 1) + @intFromBool(ends_with_newline) + (rows - cursor.cursor_row);
                        if (ends_with_newline and last_row == area_bottom) {
                            fault_cases += 1;
                            try std.testing.expectEqual(old_line_feeds - 1, new_line_feeds);
                        } else {
                            try std.testing.expectEqual(old_line_feeds, new_line_feeds);
                        }
                    }
                }
            }
        }
    }
    try std.testing.expect(fault_cases > 0);
}

test "the cursor owes the last row's line end only when that ended row is the area's last" {
    // An append from the cursor writes the owed line end first, so it writes
    // one more line feed than before exactly in these cases, and the same
    // bytes everywhere else. The cursor itself does not move.
    var owed_cases: usize = 0;
    var rows: u16 = 2;
    while (rows <= 14) : (rows += 1) {
        var area_bottom: u16 = 1;
        while (area_bottom <= rows) : (area_bottom += 1) {
            var last_row: u16 = 1;
            while (last_row <= area_bottom) : (last_row += 1) {
                for ([_]bool{ false, true }) |ends_with_newline| for ([_]bool{ false, true }) |folded| {
                    errdefer std.debug.print("rows {d} area bottom {d} last row {d} line feed {} folded {}\n", .{ rows, area_bottom, last_row, ends_with_newline, folded });
                    const layout: types.Layout = .{ .rows = rows, .cols = 20, .content_bottom = area_bottom, .divider_top_row = rows, .input_row = rows };
                    const cursor = calculateViewportCursor(layout, area_bottom, 3, 0, 0, 1, "line", last_row, folded, 1, ends_with_newline, false, 1);
                    const ended = ends_with_newline or folded;
                    try std.testing.expectEqual(ended, cursor.last_row_ended);
                    try std.testing.expectEqual(ended and last_row == area_bottom, cursor.line_end_owed);
                    if (cursor.line_end_owed) owed_cases += 1;
                    // The cursor rule is unchanged: below an ended row that
                    // is not the area's last, else at the end of its text.
                    if (ended and last_row < area_bottom) {
                        try std.testing.expectEqual(last_row + 1, cursor.cursor_row);
                        try std.testing.expectEqual(@as(u16, 1), cursor.cursor_col);
                    } else {
                        try std.testing.expectEqual(last_row, cursor.cursor_row);
                        try std.testing.expectEqual(@as(u16, 5), cursor.cursor_col);
                    }
                };
            }
        }
    }
    try std.testing.expect(owed_cases > 100);
}

test "a control boundary feed stops at its next poll when input waits" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        fn pending(_: *anyopaque) bool {
            return true;
        }
        fn idle(_: *anyopaque) bool {
            return false;
        }
    };
    var flow: std.ArrayList(u8) = .empty;
    defer flow.deinit(alloc);
    for (0..1000) |_| try flow.appendSlice(alloc, "\x1b[1mrow text\x1b[0m that wraps past twenty columns\n");
    try flow.appendSlice(alloc, "\x1b[3mstill italic");

    var context: u8 = 0;
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&context, Probe.pending);
    const fed_before = vt_emulator.test_fed_bytes;
    try std.testing.expectError(
        error.InputPending,
        controlBoundaryAtInterruptible(alloc, flow.items, 20, flow.items.len, null, &checkpoint),
    );
    try std.testing.expect(vt_emulator.test_fed_bytes - fed_before <= state_feed_chunk_bytes);

    // With no input the feed reads the flow in chunks to the same state a
    // single read gives.
    var whole = try controlBoundaryAt(alloc, flow.items, 20, flow.items.len, null);
    defer whole.deinit(alloc);
    var quiet = build_checkpoint.BuildCheckpoint.init(&context, Probe.idle);
    var polled = try controlBoundaryAtInterruptible(alloc, flow.items, 20, flow.items.len, null, &quiet);
    defer polled.deinit(alloc);
    try std.testing.expect(whole.resume_bytes.len > 0);
    try std.testing.expectEqualStrings(whole.resume_bytes, polled.resume_bytes);
    try std.testing.expectEqual(whole.cursor_col, polled.cursor_col);
}

fn prepareTranscriptDocumentAppendForTest(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    raw_start: usize,
    raw_end: usize,
    close_endpoint: bool,
) !PreparedResumeDocumentAppend {
    var start = try controlBoundaryAt(alloc, bytes, cols, raw_start, null);
    defer start.deinit(alloc);
    return prepareResumeDocumentAppend(
        alloc,
        bytes,
        cols,
        raw_start,
        raw_end,
        close_endpoint,
        .{
            .resume_bytes = start.resume_bytes,
            .cursor_col = start.cursor_col,
            .pending_wrap = start.pending_wrap,
        },
        true,
    );
}

const ResizeHistoryTargetTestHost = struct {
    const State = enum { invalid, stable, recovering };
    layout: types.Layout,
    committed_frame_layout: struct {
        terminal_cols: u16,
        terminal_rows: u16,
    },
    resize_history_row_delta: ?i32 = null,
    terminal_reset_pending: bool = false,
    transcript_commit_state: State = .invalid,
    stable_selection: ?ViewportSelection = null,
    stable_visual_offset: u32 = 0,
    stable_origin: ?MeasuredHistoryOrigin = null,
    origin_projection: ?MeasuredHistoryOriginProjection = null,
    recovery_accepted_visual_offset: ?u32 = null,
    recovery_source_cols: u16 = 0,
    recovery_flow_matches: bool = true,

    const StableProjection = struct {
        selection: ViewportSelection,
        visual_offset: u32,
        measured_history_origin: ?MeasuredHistoryOrigin = null,
    };

    const MeasuredProjection = union(enum) {
        stable,
        recovering: struct {
            accepted_visual_offset: u32,
            source_cols: u16,
        },
    };

    pub fn measuredHistoryOriginForFlow(self: *const ResizeHistoryTargetTestHost, _: []const u8) ?MeasuredHistoryOriginProjection {
        return self.origin_projection;
    }

    pub fn measuredResizeProjectionForFlow(self: *const ResizeHistoryTargetTestHost, _: []const u8) ?MeasuredProjection {
        return switch (self.transcript_commit_state) {
            .invalid => null,
            .stable => if (self.stable_selection != null) .stable else null,
            .recovering => if (self.recovery_flow_matches and self.recovery_source_cols > 0)
                if (self.recovery_accepted_visual_offset) |offset|
                    .{ .recovering = .{
                        .accepted_visual_offset = offset,
                        .source_cols = self.recovery_source_cols,
                    } }
                else
                    null
            else
                null,
        };
    }

    pub fn stableTranscriptProjectionForFlow(self: *const ResizeHistoryTargetTestHost, _: []const u8) ?StableProjection {
        if (self.transcript_commit_state != .stable) return null;
        const selection = self.stable_selection orelse return null;
        return .{
            .selection = selection,
            .visual_offset = self.stable_visual_offset,
            .measured_history_origin = self.stable_origin,
        };
    }
};

fn testInitPreparedForResizeHistory(batch: *const TestTranscriptBatch) PreparedTranscriptSurfacePaint {
    return .{
        .bytes = batch.transcript_bytes,
        .source_visible_lines = batch.lines,
        .source_line_visual_rows = batch.line_visual_rows,
        .selection = .{
            .top_row = 1,
            .bottom_row = 8,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = batch.lines.len,
        },
        .total_lines = batch.lines.len,
        .transcript_ends_with_newline = batch.ends_with_newline,
    };
}

fn testEmptyResizeHistorySource(bytes: []u8, cols: u16) TranscriptPreparationSource {
    return .{
        .bytes = bytes,
        .preview = .{ .natural_visual_rows = 1 },
        .tail_kind = null,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 1,
        .welcome_cut_line = null,
        .welcome_boundary = null,
        .cols = cols,
    };
}

fn testBuildNumberedFlow(alloc: Allocator, line_count: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (0..line_count) |index| {
        try out.writer.print("row {d:0>3}\n", .{index});
    }
    return out.toOwnedSlice();
}

test "resize history target bounds overshoot by reset state and zero-delta restore" {
    const alloc = std.testing.allocator;
    const flow = try testBuildNumberedFlow(alloc, 37);
    defer alloc.free(flow);
    var batch = try transcriptTestBatch(alloc, flow, 24);
    defer batch.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 37), batch.lines.len);

    const source = testEmptyResizeHistorySource(batch.transcript_bytes, 24);
    const stable_sel = ViewportSelection{
        .top_row = 1,
        .bottom_row = 8,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = batch.lines.len,
    };

    // Overshoot during pending reset returns null so the caller uses the full
    // natural viewport (start_line 29, 0 unused rows for 37 rows / 8 visible).
    {
        var host = ResizeHistoryTargetTestHost{
            .layout = testLayout(24, 12, 8),
            .committed_frame_layout = .{ .terminal_cols = 80, .terminal_rows = 40 },
            .resize_history_row_delta = 80,
            .terminal_reset_pending = true,
            .transcript_commit_state = .stable,
            .stable_selection = stable_sel,
        };
        var prepared = testInitPreparedForResizeHistory(&batch);
        defer prepared.deinit(alloc);
        var start_flow_offset: ?usize = null;
        try std.testing.expectEqual(
            @as(?u32, null),
            try resolveResizeHistoryTarget(&host, alloc, &prepared, batch.transcript_bytes, &source, &start_flow_offset),
        );
    }

    // Overshoot during light resize clamps to the final visual row (36).
}

test "resize history target clamps light-resize overshoot to final visual row" {
    const alloc = std.testing.allocator;
    const flow = try testBuildNumberedFlow(alloc, 37);
    defer alloc.free(flow);
    var batch = try transcriptTestBatch(alloc, flow, 24);
    defer batch.deinit(alloc);
    var source = testEmptyResizeHistorySource(batch.transcript_bytes, 24);
    const stable_sel = ViewportSelection{
        .top_row = 1,
        .bottom_row = 8,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = batch.lines.len,
    };

    {
        var host = ResizeHistoryTargetTestHost{
            .layout = testLayout(24, 12, 8),
            .committed_frame_layout = .{ .terminal_cols = 80, .terminal_rows = 40 },
            .resize_history_row_delta = 80,
            .terminal_reset_pending = false,
            .transcript_commit_state = .stable,
            .stable_selection = stable_sel,
        };
        var prepared = testInitPreparedForResizeHistory(&batch);
        defer prepared.deinit(alloc);
        var start_flow_offset: ?usize = null;
        try std.testing.expectEqual(
            @as(?u32, 36),
            try resolveResizeHistoryTarget(&host, alloc, &prepared, batch.transcript_bytes, &source, &start_flow_offset),
        );
    }

    // Exact boundary (target == total_visual_rows) behaves as overshoot;
    // empty trailing assistant tail nomination (tail_start == bytes.len) does too.
    for ([_]?usize{ null, batch.transcript_bytes.len }) |tail_start| {
        source.finality.assistant_tail_start = tail_start;
        for ([_]bool{ true, false }) |reset_pending| {
            var host = ResizeHistoryTargetTestHost{
                .layout = testLayout(24, 12, 8),
                .committed_frame_layout = .{ .terminal_cols = 80, .terminal_rows = 40 },
                .resize_history_row_delta = 37,
                .terminal_reset_pending = reset_pending,
                .transcript_commit_state = .stable,
                .stable_selection = stable_sel,
            };
            var prepared = testInitPreparedForResizeHistory(&batch);
            defer prepared.deinit(alloc);
            var start_flow_offset: ?usize = null;
            const expected: ?u32 = if (reset_pending) null else 36;
            try std.testing.expectEqual(
                expected,
                try resolveResizeHistoryTarget(&host, alloc, &prepared, batch.transcript_bytes, &source, &start_flow_offset),
            );
        }
    }
    source.finality.assistant_tail_start = null;

    // Zero-delta restore whose stored origin sits at total_visual_rows rebases
    // to null instead of returning an all-blank offset.
}

test "resize history target zero-delta restore rebases at end and zero visual rows" {
    const alloc = std.testing.allocator;
    const flow = try testBuildNumberedFlow(alloc, 37);
    defer alloc.free(flow);
    var batch = try transcriptTestBatch(alloc, flow, 24);
    defer batch.deinit(alloc);
    const source = testEmptyResizeHistorySource(batch.transcript_bytes, 24);
    const stable_sel = ViewportSelection{
        .top_row = 1,
        .bottom_row = 8,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = batch.lines.len,
    };

    {
        var host = ResizeHistoryTargetTestHost{
            .layout = testLayout(80, 12, 8),
            .committed_frame_layout = .{ .terminal_cols = 40, .terminal_rows = 12 },
            .resize_history_row_delta = 0,
            .terminal_reset_pending = false,
            .transcript_commit_state = .stable,
            .stable_selection = stable_sel,
            .origin_projection = .{
                .origin = .{ .source_cols = 80, .source_visual_offset = 37 },
                .current_cols = 40,
            },
        };
        var prepared = testInitPreparedForResizeHistory(&batch);
        defer prepared.deinit(alloc);
        var start_flow_offset: ?usize = null;
        try std.testing.expectEqual(
            @as(?u32, null),
            try resolveResizeHistoryTarget(&host, alloc, &prepared, batch.transcript_bytes, &source, &start_flow_offset),
        );
        try std.testing.expect(prepared.measured_history_origin_consumed);
    }

    // Synthetic zero visual rows must not panic, underflow, or restore offset 0.
}

test "resize history target handles synthetic zero visual rows without restoring zero" {
    const alloc = std.testing.allocator;
    {
        var single = try transcriptTestBatch(alloc, "x", 24);
        defer single.deinit(alloc);
        single.line_visual_rows[0] = 0;
        var zero_source = testEmptyResizeHistorySource(single.transcript_bytes, 24);
        var restore_host = ResizeHistoryTargetTestHost{
            .layout = testLayout(80, 12, 8),
            .committed_frame_layout = .{ .terminal_cols = 40, .terminal_rows = 12 },
            .resize_history_row_delta = 0,
            .transcript_commit_state = .stable,
            .origin_projection = .{
                .origin = .{ .source_cols = 80, .source_visual_offset = 0 },
                .current_cols = 40,
            },
        };
        var prepared = testInitPreparedForResizeHistory(&single);
        defer prepared.deinit(alloc);
        var start_flow_offset: ?usize = null;
        try std.testing.expectEqual(
            @as(?u32, null),
            try resolveResizeHistoryTarget(&restore_host, alloc, &prepared, single.transcript_bytes, &zero_source, &start_flow_offset),
        );

        for ([_]bool{ false, true }) |reset_pending| {
            var delta_host = ResizeHistoryTargetTestHost{
                .layout = testLayout(24, 12, 8),
                .committed_frame_layout = .{ .terminal_cols = 24, .terminal_rows = 12 },
                .resize_history_row_delta = 5,
                .terminal_reset_pending = reset_pending,
                .transcript_commit_state = .stable,
            };
            var prepared_delta = testInitPreparedForResizeHistory(&single);
            defer prepared_delta.deinit(alloc);
            var delta_flow_offset: ?usize = null;
            _ = try resolveResizeHistoryTarget(&delta_host, alloc, &prepared_delta, single.transcript_bytes, &zero_source, &delta_flow_offset);
        }
    }
}

test "resize history target clears measured endpoint when welcome bump overshoots on reset" {
    const alloc = std.testing.allocator;
    // A 45-column line splits at 24 cols into [0..24) (2 rows at 16) and
    // [24..45) (2 rows at 16), while continuous 16-col wrapping takes 3 rows.
    // row_delta = 3 lands at col 40 inside row 2 (measured_target = total - 1).
    const line = text_utils.repeat("w", 45);
    var batch = try transcriptTestBatch(alloc, line, 16);
    defer batch.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 3), batch.line_visual_rows[0]);

    var source = testEmptyResizeHistorySource(batch.transcript_bytes, 16);
    source.welcome_boundary = .{ .full_cut_line = 1, .tail_replay_line = 0 };

    var host = ResizeHistoryTargetTestHost{
        .layout = testLayout(16, 10, 6),
        .committed_frame_layout = .{ .terminal_cols = 24, .terminal_rows = 10 },
        .resize_history_row_delta = 3,
        .terminal_reset_pending = true,
        .transcript_commit_state = .stable,
        .stable_selection = .{
            .top_row = 1,
            .bottom_row = 6,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 1,
        },
        .stable_visual_offset = 0,
    };
    var prepared = testInitPreparedForResizeHistory(&batch);
    defer prepared.deinit(alloc);
    var start_flow_offset: ?usize = null;
    const target = try resolveResizeHistoryTarget(
        &host,
        alloc,
        &prepared,
        batch.transcript_bytes,
        &source,
        &start_flow_offset,
    );
    try std.testing.expectEqual(@as(?u32, null), target);
    try std.testing.expectEqual(@as(?usize, null), start_flow_offset);
    try std.testing.expectEqual(@as(?MeasuredHistoryEndpoint, null), prepared.measured_history_origin.?.endpoint);
}

test "resize history target fuzz invariants with fixed seed" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(20261229);
    const rng = prng.random();

    const BoundaryCase = struct {
        line_count: usize,
        long_line: bool,
        zero_visual_rows: bool,
        row_delta: i32,
        reset_pending: bool,
        anchor_state: ResizeHistoryTargetTestHost.State,
        empty_view: bool,
        use_tail: bool,
        tail_at_end: bool,
        use_welcome: bool,
        source_cols: u16,
        target_cols: u16,
    };
    const boundaries = [_]BoundaryCase{
        .{ .line_count = 1, .long_line = false, .zero_visual_rows = true, .row_delta = 0, .reset_pending = false, .anchor_state = .stable, .empty_view = true, .use_tail = false, .tail_at_end = false, .use_welcome = false, .source_cols = 40, .target_cols = 80 },
        .{ .line_count = 1, .long_line = false, .zero_visual_rows = true, .row_delta = 200, .reset_pending = true, .anchor_state = .stable, .empty_view = true, .use_tail = false, .tail_at_end = false, .use_welcome = false, .source_cols = 40, .target_cols = 20 },
        .{ .line_count = 37, .long_line = false, .zero_visual_rows = false, .row_delta = 200, .reset_pending = true, .anchor_state = .stable, .empty_view = false, .use_tail = false, .tail_at_end = false, .use_welcome = false, .source_cols = 80, .target_cols = 24 },
        .{ .line_count = 37, .long_line = false, .zero_visual_rows = false, .row_delta = 37, .reset_pending = false, .anchor_state = .stable, .empty_view = false, .use_tail = true, .tail_at_end = true, .use_welcome = false, .source_cols = 80, .target_cols = 24 },
        .{ .line_count = 1, .long_line = true, .zero_visual_rows = false, .row_delta = 2, .reset_pending = true, .anchor_state = .stable, .empty_view = false, .use_tail = false, .tail_at_end = false, .use_welcome = true, .source_cols = 24, .target_cols = 16 },
        .{ .line_count = 12, .long_line = false, .zero_visual_rows = false, .row_delta = 10, .reset_pending = true, .anchor_state = .invalid, .empty_view = false, .use_tail = false, .tail_at_end = false, .use_welcome = false, .source_cols = 80, .target_cols = 40 },
        .{ .line_count = 200, .long_line = false, .zero_visual_rows = false, .row_delta = -50, .reset_pending = false, .anchor_state = .recovering, .empty_view = true, .use_tail = false, .tail_at_end = false, .use_welcome = true, .source_cols = 60, .target_cols = 40 },
    };

    const total_runs = boundaries.len + 1000;
    for (0..total_runs) |run_index| {
        const is_boundary = run_index < boundaries.len;
        const zero_visual_rows = if (is_boundary) boundaries[run_index].zero_visual_rows else rng.intRangeAtMost(u8, 0, 39) == 0;
        const long_line = if (is_boundary) boundaries[run_index].long_line else rng.boolean();
        const source_cols: u16 = if (is_boundary) boundaries[run_index].source_cols else rng.intRangeAtMost(u16, 12, 60);
        const target_cols: u16 = if (is_boundary) boundaries[run_index].target_cols else rng.intRangeAtMost(u16, 8, 60);
        const line_count: usize = if (is_boundary)
            boundaries[run_index].line_count
        else if (zero_visual_rows)
            1
        else if (long_line)
            rng.intRangeAtMost(usize, 1, 24)
        else
            rng.intRangeAtMost(usize, 1, 200);

        var flow_buf: std.Io.Writer.Allocating = .init(alloc);
        defer flow_buf.deinit();
        if (long_line and !zero_visual_rows) {
            const first_len = rng.intRangeAtMost(usize, 20, 65);
            for (0..first_len) |i| try flow_buf.writer.writeByte(@intCast('a' + (i % 26)));
            if (line_count > 1) {
                try flow_buf.writer.writeByte('\n');
                for (1..line_count) |i| {
                    if (i + 1 == line_count and rng.boolean()) {
                        try flow_buf.writer.print("l{d:0>3}", .{i});
                    } else {
                        try flow_buf.writer.print("l{d:0>3}\n", .{i});
                    }
                }
            }
        } else {
            for (0..line_count) |i| {
                if (i + 1 == line_count and rng.boolean()) {
                    try flow_buf.writer.print("r{d:0>3}", .{i});
                } else {
                    try flow_buf.writer.print("r{d:0>3}\n", .{i});
                }
            }
        }

        var batch = try transcriptTestBatch(alloc, flow_buf.written(), target_cols);
        defer batch.deinit(alloc);
        if (zero_visual_rows) {
            for (batch.line_visual_rows) |*vr| vr.* = 0;
        }
        const total_visual_rows = totalVisualRows(batch.line_visual_rows);

        const row_delta: i32 = if (is_boundary) boundaries[run_index].row_delta else rng.intRangeAtMost(i32, -50, 200);
        const reset_pending = if (is_boundary) boundaries[run_index].reset_pending else rng.boolean();
        const anchor_state: ResizeHistoryTargetTestHost.State = if (is_boundary)
            boundaries[run_index].anchor_state
        else switch (rng.intRangeAtMost(u8, 0, 2)) {
            0 => .invalid,
            1 => .stable,
            else => .recovering,
        };
        const empty_view = if (is_boundary) boundaries[run_index].empty_view else rng.intRangeAtMost(u8, 0, 4) == 0;
        const committed_offset: u32 = if (empty_view)
            total_visual_rows
        else if (total_visual_rows == 0)
            0
        else
            rng.intRangeAtMost(u32, 0, total_visual_rows);

        var source = testEmptyResizeHistorySource(batch.transcript_bytes, target_cols);
        const use_welcome = if (is_boundary) boundaries[run_index].use_welcome else rng.boolean();
        if (use_welcome and batch.lines.len > 0) {
            const full_cut = rng.intRangeAtMost(usize, 1, batch.lines.len);
            const tail_replay = rng.intRangeAtMost(usize, 0, full_cut);
            source.welcome_boundary = .{ .full_cut_line = full_cut, .tail_replay_line = tail_replay };
        }
        const use_tail = if (is_boundary) boundaries[run_index].use_tail else rng.boolean();
        if (use_tail) {
            const tail_at_end = if (is_boundary) boundaries[run_index].tail_at_end else rng.intRangeAtMost(u8, 0, 3) == 0;
            source.finality.assistant_tail_start = if (tail_at_end)
                batch.transcript_bytes.len
            else
                rng.intRangeAtMost(usize, 0, batch.transcript_bytes.len);
        }

        var stable_sel = ViewportSelection{
            .top_row = 1,
            .bottom_row = 8,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = batch.lines.len,
        };
        setSelectionVisualOffset(&stable_sel, batch.line_visual_rows, committed_offset);
        const restore_offset: u32 = if (total_visual_rows == 0) 0 else rng.intRangeAtMost(u32, 0, total_visual_rows + 4);
        const use_origin = rng.boolean() or (is_boundary and row_delta == 0);

        var host = ResizeHistoryTargetTestHost{
            .layout = testLayout(target_cols, 12, 8),
            .committed_frame_layout = .{ .terminal_cols = source_cols, .terminal_rows = 12 },
            .resize_history_row_delta = row_delta,
            .terminal_reset_pending = reset_pending,
            .transcript_commit_state = anchor_state,
            .stable_selection = if (anchor_state == .stable) stable_sel else null,
            .stable_visual_offset = committed_offset,
            .origin_projection = if (use_origin) .{
                .origin = .{ .source_cols = target_cols, .source_visual_offset = restore_offset },
                .current_cols = target_cols -| 4,
            } else null,
            .recovery_accepted_visual_offset = if (anchor_state == .recovering) committed_offset else null,
            .recovery_source_cols = source_cols,
        };

        var prepared = testInitPreparedForResizeHistory(&batch);
        defer prepared.deinit(alloc);
        var start_flow_offset: ?usize = null;
        const result = try resolveResizeHistoryTarget(
            &host,
            alloc,
            &prepared,
            batch.transcript_bytes,
            &source,
            &start_flow_offset,
        );

        if (reset_pending and anchor_state == .invalid) {
            try std.testing.expectEqual(@as(?u32, null), result);
            try std.testing.expectEqual(@as(?usize, null), start_flow_offset);
            continue;
        }
        if (result == null) {
            try std.testing.expectEqual(@as(?usize, null), start_flow_offset);
            if (row_delta > 0) {
                if (prepared.measured_history_origin) |origin| {
                    try std.testing.expectEqual(@as(?MeasuredHistoryEndpoint, null), origin.endpoint);
                }
            }
            continue;
        }

        const target = result.?;
        if (total_visual_rows > 0) {
            try std.testing.expect(target < total_visual_rows);
        }
        if (start_flow_offset) |flow_offset| {
            const projection = visualProjectionForFlowOffset(
                prepared.batch(),
                prepared.sourceVisualRows(),
                target_cols,
                flow_offset,
            ) orelse return error.TestExpectedFlowProjection;
            try std.testing.expect(!projection.exact);
            try std.testing.expectEqual(target, projection.visual_offset);
            if (source.welcome_boundary != null and
                source.finality.assistant_tail_start == null and
                row_delta > 0)
            {
                try std.testing.expectEqual(
                    target,
                    preserveWelcomeReplayBoundary(target, row_delta, source.welcome_boundary, prepared.sourceVisualRows()),
                );
            }
            if (source.finality.assistant_tail_start) |tail_start| {
                try std.testing.expect(target <= visualRowsBeforeFlowOffset(&prepared, tail_start));
            }
        }

        // Cross-check against an unclamped, non-reset run to confirm
        // overshoot under reset_pending returned null and endpoint cleared on change.
        if (row_delta != 0 or host.origin_projection == null or
            host.layout.cols != host.origin_projection.?.origin.source_cols or
            host.layout.cols <= host.origin_projection.?.current_cols)
        {
            var base_source = source;
            base_source.welcome_boundary = null;
            base_source.finality.assistant_tail_start = null;
            var base_host = host;
            base_host.terminal_reset_pending = false;
            var base_prepared = testInitPreparedForResizeHistory(&batch);
            defer base_prepared.deinit(alloc);
            var base_flow_offset: ?usize = null;
            const base_result = try resolveResizeHistoryTarget(
                &base_host,
                alloc,
                &base_prepared,
                batch.transcript_bytes,
                &base_source,
                &base_flow_offset,
            );
            if (base_result) |base_target| {
                var raw_target = preserveWelcomeReplayBoundary(
                    base_target,
                    row_delta,
                    source.welcome_boundary,
                    prepared.sourceVisualRows(),
                );
                if (source.finality.assistant_tail_start) |tail_start| {
                    raw_target = @min(raw_target, visualRowsBeforeFlowOffset(&prepared, tail_start));
                }
                if (reset_pending and total_visual_rows > 0 and raw_target >= total_visual_rows) {
                    return error.TestExpectedNullOnResetOvershoot;
                }
                if (target != base_target and base_flow_offset != null) {
                    try std.testing.expectEqual(@as(?usize, null), start_flow_offset);
                    if (prepared.measured_history_origin) |origin| {
                        try std.testing.expectEqual(@as(?MeasuredHistoryEndpoint, null), origin.endpoint);
                    }
                }
            }
        }
    }
}
