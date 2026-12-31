const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const display_width = @import("../../core/shared/display_width.zig");
const io_mod = @import("../../core/shared/io.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const types = @import("../../core/shared/types.zig");
const session_child_store = @import("../../core/session/session_child_store.zig");
const command_replay_store = @import("../../core/session/command_replay_store.zig");
const command_output_content = @import("../../core/tooling/command_output_content.zig");
const full_transcript_screen = @import("../full_transcript_screen.zig");
const input_visual_layout = @import("../input/visual_layout.zig");
const render_engine = @import("../render_engine.zig");
const command_output_runtime = @import("command_output_runtime.zig");
const source_preparation = @import("source_preparation.zig");
const transcript_painter = @import("painter.zig");
const transcript_runtime = @import("runtime.zig");
const transcript_store = @import("store.zig");
const ui_render = @import("../render.zig");
const user_message_card = @import("../assistant/user_message_card.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const text_utils = @import("../../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const Layout = types.Layout;
const Metrics = types.Metrics;
const transcript_blocks = render_engine.transcript_blocks;
const viewport_selection = render_engine.viewport_selection;
const transcript_measure = @import("../render_engine/transcript_measure.zig");

const RawEntryClass = transcript_blocks.RawEntryClass;
const Styles = transcript_blocks.Styles;
const ToolDetailRecord = transcript_blocks.ToolDetailRecord;
const TranscriptPreparationSource = transcript_runtime.TranscriptPreparationSource;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const TranscriptBuffer = viewport_selection.TranscriptBuffer;
const VisibleTranscriptLine = viewport_selection.VisibleTranscriptLine;
fn renderEntriesToBytes(alloc: Allocator, entries: []const transcript_blocks.TranscriptEntry, cols: u16) ![]u8 {
    return transcript_blocks.renderEntriesToBytes(alloc, entries, cols, .{});
}
const visualRowsForLine = transcript_blocks.visualRowsForLine;

fn resolveAndSealTranscriptTransitionForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    source: *TranscriptPreparationSource,
    prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
    target_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
    plan: *render_engine.paint_plan.PaintPlan,
    scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
) !transcript_runtime.TranscriptTransition {
    const scroll_facts = try runtime.prepareTranscriptScrollFactsForFrame(
        alloc,
        prepared,
        false,
        false,
    );
    const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
        runtime.committed_frame_layout.transcript_area,
        plan.invalidation,
    );
    const resolved = try runtime.resolveTranscriptTransitionTargetForFrame(
        alloc,
        source,
        prepared,
        target_layout,
        scroll_plan,
        scroll_facts,
        destructive_invalidation,
        false,
    );
    plan.viewport = resolved.target.selection;
    if (plan.cursor_target) |*cursor| {
        cursor.row = resolved.target.cursor_row;
        cursor.col = resolved.target.cursor_col;
    }
    return runtime.sealTranscriptTransition(
        alloc,
        source,
        prepared,
        plan,
        resolved,
    );
}

fn finalizeTranscriptTransitionForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    source: *TranscriptPreparationSource,
    prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
    target_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
    plan: *render_engine.paint_plan.PaintPlan,
    scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
    footer_reservation_changed: bool,
    replay_displaced_footer_history: bool,
) !transcript_runtime.TranscriptTransition {
    const scroll_facts = try runtime.prepareTranscriptScrollFactsForFrame(
        alloc,
        prepared,
        footer_reservation_changed,
        replay_displaced_footer_history,
    );
    const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
        runtime.committed_frame_layout.transcript_area,
        plan.invalidation,
    );
    const resolved = try runtime.resolveTranscriptTransitionTargetForFrame(
        alloc,
        source,
        prepared,
        target_layout,
        scroll_plan,
        scroll_facts,
        destructive_invalidation,
        false,
    );
    plan.viewport = resolved.target.selection;
    if (plan.cursor_target) |*cursor| {
        cursor.row = resolved.target.cursor_row;
        cursor.col = resolved.target.cursor_col;
    }
    return runtime.sealTranscriptTransition(
        alloc,
        source,
        prepared,
        plan,
        resolved,
    );
}

fn remainingInlineRowsForTest(runtime: *const TranscriptRuntime) u32 {
    return switch (runtime.transcript_commit_state) {
        .invalid, .stable => 0,
        .recovering => |receipt| @as(u32, receipt.remaining_resize_reflow_rows) + receipt.remaining_semantic_rows,
    };
}

fn isLifecyclePinnedForTest(runtime: *const TranscriptRuntime, entry_id: u32) bool {
    for (runtime.notebook.entries.items) |entry| {
        if (entry != .raw_bytes or entry.raw_bytes.id != entry_id) continue;
        return entry.raw_bytes.lifecycle_pinned;
    }
    return false;
}

fn buildFullTranscriptProjectionForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
) !full_transcript_screen.Projection {
    const tool_group_projection = @import("tool_group_projection.zig");
    runtime.full_transcript = runtime.full_transcript.prepare_projection(runtime.layout.cols);
    var relationships = try tool_group_projection.buildExpandedRelationshipsInterruptible(
        alloc,
        runtime.notebook.entries.items,
        runtime.notebook.tool_details.items,
        null,
    );
    defer relationships.deinit(alloc);
    var entry_actions = try tool_group_projection.materializeExpandedRelationshipsRangeInterruptible(
        alloc,
        &relationships,
        0,
        runtime.layout.cols,
        null,
    );
    defer entry_actions.deinit(alloc);
    return full_transcript_screen.buildProjectionWithEntryActionsAndTailInterruptible(
        alloc,
        runtime.notebook.entries.items,
        runtime.notebook.tool_details.items,
        runtime.notebook.command_output_blocks.items,
        runtime.command_output_render.styles,
        runtime.layout.cols,
        runtime.fullTranscriptAnchorEntryId(),
        null,
        entry_actions.entry_actions.items,
        .{
            .entries = runtime.assistant_tail.items,
            .last_line = runtime.tail_last_line,
        },
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn resolveVisibleLineForTest(line: VisibleTranscriptLine, buf: TranscriptBuffer) []const u8 {
    return switch (line) {
        .transcript => |t| t.ref.resolve(buf),
    };
}

fn previewTranscriptFlowForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
) !render_engine.frame_layout.TranscriptFlowPreview {
    var source = try source_preparation.prepareTranscriptSource(runtime, alloc, null);
    defer source.deinit(alloc);
    return source.preview;
}

fn prepareRetentionSourceForTest(
    runtime: anytype,
    alloc: Allocator,
) !TranscriptPreparationSource {
    var source = try source_preparation.prepareTranscriptSource(runtime, alloc, null);
    errdefer source.deinit(alloc);
    try source.ensureLineIndex(alloc);
    return source;
}

fn rawEntryClassForTest(runtime: *const TranscriptRuntime, entry_id: u32) ?RawEntryClass {
    for (runtime.notebook.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) return entry.raw_bytes.class;
    }
    return null;
}

fn commandOutputTestRuntime(sink: std.Io.File) TranscriptRuntime {
    return .{
        .stdout_file = sink,
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
        },
    };
}

fn testSelection(start_line: usize) viewport_selection.ViewportSelection {
    return .{
        .top_row = 1,
        .bottom_row = 4,
        .start_line = start_line,
        .partial_skip_rows = 0,
        .line_count = 16,
    };
}

fn transcriptTestLayout(cols: u16, rows: u16, content_bottom: u16) Layout {
    return .{
        .rows = rows,
        .cols = cols,
        .content_bottom = content_bottom,
        .divider_top_row = content_bottom + 1,
        .input_row = content_bottom + 2,
    };
}

fn makeLongPastePrompt(alloc: Allocator, line_count: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("LONG_PASTE_FIRST_MARKER\n");
    var index: usize = 0;
    while (index < line_count) : (index += 1) {
        try out.writer.print("long-paste-line-{d}\n", .{index});
    }
    try out.writer.writeAll("LONG_PASTE_LAST_MARKER\n");
    return out.toOwnedSlice();
}

fn installStableAnchorWithOriginForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    flow: []const u8,
    selection: viewport_selection.ViewportSelection,
    visual_offset: u32,
    cursor_row: u16,
    cursor_col: u16,
    layout_id: u64,
    measured_history_origin: ?transcript_painter.MeasuredHistoryOrigin,
) !void {
    try commitStableAnchorWithOriginForTest(runtime, alloc, flow, selection, visual_offset, cursor_row, cursor_col, layout_id, measured_history_origin);
    try transcript_runtime.paintCommittedViewIntoShadowForTest(runtime, null);
}

fn commitStableAnchorWithOriginForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    flow: []const u8,
    selection: viewport_selection.ViewportSelection,
    visual_offset: u32,
    cursor_row: u16,
    cursor_col: u16,
    layout_id: u64,
    measured_history_origin: ?transcript_painter.MeasuredHistoryOrigin,
) !void {
    var target_cache: std.ArrayList(u8) = .empty;
    errdefer target_cache.deinit(alloc);
    try target_cache.appendSlice(alloc, flow);
    var transition = transcript_runtime.TranscriptTransition{
        .history_settle_pending = false,
        .resize_reflow_rows = 0,
        .semantic_rows = 0,
        .semantic_progress_rows = 0,
        .recovery_projection_deferred = false,
        .recovery_tracks_semantic_progress = false,
        .history_behind_live_view = false,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
        .scroll_plan = render_engine.frame_scroll_plan.FrameScrollPlan.none(
            runtime.layout.rows,
            runtime.owned_top_row,
        ),
        .document_append = .{},
        .materialized_without_append = .{},
        .target_flow = try alloc.dupe(u8, flow),
        .target_cache = target_cache,
        .target_cache_origin_untrimmed = runtime.notebook.transcript_cache_origin_untrimmed,
        .target_layout = .{
            .layout_id = layout_id,
            .owned_top = runtime.owned_top_row,
            .owned_band = .{ .top = runtime.owned_top_row, .bottom = runtime.layout.rows },
            .body_area = .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
            .transcript_area = .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
            .footer_area = .{ .top = runtime.layout.content_bottom + 1, .bottom = runtime.layout.rows },
            .solved_frame_height = runtime.layout.rows - runtime.owned_top_row + 1,
            .terminal_rows = runtime.layout.rows,
            .terminal_cols = runtime.layout.cols,
        },
        .selection = selection,
        .visual_offset = visual_offset,
        .history_visual_offset = visual_offset,
        .total_visual_rows = visual_offset + 64,
        .cursor_row = cursor_row,
        .cursor_col = cursor_col,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = cursor_row,
        .trace_transcript_frame = false,
        .trace_visible_rows = selection.bottom_row - selection.top_row + 1,
        .measured_history_origin = measured_history_origin,
    };
    defer transition.deinit(alloc);
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 0,
            .changed_cells = 0,
            .full_repaint = false,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = cursor_row,
            .committed_cursor_col = cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
}

fn installStableAnchorForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    flow: []const u8,
    selection: viewport_selection.ViewportSelection,
    visual_offset: u32,
    cursor_row: u16,
    cursor_col: u16,
    layout_id: u64,
) !void {
    return installStableAnchorWithOriginForTest(
        runtime,
        alloc,
        flow,
        selection,
        visual_offset,
        cursor_row,
        cursor_col,
        layout_id,
        null,
    );
}

fn stableHistoryVisualOffsetForTest(runtime: *const TranscriptRuntime) !u32 {
    return switch (runtime.transcript_commit_state) {
        .stable => |anchor| anchor.history_visual_offset,
        .invalid, .recovering => error.TestExpectedStableTranscript,
    };
}

fn expectStableNormalBufferRecoveryForTest(
    runtime: *const TranscriptRuntime,
    expected_history_visual_offset: u32,
) !void {
    switch (runtime.transcript_commit_state) {
        .stable => |anchor| {
            try std.testing.expect(anchor.normal_buffer_recovery_pending);
            try std.testing.expectEqual(
                expected_history_visual_offset,
                anchor.history_visual_offset,
            );
        },
        .invalid, .recovering => return error.TestExpectedStableTranscript,
    }
}

fn testPaintPlan(
    runtime: *const TranscriptRuntime,
    selection: viewport_selection.ViewportSelection,
) render_engine.paint_plan.PaintPlan {
    const footer_top = runtime.layout.content_bottom + 1;
    return .{
        .layout = runtime.layout,
        .viewport = selection,
        .footer = .{
            .top = footer_top,
            .top_divider = footer_top,
            .banner = footer_top,
            .banner_active = false,
            .input_base = @min(footer_top + 1, runtime.layout.rows),
            .picker_divider = @min(footer_top + 2, runtime.layout.rows),
            .picker_start = runtime.layout.rows,
            .bottom_divider = @min(footer_top + 2, runtime.layout.rows),
            .hint = runtime.layout.rows,
            .total_rows = runtime.layout.rows - footer_top + 1,
        },
        .activity = null,
        .preserved_band = if (runtime.owned_top_row > 1)
            .{ .top = 1, .bottom = runtime.owned_top_row - 1, .owner = .preserved_shell }
        else
            render_engine.paint_plan.FrameBand.empty(.preserved_shell),
        .transcript_band = .{
            .top = runtime.owned_top_row,
            .bottom = runtime.layout.content_bottom,
            .owner = .transcript,
        },
        .activity_band = render_engine.paint_plan.FrameBand.empty(.activity),
        .footer_band = .{
            .top = footer_top,
            .bottom = runtime.layout.rows,
            .owner = .footer,
        },
        .invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = selection.bottom_row, .col = 1, .visible = true },
    };
}

fn testSource(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
) !TranscriptPreparationSource {
    return .{
        .bytes = try alloc.dupe(u8, bytes),
        .preview = .{ .natural_visual_rows = 4 },
        .tail_kind = null,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 1,
        .welcome_cut_line = null,
        .welcome_boundary = null,
        .cols = cols,
    };
}

fn testSourceWithReplaceableTail(
    alloc: Allocator,
    bytes: []const u8,
    cols: u16,
    replaceable_start: usize,
) !TranscriptPreparationSource {
    var source = try testSource(alloc, bytes, cols);
    source.replaceable_last_line = true;
    source.replaceable_start = replaceable_start;
    return source;
}

fn prepareTestSourceForCurrentArea(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    source: *const TranscriptPreparationSource,
) !transcript_painter.PreparedTranscriptSurfacePaint {
    var metrics: Metrics = .{};
    return runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        source,
        .{
            .top = runtime.owned_top_row,
            .bottom = runtime.layout.content_bottom,
        },
    );
}

fn preparedVisualOffsetForTest(
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
) u32 {
    var offset: u32 = 0;
    const end = @min(
        prepared.selection.start_line,
        prepared.sourceVisualRows().len,
    );
    for (prepared.sourceVisualRows()[0..end]) |rows| offset += rows;
    return offset + prepared.selection.partial_skip_rows;
}

test "unchanged transcript keeps stable projection during footer reflow" {
    const alloc = std.testing.allocator;
    const flow =
        "line 00\n" ++
        "line 01\n" ++
        "line 02\n" ++
        "line 03\n" ++
        "line 04\n" ++
        "line 05\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(60, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};

    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var compact = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(
        alloc,
        &metrics,
        &source,
        .{ .top = 1, .bottom = 4 },
        false,
    );
    defer compact.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), compact.selection.start_line);
    try installStableAnchorWithOriginForTest(
        &runtime,
        alloc,
        flow,
        compact.selection,
        preparedVisualOffsetForTest(&compact),
        compact.cursor.cursor_row,
        compact.cursor.cursor_col,
        800,
        .{
            .source_cols = runtime.layout.cols,
            .source_visual_offset = preparedVisualOffsetForTest(&compact),
        },
    );

    var expanded = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(
        alloc,
        &metrics,
        &source,
        .{ .top = 1, .bottom = 6 },
        true,
    );
    defer expanded.deinit(alloc);

    try std.testing.expectEqual(compact.selection.start_line, expanded.selection.start_line);
    try std.testing.expectEqual(compact.selection.last_visible_row, expanded.selection.last_visible_row);
}

test "structured user turn source keeps full prompt beyond byte cache cap" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 18, 14),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 256 },
    };
    defer runtime.deinit(alloc);

    const prompt = try makeLongPastePrompt(alloc, 512);
    try std.testing.expect(prompt.len > runtime.notebook.max_transcript_bytes);
    _ = try transcript_store.appendUserTurnOwnedForTest(&runtime, alloc, .{
        .text = prompt,
        .images = &.{},
    });
    const assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&runtime, alloc);
    const assistant = transcript_store.lookupAssistantSegments(&runtime, assistant_id) orelse unreachable;
    try assistant.text.appendSlice(alloc, "assistant after long prompt\n");

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);

    try std.testing.expect(source.bytes.len > runtime.notebook.max_transcript_bytes);
    try std.testing.expect(std.mem.find(u8, source.bytes, "LONG_PASTE_FIRST_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "LONG_PASTE_LAST_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "assistant after long prompt") != null);
}

test "finalize transcript transition rejects frame inline row mismatch" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var source = try testSource(alloc, "line\n", runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &source,
    );
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 0), runtime.planTranscriptScrollForFrame(&prepared, false, false).planned_rows);

    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        1,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        resolveAndSealTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source,
            &prepared,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
            &plan,
            scroll_plan,
        ),
    );
}

test "child full transcript finalizer consumes one complete transition" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try std.testing.expect(
        runtime.setTranscriptPresentationDepth(.full),
    );

    var source = try testSource(alloc, "child full transcript\n", runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &source,
    );
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try finalizeTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
        false,
        false,
    );
    defer transition.deinit(alloc);

    runtime.consumeFrameScrollCommit(alloc, scroll_plan, .{
        .bytes_written = 1,
        .changed_cells = 1,
        .full_repaint = true,
        .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
        .document_append_committed = !transition.document_append.isEmpty(),
        .committed_cursor_row = transition.cursor_row,
        .committed_cursor_col = transition.cursor_col,
        .shadow_state = .committed,
        .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
    }, &transition);

    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
    try std.testing.expectEqual(
        transition.target_layout.layout_id,
        runtime.committed_frame_layout.layout_id,
    );
}

fn commitPreparedForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    source: *TranscriptPreparationSource,
    prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
) !void {
    const facts = runtime.planTranscriptScrollForFrame(prepared, false, false);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        runtime,
        alloc,
        source,
        prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
            .document_append_committed = !transition.document_append.isEmpty(),
            .committed_cursor_row = transition.cursor_row,
            .committed_cursor_col = transition.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
    try transcript_runtime.paintCommittedViewIntoShadowForTest(runtime, if (transition.recovery_projection_deferred) transition.visual_offset else null);
}

fn commitPreparedPartiallyForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    source: *TranscriptPreparationSource,
    prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
) !void {
    // The terminal takes no byte of the frame, so its cursor stays where the
    // frame before left it, as the shadow, the terminal's stand-in, shows.
    const shadow = runtime.shadow_vt orelse return error.TestNoShadow;
    const cursor_row = shadow.cursor_row;
    const cursor_col = shadow.cursor_col;
    const facts = runtime.planTranscriptScrollForFrame(prepared, false, false);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        runtime,
        alloc,
        source,
        prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = cursor_row,
            .committed_cursor_col = cursor_col,
            .shadow_state = .terminal_partial_write,
            .cut = scrollCutForTest(),
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
}

fn setPreparedVisualOffsetForTest(
    prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
    target: u32,
) !void {
    var remaining = target;
    var line_index: usize = 0;
    while (line_index < prepared.sourceVisualRows().len and
        remaining >= prepared.sourceVisualRows()[line_index]) : (line_index += 1)
    {
        remaining -= prepared.sourceVisualRows()[line_index];
    }
    if (line_index >= prepared.sourceVisualRows().len) {
        return error.TestExpectedRepresentableVisualOffset;
    }
    prepared.selection.start_line = line_index;
    prepared.selection.partial_skip_rows = @intCast(remaining);
    prepared.selection.line_count = prepared.sourceVisualRows().len;
}

const MeasuredEndpointMode = enum {
    seeded_exact,
    natural_null,
    seeded_inexact,
};

fn expectZeroReverseRestoresSourceOrigin(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    wide_source: *TranscriptPreparationSource,
    narrow_source: *TranscriptPreparationSource,
    positive_delta: i32,
    endpoint_mode: MeasuredEndpointMode,
) !void {
    var wide_prepared = try prepareTestSourceForCurrentArea(
        runtime,
        alloc,
        wide_source,
    );
    defer wide_prepared.deinit(alloc);
    const source_origin = preparedVisualOffsetForTest(&wide_prepared);
    try std.testing.expect(source_origin > 0);
    try installStableAnchorForTest(
        runtime,
        alloc,
        wide_source.bytes,
        wide_prepared.selection,
        source_origin,
        wide_prepared.cursor.cursor_row,
        wide_prepared.cursor.cursor_col,
        700,
    );

    runtime.layout = transcriptTestLayout(narrow_source.cols, 8, 4);
    runtime.resize_history_row_delta = positive_delta;
    var narrow_prepared = try prepareTestSourceForCurrentArea(
        runtime,
        alloc,
        narrow_source,
    );
    defer narrow_prepared.deinit(alloc);
    const natural_endpoint = if (narrow_prepared.measured_history_origin) |origin|
        origin.endpoint
    else
        null;
    if (endpoint_mode == .seeded_inexact) {
        try std.testing.expect(natural_endpoint == null);
    }
    if (endpoint_mode != .natural_null) {
        narrow_prepared.measured_history_origin = .{
            .source_cols = wide_source.cols,
            .source_visual_offset = source_origin,
            .endpoint = .{
                .span_start_flow_offset = 0,
                .flow_offset = 0,
                .hard_row_cols = wide_source.cols,
            },
        };
    }
    try std.testing.expectEqual(
        endpoint_mode != .natural_null,
        if (narrow_prepared.measured_history_origin) |origin|
            origin.endpoint != null
        else
            false,
    );
    const narrow_origin = preparedVisualOffsetForTest(&narrow_prepared);
    try std.testing.expect(narrow_origin > source_origin);
    try commitPreparedForTest(runtime, alloc, narrow_source, &narrow_prepared);
    const narrowed = runtime.stableTranscriptProjectionForFlow(
        wide_source.bytes,
    ) orelse return error.TestExpectedStableTranscript;
    const retained_origin = narrowed.measured_history_origin orelse
        return error.TestExpectedMeasuredHistoryOrigin;
    try std.testing.expectEqual(source_origin, retained_origin.source_visual_offset);
    try std.testing.expectEqual(wide_source.cols, retained_origin.source_cols);
    try std.testing.expectEqual(
        endpoint_mode != .natural_null,
        retained_origin.endpoint != null,
    );

    runtime.layout = transcriptTestLayout(wide_source.cols, 12, 8);
    runtime.resize_history_row_delta = 0;
    var restored = try prepareTestSourceForCurrentArea(
        runtime,
        alloc,
        wide_source,
    );
    defer restored.deinit(alloc);
    try std.testing.expectEqual(
        source_origin,
        preparedVisualOffsetForTest(&restored),
    );
}

fn totalVisualRowsForTest(line_rows: []const u16) u32 {
    var total: u32 = 0;
    for (line_rows) |rows| total += rows;
    return total;
}

test "semantic row identity remains exact beyond 65535 rows" {
    const alloc = std.testing.allocator;
    const row_count: usize = 65_540;
    var flow_writer: std.Io.Writer.Allocating = .init(alloc);
    defer flow_writer.deinit();
    for (0..row_count) |index| {
        if (index > 0) try flow_writer.writer.writeByte('\n');
        try flow_writer.writer.print("semantic-row-{d}", .{index});
    }
    const flow = flow_writer.written();

    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &source,
    );
    defer prepared.deinit(alloc);

    try std.testing.expectEqual(row_count, prepared.sourceVisualRows().len);
    try std.testing.expectEqual(
        @as(u32, @intCast(row_count)),
        totalVisualRowsForTest(prepared.sourceVisualRows()),
    );
    try std.testing.expectEqual(row_count - 8, prepared.selection.start_line);
    try std.testing.expectEqual(@as(u16, 0), prepared.selection.partial_skip_rows);

    const boundary_indices = [_]usize{ 65_534, 65_535, 65_536, row_count - 1 };
    for (boundary_indices) |index| {
        var marker_buf: [32]u8 = undefined;
        const marker = try std.mem.print(
            &marker_buf,
            "semantic-row-{d}",
            .{index},
        );
        try std.testing.expectEqual(
            @as(usize, 1),
            std.mem.count(u8, flow, marker),
        );
        try std.testing.expectEqualStrings(
            marker,
            resolveVisibleLineForTest(
                prepared.visible_lines.items[index],
                .{ .bytes = prepared.bytes },
            ),
        );
    }

    try commitPreparedForTest(&runtime, alloc, &source, &prepared);
    const stable = runtime.stableTranscriptProjectionForFlow(flow) orelse
        return error.TestExpectedStableTranscript;
    try std.testing.expectEqual(row_count - 8, stable.selection.start_line);
    try std.testing.expectEqual(
        @as(u32, @intCast(row_count - 8)),
        stable.visual_offset,
    );
    try std.testing.expectEqual(
        @as(u32, @intCast(row_count)),
        stable.total_visual_rows,
    );
}

/// Gives a hand-built prepared paint the visible lines of its own flow, each
/// referring to its own bytes, so a visual row maps to the flow offset where
/// it starts, as the screen proof reads it. Fails the test when the prepared
/// claims rows its flow does not lay out at `cols`: another number of lines,
/// or a line whose claimed rows are not its rows.
fn fillPreparedLinesFromFlowForTest(
    prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
    alloc: Allocator,
    cols: u16,
) !void {
    const claimed = prepared.line_visual_rows.items;
    try prepared.visible_lines.ensureTotalCapacity(alloc, claimed.len);
    var start: usize = 0;
    for (claimed, 0..) |rows, index| {
        if (start > prepared.bytes.len or (start == prepared.bytes.len and index > 0)) {
            std.debug.print("a prepared paint claims line {d} of a flow of {d} lines\n", .{ index, index });
            return error.TestPreparedClaimsRowsItsFlowDoesNotHave;
        }
        const rest = prepared.bytes[start..];
        const len = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line_rows = transcript_measure.visualRowsForLine(rest[0..len], cols);
        if (line_rows != rows) {
            std.debug.print("a prepared paint claims {d} rows for line {d} \"{s}\", which takes {d}\n", .{ rows, index, rest[0..len], line_rows });
            return error.TestPreparedClaimsRowsItsFlowDoesNotHave;
        }
        prepared.visible_lines.appendAssumeCapacity(.{
            .transcript = .{ .ref = .{ .ref = .{ .start = @intCast(start), .len = @intCast(len) } } },
        });
        start += len + 1;
    }
    if (start < prepared.bytes.len) {
        std.debug.print("a prepared paint claims {d} lines of a flow with more\n", .{claimed.len});
        return error.TestPreparedClaimsRowsItsFlowDoesNotHave;
    }
    prepared.selection.line_count = claimed.len;
    prepared.total_lines = claimed.len;
}

fn enterRendererDerivedSemanticRecovery(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    flow: []const u8,
    attempt_content_bottom: u16,
    accepted_semantic_rows: u16,
    replaceable_start: ?usize,
) !u32 {
    var stable_source = if (replaceable_start) |start|
        try testSourceWithReplaceableTail(alloc, flow, runtime.layout.cols, start)
    else
        try testSource(alloc, flow, runtime.layout.cols);
    defer stable_source.deinit(alloc);
    var stable_prepared = try prepareTestSourceForCurrentArea(
        runtime,
        alloc,
        &stable_source,
    );
    defer stable_prepared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), stable_prepared.selection.start_line);
    try std.testing.expectEqual(@as(u16, 0), stable_prepared.selection.partial_skip_rows);
    try installStableAnchorForTest(
        runtime,
        alloc,
        flow,
        stable_prepared.selection,
        0,
        stable_prepared.cursor.cursor_row,
        stable_prepared.cursor.cursor_col,
        91,
    );

    runtime.layout = transcriptTestLayout(
        runtime.layout.cols,
        runtime.layout.rows,
        attempt_content_bottom,
    );
    var attempt_source = if (replaceable_start) |start|
        try testSourceWithReplaceableTail(alloc, flow, runtime.layout.cols, start)
    else
        try testSource(alloc, flow, runtime.layout.cols);
    defer attempt_source.deinit(alloc);
    var attempt_prepared = try prepareTestSourceForCurrentArea(
        runtime,
        alloc,
        &attempt_source,
    );
    defer attempt_prepared.deinit(alloc);

    const attempt_facts = runtime.planTranscriptScrollForFrame(&attempt_prepared, false, false);
    try std.testing.expect(attempt_facts.semantic_rows > accepted_semantic_rows);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        attempt_facts.planned_rows,
    );
    var plan = testPaintPlan(runtime, attempt_prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        runtime,
        alloc,
        &attempt_source,
        &attempt_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = if (accepted_semantic_rows > 0) 1 else 0,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = accepted_semantic_rows,
            .document_append_committed = false,
            .committed_cursor_row = attempt_prepared.cursor.cursor_row,
            .committed_cursor_col = attempt_prepared.cursor.cursor_col,
            .shadow_state = .terminal_partial_write,
            .cut = scrollCutForTest(),
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        runtime.transcriptCommitDiagnostic().state,
    );
    // The scroll moved the accepted rows off the area's top, so it shows the
    // rows after them.
    try transcript_runtime.scrollShadowForTest(runtime, accepted_semantic_rows);
    return attempt_facts.target_visual_offset;
}

fn expectFinalizedRecoveryProjectionPaintsCoherently(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    plan: render_engine.paint_plan.PaintPlan,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    transition: *const transcript_runtime.TranscriptTransition,
    expected_first_row_text: ?[]const u8,
) !void {
    var shadow = try vt_emulator.Grid.init(alloc, plan.layout.cols, plan.layout.rows);
    defer shadow.deinit();
    var surface = try render_engine.frame_surface.FrameSurface.initFromShadow(
        alloc,
        plan,
        shadow,
    );
    defer surface.deinit();

    try runtime.paintPreparedTranscriptIntoSurface(
        alloc,
        &surface,
        prepared,
    );
    try std.testing.expectEqualDeep(transition.selection, surface.plan.viewport);
    try std.testing.expectEqual(
        transition.cursor_row,
        surface.cursor_target.?.row,
    );
    try std.testing.expectEqual(
        transition.cursor_col,
        surface.cursor_target.?.col,
    );
    try std.testing.expectEqual(
        transition.replaceable_row,
        prepared.cursor.replaceable_row,
    );

    if (expected_first_row_text) |expected| {
        var target = try surface.copyToTargetGrid(alloc);
        defer target.deinit();
        var row_text: std.ArrayList(u8) = .empty;
        defer row_text.deinit(alloc);
        try target.rowText(plan.viewport.top_row, &row_text);
        try std.testing.expect(std.mem.startsWith(u8, row_text.items, expected));
    }
    if (transition.selection.last_visible_row_blank) {
        var col: u16 = 1;
        while (col <= surface.cols) : (col += 1) {
            const cell = surface.cellAt(
                transition.selection.last_visible_row,
                col,
            ).?;
            try std.testing.expectEqual(@as(u21, ' '), cell.codepoint);
        }
    }
}

const OwnedBandInvalidationProbe = struct {
    saw_owned_band_change: bool = false,

    fn paint(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
        const self: *OwnedBandInvalidationProbe = @ptrCast(@alignCast(ctx));
        for (surface.plan.invalidation.ranges()) |range| {
            if (range.reason == .owned_band_change) {
                self.saw_owned_band_change = true;
            }
        }
    }
};

const PreparedTranscriptFramePainter = struct {
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,

    fn paint(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
        const self: *PreparedTranscriptFramePainter = @ptrCast(@alignCast(ctx));
        try self.runtime.paintPreparedTranscriptIntoSurface(
            self.alloc,
            surface,
            self.prepared,
        );
    }
};

fn testSelectionInArea(
    start_line: usize,
    top_row: u16,
    bottom_row: u16,
) viewport_selection.ViewportSelection {
    var selection = testSelection(start_line);
    selection.top_row = top_row;
    selection.bottom_row = bottom_row;
    return selection;
}

/// The cut fx names for a frame the terminal took up to the scroll after
/// its document append (`terminal_diff.FrameCut`): the rows it scrolled
/// moved up whole, and no row was written in part. Every partial write fx
/// commits names a cut; only a shadow that failed to feed names none.
fn scrollCutForTest() render_engine.terminal_diff.FrameCut {
    return .after_document_append;
}

fn enterResizeReflowRecovery(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    resize_history_row_delta: ?i32,
    shadow_state: render_engine.terminal_diff.ShadowCommitState,
) !void {
    return enterResizeReflowRecoveryWithAcceptedRows(
        runtime,
        alloc,
        resize_history_row_delta,
        shadow_state,
        1,
    );
}

fn enterResizeReflowRecoveryWithAcceptedRows(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    resize_history_row_delta: ?i32,
    shadow_state: render_engine.terminal_diff.ShadowCommitState,
    accepted_rows: u16,
) !void {
    const flow = "stable\nbase\n";
    try runtime.enableShadowVt(alloc);
    try installStableAnchorForTest(
        runtime,
        alloc,
        flow,
        testSelectionInArea(0, 1, 4),
        0,
        4,
        1,
        46,
    );
    const shadow = runtime.shadow_vt.?;
    shadow.cells[19].codepoint = 'x';
    shadow.cursor_row = 8;
    shadow.cursor_col = 1;

    runtime.viewport_clear_pending = true;
    runtime.layout = transcriptTestLayout(10, 8, 2);
    runtime.resize_history_row_delta = resize_history_row_delta;

    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &source);
    defer prepared.deinit(alloc);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u16, 2), facts.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.semantic_rows);
    try std.testing.expect(accepted_rows < facts.planned_rows);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(runtime, prepared.selection);
    const target_layout =
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        runtime,
        alloc,
        &source,
        &prepared,
        target_layout,
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    try std.testing.expect(transition.document_append.isEmpty());

    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = accepted_rows,
            .document_append_committed = false,
            .committed_cursor_row = 2,
            .committed_cursor_col = 1,
            .shadow_state = shadow_state,
            .cut = if (shadow_state == .terminal_partial_write) scrollCutForTest() else null,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
    if (shadow_state == .committed) {
        try transcript_runtime.paintCommittedViewIntoShadowForTest(runtime, null);
    } else try transcript_runtime.scrollShadowForTest(runtime, accepted_rows);

    const recovery = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        recovery.state,
    );
    try std.testing.expectEqual(facts.target_visual_offset, recovery.visual_offset);
    try std.testing.expectEqual(
        facts.planned_rows - accepted_rows,
        remainingInlineRowsForTest(runtime),
    );
}

test "committed resize deferral installs target layout before recovery" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    try enterResizeReflowRecoveryWithAcceptedRows(
        &runtime,
        alloc,
        null,
        .committed,
        0,
    );

    const expected_layout =
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(
            testPaintPlan(&runtime, testSelectionInArea(0, 1, 2)),
        );
    try std.testing.expectEqualDeep(expected_layout, runtime.committed_frame_layout);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        runtime.transcriptCommitDiagnostic().state,
    );
}

const RecoveryAttemptOutcome = struct {
    facts: transcript_runtime.TranscriptScrollFacts,
    visual_offset: u32,
};

fn consumeRendererRecoveryAttempt(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    flow: []const u8,
    committed_inline_rows: u16,
    shadow_state: render_engine.terminal_diff.ShadowCommitState,
) !RecoveryAttemptOutcome {
    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &source);
    defer prepared.deinit(alloc);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    try std.testing.expect(committed_inline_rows <= scroll_plan.terminal_scroll_rows);
    var plan = testPaintPlan(runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    const visual_offset = transition.visual_offset;

    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = committed_inline_rows,
            .document_append_committed = !transition.document_append.isEmpty(),
            .committed_cursor_row = transition.cursor_row,
            .committed_cursor_col = transition.cursor_col,
            .shadow_state = shadow_state,
            .cut = if (shadow_state == .terminal_partial_write) scrollCutForTest() else null,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
    if (shadow_state == .committed) {
        try transcript_runtime.paintCommittedViewIntoShadowForTest(runtime, null);
    } else try transcript_runtime.scrollShadowForTest(runtime, committed_inline_rows);
    return .{
        .facts = facts,
        .visual_offset = visual_offset,
    };
}

fn expectDocumentWireEqualsLogical(
    alloc: Allocator,
    logical: []const u8,
    wire: []const u8,
) !void {
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(alloc);
    var index: usize = 0;
    while (index < wire.len) {
        if (wire[index] == '\n') return error.TestExpectedCarriageReturn;
        if (wire[index] == '\r' and index + 1 < wire.len and wire[index + 1] == '\n') {
            try decoded.append(alloc, '\n');
            index += 2;
        } else {
            try decoded.append(alloc, wire[index]);
            index += 1;
        }
    }
    try std.testing.expectEqualStrings(logical, decoded.items);
}

/// Feeds an append's bytes to the committed screen, with the cursor where the
/// stable anchor left it, and checks that `first_appended` lands alone on the
/// row under `last_row`. No paint follows, as for rows that the append
/// scrolls into history, so an append that does not first write the line end
/// the cursor owes joins its first row to `last_row`.
fn expectAppendLandsUnderLastRow(
    alloc: Allocator,
    runtime: *TranscriptRuntime,
    append: []const u8,
    last_row: []const u8,
    first_appended: []const u8,
) !void {
    const anchor = runtime.transcript_commit_state.stable;
    const shadow = runtime.shadow_vt orelse return error.TestNoShadowScreen;
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    try shadow.rowTextTrimmed(anchor.cursor_row, &row_text);
    try std.testing.expectEqualStrings(last_row, row_text.items);
    try std.testing.expectEqual(anchor.cursor_row, shadow.cursor_row);
    try std.testing.expectEqual(anchor.cursor_col, shadow.cursor_col);
    try shadow.feed(append);
    row_text.clearRetainingCapacity();
    try shadow.rowTextTrimmed(anchor.cursor_row, &row_text);
    try std.testing.expectEqualStrings(last_row, row_text.items);
    row_text.clearRetainingCapacity();
    try shadow.rowTextTrimmed(anchor.cursor_row + 1, &row_text);
    try std.testing.expectEqualStrings(first_appended, row_text.items);
}

fn expectRendererAppendRestored(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    stable_flow: []const u8,
    grown_flow: []const u8,
) !void {
    var source = try testSource(alloc, grown_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &source);
    defer prepared.deinit(alloc);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(!facts.recovery_rebase);
    try std.testing.expect(facts.semantic_rows > 0);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    try expectDocumentWireEqualsLogical(
        alloc,
        grown_flow[stable_flow.len..],
        transition.document_append.bytes,
    );
}

fn checkTranscriptTransitionStagingAllocationFailures(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try installStableAnchorForTest(&runtime, alloc, "old\n", testSelection(0), 0, 3, 1, 71);
    const committed_before = runtime.transcriptCommitDiagnostic();

    var source = try testSource(alloc, "old\nnew\n", runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = transcript_painter.PreparedTranscriptSurfacePaint{
        .bytes = source.bytes,
        .selection = testSelection(1),
        .cursor = .{ .cursor_row = 4, .cursor_col = 1, .replaceable_row = 4 },
    };
    defer prepared.deinit(alloc);
    try prepared.line_visual_rows.appendSlice(alloc, &.{ 1, 1 });
    try fillPreparedLinesFromFlowForTest(&prepared, alloc, runtime.layout.cols);
    const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, 1);
    var plan = testPaintPlan(&runtime, prepared.selection);
    const target_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan);
    var transition = resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        target_layout,
        &plan,
        scroll_plan,
    ) catch |err| {
        try std.testing.expectEqualDeep(committed_before, runtime.transcriptCommitDiagnostic());
        try std.testing.expect(runtime.stableTranscriptProjectionForFlow("old\n") != null);
        return err;
    };
    defer transition.deinit(alloc);

    try std.testing.expectEqualDeep(committed_before, runtime.transcriptCommitDiagnostic());
    try std.testing.expect(runtime.stableTranscriptProjectionForFlow("old\n") != null);
}

fn commandOutputTestStyles() Styles {
    return .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
    };
}

fn commandOutputAnsiTestStyles() Styles {
    return .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "\x1b[0m",
        .dim_style = "\x1b[2m",
    };
}

fn semanticNoticePaletteA() Styles {
    return .{
        .system_notice_text_style = "\x1b[37m",
        .reset_style = "\x1b[0m",
        .notice_information_style = "\x1b[36m",
        .notice_success_style = "\x1b[32m",
        .notice_warning_style = "\x1b[33m",
        .notice_error_style = "\x1b[31m",
        .notice_cancelled_style = "\x1b[90m",
    };
}

fn semanticNoticePaletteB() Styles {
    return .{
        .system_notice_text_style = "\x1b[35m",
        .reset_style = "\x1b[0m",
        .notice_information_style = "\x1b[34m",
        .notice_success_style = "\x1b[92m",
        .notice_warning_style = "\x1b[93m",
        .notice_error_style = "\x1b[91m",
        .notice_cancelled_style = "\x1b[2m",
    };
}

fn checkSemanticNoticeAppendAllocationFailures(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(32, 16, 12) };
    defer runtime.deinit(alloc);
    const entry_id = try runtime.appendSemanticNotice(alloc, .{
        .topic = "allocator",
        .tone = .@"error",
        .body = "owned topic and body",
    });
    try std.testing.expectEqual(@as(u32, 1), entry_id);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expectEqualStrings("allocator", runtime.notebook.entries.items[0].semantic_notice.topic);
    try std.testing.expectEqualStrings("owned topic and body", runtime.notebook.entries.items[0].semantic_notice.body);
}

test "semantic notice append is allocator safe" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkSemanticNoticeAppendAllocationFailures,
        .{},
    );
}

test "one retained semantic notice reflows through compact and full projection with retained palettes" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(36, 24, 20) };
    defer runtime.deinit(alloc);
    const notice: types.SemanticNotice = .{
        .topic = "paths",
        .tone = .information,
        .body = "review /workspace/packages/terminal/rendering.zig before continuing",
    };
    const entry_id = try runtime.appendSemanticNotice(alloc, notice);

    const cases = [_]struct { cols: u16, styles: Styles }{
        .{ .cols = 36, .styles = semanticNoticePaletteA() },
        .{ .cols = 18, .styles = semanticNoticePaletteB() },
    };
    for (cases) |case| {
        runtime.layout = transcriptTestLayout(case.cols, 24, 20);
        runtime.setCommandOutputRenderPolicy(case.styles);
        const expected = try transcript_blocks.renderSemanticNotice(alloc, notice, case.styles, case.cols);
        defer alloc.free(expected);

        var compact = try runtime.prepareTranscriptSource(alloc, null);
        defer compact.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, compact.bytes, expected) != null);

        var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
        defer projection.deinit(alloc);
        const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, case.cols, 64, 0, std.math.maxInt(usize), null);
        defer alloc.free(full);
        // Ctrl+O draws the notice as gray rows that lead with its time,
        // wrapped to the width, with the same words.
        const plain = try plainTextForTest(alloc, full);
        defer alloc.free(plain);
        var rows = std.mem.splitScalar(u8, plain, '\n');
        while (rows.next()) |row| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= case.cols);
        var words: std.ArrayList(u8) = .empty;
        defer words.deinit(alloc);
        for (plain) |byte| if (!std.ascii.isWhitespace(byte)) try words.append(alloc, byte);
        try std.testing.expect(std.mem.find(u8, words.items, "paths:review/workspace/packages/terminal/rendering.zigbeforecontinuing") != null);
        try std.testing.expectEqual(entry_id, runtime.notebook.entries.items[0].id());
    }
}

test "visible overflow after committed frame leaves scroll planning to viewport selection" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 40,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
        },
        .viewport_top_row = 4,
        .owned_top_row = 4,
        .cursor_row = 8,
        .cursor_col = 1,
        .has_painted_transcript = true,
        .has_committed_frame = true,
    };
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    try runtime.writeTranscript(alloc, &metrics, "overflow\n", true);

    try std.testing.expectEqual(@as(u16, 4), runtime.owned_top_row);
    try std.testing.expectEqual(@as(u16, 4), runtime.viewport_top_row);
}

test "neutral transcript flow preview reports natural rows without footer reservation" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 40,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
        },
        .viewport_top_row = 1,
        .owned_top_row = 1,
        .cursor_row = 8,
        .cursor_col = 1,
        .has_painted_transcript = true,
        .last_paint_bottom_reserved_rows = 3,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try runtime.notebook.transcript.appendSlice(alloc, "line 1\nline 2\nline 3\n");

    const preview = try previewTranscriptFlowForTest(&runtime, alloc);

    try std.testing.expectEqual(@as(u16, 3), preview.natural_visual_rows);
    try std.testing.expectEqual(@as(u16, 3), runtime.last_paint_bottom_reserved_rows);
}

test "compatible growth beyond one frame retains exact semantic debt" {
    const alloc = std.testing.allocator;
    const stable_flow = "base\n";
    const extra_row_count: usize = @as(usize, std.math.maxInt(u16)) + 8;
    var grown_flow: std.ArrayList(u8) = .empty;
    defer grown_flow.deinit(alloc);
    try grown_flow.ensureTotalCapacity(
        alloc,
        stable_flow.len + extra_row_count * "x\n".len,
    );
    grown_flow.appendSliceAssumeCapacity(stable_flow);
    for (0..extra_row_count) |_| {
        grown_flow.appendSliceAssumeCapacity("x\n");
    }

    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
        .inline_burst_defer_bytes = std.math.maxInt(usize),
    };
    defer runtime.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        stable_flow,
        testSelection(0),
        0,
        2,
        1,
        411,
    );

    var probe_source = try testSource(alloc, grown_flow.items, runtime.layout.cols);
    defer probe_source.deinit(alloc);
    var probe_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &probe_source,
    );
    defer probe_prepared.deinit(alloc);
    const probe_facts = runtime.planTranscriptScrollForFrame(&probe_prepared, false, false);
    const exact_semantic_rows = probe_facts.target_visual_offset;
    try std.testing.expect(exact_semantic_rows > std.math.maxInt(u16));
    try std.testing.expectEqual(
        exact_semantic_rows,
        @as(u32, probe_facts.semantic_rows),
    );
    try std.testing.expectEqual(
        std.math.maxInt(u16),
        probe_facts.planned_rows,
    );

    const accepted_rows = std.math.maxInt(u16);
    const initial = try consumeRendererRecoveryAttempt(
        &runtime,
        alloc,
        grown_flow.items,
        accepted_rows,
        .committed,
    );
    try std.testing.expectEqual(
        exact_semantic_rows,
        @as(u32, initial.facts.semantic_rows),
    );
    const remaining_after_cap = exact_semantic_rows - accepted_rows;
    try std.testing.expectEqual(
        remaining_after_cap,
        remainingInlineRowsForTest(&runtime),
    );
    try std.testing.expect(runtime.render_requests.hasReason(.transcript));
    try std.testing.expect(runtime.transcript_band_dirty);
    runtime.render_requests.clearReason(.transcript);
    runtime.transcript_band_dirty = false;

    const repeated = try consumeRendererRecoveryAttempt(
        &runtime,
        alloc,
        grown_flow.items,
        1,
        .terminal_partial_write,
    );
    try std.testing.expectEqual(
        remaining_after_cap,
        @as(u32, repeated.facts.semantic_rows),
    );
    const remaining_semantic_rows = remaining_after_cap - 1;
    try std.testing.expectEqual(
        remaining_semantic_rows,
        remainingInlineRowsForTest(&runtime),
    );

    const complete = try consumeRendererRecoveryAttempt(
        &runtime,
        alloc,
        grown_flow.items,
        @intCast(remaining_semantic_rows),
        .committed,
    );
    try std.testing.expectEqual(
        remaining_semantic_rows,
        @as(u32, complete.facts.semantic_rows),
    );
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
    const stable = runtime.stableTranscriptProjectionForFlow(grown_flow.items) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(exact_semantic_rows, stable.visual_offset);
}

test "oversized compatible growth materializes only each accepted projection" {
    const alloc = std.testing.allocator;
    const stable_flow = "base\n";
    const filler_row_count: usize = @as(usize, std.math.maxInt(u16)) - 1;
    const staged_tail =
        "cap 0\n" ++
        "cap 1\n" ++
        "cap 2\n" ++
        "cap 3\n" ++
        "gap\n" ++
        "tail 0\n" ++
        "tail 1\n" ++
        "tail 2\n" ++
        "tail 3";
    var grown_flow: std.ArrayList(u8) = .empty;
    defer grown_flow.deinit(alloc);
    try grown_flow.ensureTotalCapacity(
        alloc,
        stable_flow.len + filler_row_count * "x\n".len + staged_tail.len,
    );
    grown_flow.appendSliceAssumeCapacity(stable_flow);
    for (0..filler_row_count) |_| {
        grown_flow.appendSliceAssumeCapacity("x\n");
    }
    grown_flow.appendSliceAssumeCapacity(staged_tail);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(
        std.testing.io,
        "oversized-staged-projection.log",
        .{ .read = true },
    );
    defer sink.close(io_mod.getIo());

    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
        .inline_burst_defer_bytes = std.math.maxInt(usize),
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try runtime.shadow_vt.?.feed(stable_flow);

    var stable_source = try testSource(alloc, stable_flow, runtime.layout.cols);
    defer stable_source.deinit(alloc);
    var stable_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &stable_source,
    );
    defer stable_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        stable_flow,
        stable_prepared.selection,
        0,
        stable_prepared.cursor.cursor_row,
        stable_prepared.cursor.cursor_col,
        412,
    );

    var materialized_append: std.ArrayList(u8) = .empty;
    defer materialized_append.deinit(alloc);

    var first_source = try testSource(alloc, grown_flow.items, runtime.layout.cols);
    defer first_source.deinit(alloc);
    var first_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &first_source,
    );
    defer first_prepared.deinit(alloc);
    const first_facts = runtime.planTranscriptScrollForFrame(&first_prepared, false, false);
    try std.testing.expectEqual(
        @as(u16, std.math.maxInt(u16)),
        first_facts.planned_rows,
    );
    try std.testing.expect(first_facts.semantic_rows > first_facts.planned_rows);
    const first_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        first_facts.planned_rows,
    );
    var first_plan = testPaintPlan(&runtime, first_prepared.selection);
    var first_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &first_source,
        &first_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(first_plan),
        &first_plan,
        first_scroll_plan,
    );
    defer first_transition.deinit(alloc);

    try std.testing.expectEqual(
        @as(u32, std.math.maxInt(u16)),
        first_transition.visual_offset,
    );
    try std.testing.expectEqual(
        first_facts.target_visual_offset + 4,
        first_transition.total_visual_rows,
    );
    try std.testing.expectEqual(@as(u16, 5), first_transition.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), first_transition.cursor_col);
    try std.testing.expect(!first_transition.document_append.isEmpty());
    try std.testing.expect(first_transition.materialized.flow_len.? < grown_flow.items.len);
    try materialized_append.appendSlice(
        alloc,
        first_transition.document_append.bytes,
    );

    var first_painter = PreparedTranscriptFramePainter{
        .runtime = &runtime,
        .alloc = alloc,
        .prepared = &first_prepared,
    };
    var metrics: Metrics = .{};
    const first_result = try render_engine.frame_builder.buildAndFlushFrame(
        alloc,
        &runtime,
        &metrics,
        .{
            .plan = first_plan,
            .scroll_plan = first_scroll_plan,
            .document_append = first_transition.document_append,
            .proven_clear_floor = first_transition.clear_floor,
            .body_painter = .{
                .ctx = &first_painter,
                .paint = PreparedTranscriptFramePainter.paint,
            },
        },
    );
    try std.testing.expectEqual(
        render_engine.terminal_diff.ShadowCommitState.committed,
        first_result.shadow_state,
    );
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    try runtime.shadow_vt.?.rowTextTrimmed(1, &row_text);
    try std.testing.expectEqualStrings("cap 0", row_text.items);
    row_text.clearRetainingCapacity();
    try runtime.shadow_vt.?.rowTextTrimmed(4, &row_text);
    try std.testing.expectEqualStrings("cap 3", row_text.items);

    runtime.consumeTranscriptTransitionWithCommit(alloc, &first_transition, first_result, first_result.scrollCommit(first_transition.scroll_plan));
    const after_first = runtime.transcriptCommitDiagnostic();
    const after_first_remaining_inline_rows = remainingInlineRowsForTest(&runtime);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        after_first.state,
    );
    try std.testing.expectEqual(
        first_facts.semantic_rows - first_facts.planned_rows,
        after_first_remaining_inline_rows,
    );
    try std.testing.expectEqual(
        @as(u32, std.math.maxInt(u16)),
        after_first.visual_offset,
    );

    var retry_source = try testSource(alloc, grown_flow.items, runtime.layout.cols);
    defer retry_source.deinit(alloc);
    var retry_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &retry_source,
    );
    defer retry_prepared.deinit(alloc);
    const retry_facts = runtime.planTranscriptScrollForFrame(&retry_prepared, false, false);
    try std.testing.expectEqual(
        after_first_remaining_inline_rows,
        retry_facts.semantic_rows,
    );
    const retry_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        retry_facts.planned_rows,
    );
    var retry_plan = testPaintPlan(&runtime, retry_prepared.selection);
    var retry_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &retry_source,
        &retry_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(retry_plan),
        &retry_plan,
        retry_scroll_plan,
    );
    defer retry_transition.deinit(alloc);
    try std.testing.expectEqual(
        retry_facts.target_visual_offset,
        retry_transition.visual_offset,
    );
    try std.testing.expect(!retry_transition.document_append.isEmpty());
    try std.testing.expectEqual(
        first_transition.cursor_row,
        retry_transition.document_append.start_row,
    );
    try std.testing.expectEqual(
        first_transition.cursor_col,
        retry_transition.document_append.start_col,
    );
    try materialized_append.appendSlice(
        alloc,
        retry_transition.document_append.bytes,
    );
    try expectDocumentWireEqualsLogical(
        alloc,
        grown_flow.items[stable_flow.len..],
        materialized_append.items,
    );

    var retry_painter = PreparedTranscriptFramePainter{
        .runtime = &runtime,
        .alloc = alloc,
        .prepared = &retry_prepared,
    };
    const retry_result = try render_engine.frame_builder.buildAndFlushFrame(
        alloc,
        &runtime,
        &metrics,
        .{
            .plan = retry_plan,
            .scroll_plan = retry_scroll_plan,
            .document_append = retry_transition.document_append,
            .proven_clear_floor = retry_transition.clear_floor,
            .body_painter = .{
                .ctx = &retry_painter,
                .paint = PreparedTranscriptFramePainter.paint,
            },
        },
    );
    try std.testing.expectEqual(
        render_engine.terminal_diff.ShadowCommitState.committed,
        retry_result.shadow_state,
    );
    row_text.clearRetainingCapacity();
    try runtime.shadow_vt.?.rowTextTrimmed(1, &row_text);
    try std.testing.expectEqualStrings("tail 0", row_text.items);
    row_text.clearRetainingCapacity();
    try runtime.shadow_vt.?.rowTextTrimmed(4, &row_text);
    try std.testing.expectEqualStrings("tail 3", row_text.items);

    runtime.consumeTranscriptTransitionWithCommit(alloc, &retry_transition, retry_result, retry_result.scrollCommit(retry_transition.scroll_plan));
    const stable = runtime.stableTranscriptProjectionForFlow(grown_flow.items) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(retry_facts.target_visual_offset, stable.visual_offset);
    try std.testing.expectEqual(retry_transition.cursor_row, stable.cursor_row);
    try std.testing.expectEqual(retry_transition.cursor_col, stable.cursor_col);
}

test "staged soft-wrapped presentation resumes across committed projections" {
    const alloc = std.testing.allocator;
    const cols: u16 = 8;
    const stable_flow = "base\n";
    const filler_row_count: usize = @as(usize, std.math.maxInt(u16)) - 3;
    const link_url = "https://staged.example";
    const link_params = "id=fx-42";
    const presentation_open =
        "\x1b[1;31m\x1b[9m" ++
        "\x1b]8;" ++ link_params ++ ";" ++ link_url ++ "\x1b\\";
    const presentation_close = "\x1b]8;;\x1b\\\x1b[29m\x1b[0m";
    const resume_bytes =
        "\x1b[0m\x1b[1m\x1b[9m\x1b[31m" ++
        "\x1b]8;" ++ link_params ++ ";" ++ link_url ++ "\x1b\\";
    const steady_bytes = "\x1b]8;;\x1b\\\x1b[0m\r";
    const linked_row_symbols = "0123456789A";

    var linked_text = try alloc.alloc(u8, linked_row_symbols.len * cols);
    defer alloc.free(linked_text);
    for (linked_row_symbols, 0..) |symbol, row| {
        @memset(linked_text[row * cols .. (row + 1) * cols], symbol);
    }

    var grown_flow: std.ArrayList(u8) = .empty;
    defer grown_flow.deinit(alloc);
    try grown_flow.ensureTotalCapacity(
        alloc,
        stable_flow.len +
            filler_row_count * "x\n".len +
            presentation_open.len +
            linked_text.len +
            presentation_close.len,
    );
    grown_flow.appendSliceAssumeCapacity(stable_flow);
    for (0..filler_row_count) |_| {
        grown_flow.appendSliceAssumeCapacity("x\n");
    }
    grown_flow.appendSliceAssumeCapacity(presentation_open);
    grown_flow.appendSliceAssumeCapacity(linked_text);
    grown_flow.appendSliceAssumeCapacity(presentation_close);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(
        std.testing.io,
        "staged-presentation.log",
        .{ .read = true },
    );
    defer sink.close(io_mod.getIo());

    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = transcriptTestLayout(cols, 8, 4),
        .owned_top_row = 1,
        .inline_burst_defer_bytes = std.math.maxInt(usize),
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try runtime.shadow_vt.?.feed(stable_flow);

    var stable_source = try testSource(alloc, stable_flow, runtime.layout.cols);
    defer stable_source.deinit(alloc);
    var stable_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &stable_source,
    );
    defer stable_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        stable_flow,
        stable_prepared.selection,
        0,
        stable_prepared.cursor.cursor_row,
        stable_prepared.cursor.cursor_col,
        414,
    );

    var raw_append_bytes: std.ArrayList(u8) = .empty;
    defer raw_append_bytes.deinit(alloc);

    var first_source = try testSource(alloc, grown_flow.items, runtime.layout.cols);
    defer first_source.deinit(alloc);
    var first_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &first_source,
    );
    defer first_prepared.deinit(alloc);
    const first_facts = runtime.planTranscriptScrollForFrame(&first_prepared, false, false);
    try std.testing.expectEqual(
        @as(u16, std.math.maxInt(u16)),
        first_facts.planned_rows,
    );
    const first_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        first_facts.planned_rows,
    );
    var first_plan = testPaintPlan(&runtime, first_prepared.selection);
    var first_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &first_source,
        &first_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(first_plan),
        &first_plan,
        first_scroll_plan,
    );
    defer first_transition.deinit(alloc);

    const first_raw_end = first_transition.materialized.flow_len orelse
        return error.TestUnexpectedResult;
    const first_raw_append = grown_flow.items[stable_flow.len..first_raw_end];
    try std.testing.expect(first_raw_end < grown_flow.items.len);
    try std.testing.expect(std.mem.endsWith(
        u8,
        first_transition.document_append.bytes,
        steady_bytes,
    ));
    try expectDocumentWireEqualsLogical(
        alloc,
        first_raw_append,
        first_transition.document_append.bytes[0 .. first_transition.document_append.bytes.len - steady_bytes.len],
    );
    try raw_append_bytes.appendSlice(alloc, first_raw_append);

    var first_painter = PreparedTranscriptFramePainter{
        .runtime = &runtime,
        .alloc = alloc,
        .prepared = &first_prepared,
    };
    var metrics: Metrics = .{};
    const first_result = try render_engine.frame_builder.buildAndFlushFrame(
        alloc,
        &runtime,
        &metrics,
        .{
            .plan = first_plan,
            .scroll_plan = first_scroll_plan,
            .document_append = first_transition.document_append,
            .proven_clear_floor = first_transition.clear_floor,
            .body_painter = .{
                .ctx = &first_painter,
                .paint = PreparedTranscriptFramePainter.paint,
            },
        },
    );
    try std.testing.expectEqual(
        render_engine.terminal_diff.ShadowCommitState.committed,
        first_result.shadow_state,
    );
    try std.testing.expect(runtime.shadow_vt.?.current_style.eql(.{}));
    try std.testing.expect(!runtime.shadow_vt.?.pending_wrap);

    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    for ("2345", 1..) |symbol, row| {
        row_text.clearRetainingCapacity();
        try runtime.shadow_vt.?.rowTextTrimmed(@intCast(row), &row_text);
        var expected_row: [cols]u8 = undefined;
        @memset(&expected_row, symbol);
        try std.testing.expectEqualStrings(&expected_row, row_text.items);
        const cell = runtime.shadow_vt.?.cellAt(@intCast(row), 1).?;
        try std.testing.expect(cell.style.flags.bold);
        try std.testing.expect(cell.style.flags.strike);
        try std.testing.expect(cell.style.fg.eql(.{ .indexed = 1 }));
        try std.testing.expect(cell.style.hyperlink_id != 0);
        try std.testing.expectEqualStrings(
            link_url,
            runtime.shadow_vt.?.hyperlinkUrl(cell.style.hyperlink_id).?,
        );
    }

    runtime.consumeTranscriptTransitionWithCommit(alloc, &first_transition, first_result, first_result.scrollCommit(first_transition.scroll_plan));
    const after_first = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        after_first.state,
    );
    try std.testing.expect(remainingInlineRowsForTest(&runtime) > 0);

    var retry_source = try testSource(alloc, grown_flow.items, runtime.layout.cols);
    defer retry_source.deinit(alloc);
    var retry_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &retry_source,
    );
    defer retry_prepared.deinit(alloc);
    const retry_facts = runtime.planTranscriptScrollForFrame(&retry_prepared, false, false);
    const retry_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        retry_facts.planned_rows,
    );
    var retry_plan = testPaintPlan(&runtime, retry_prepared.selection);
    var retry_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &retry_source,
        &retry_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(retry_plan),
        &retry_plan,
        retry_scroll_plan,
    );
    defer retry_transition.deinit(alloc);

    const retry_raw_append = grown_flow.items[first_raw_end..];
    try std.testing.expect(std.mem.startsWith(
        u8,
        retry_transition.document_append.bytes,
        resume_bytes,
    ));
    try expectDocumentWireEqualsLogical(
        alloc,
        retry_raw_append,
        retry_transition.document_append.bytes[resume_bytes.len..],
    );
    try raw_append_bytes.appendSlice(alloc, retry_raw_append);
    try std.testing.expectEqualStrings(
        grown_flow.items[stable_flow.len..],
        raw_append_bytes.items,
    );

    var retry_painter = PreparedTranscriptFramePainter{
        .runtime = &runtime,
        .alloc = alloc,
        .prepared = &retry_prepared,
    };
    const retry_result = try render_engine.frame_builder.buildAndFlushFrame(
        alloc,
        &runtime,
        &metrics,
        .{
            .plan = retry_plan,
            .scroll_plan = retry_scroll_plan,
            .document_append = retry_transition.document_append,
            .proven_clear_floor = retry_transition.clear_floor,
            .body_painter = .{
                .ctx = &retry_painter,
                .paint = PreparedTranscriptFramePainter.paint,
            },
        },
    );
    try std.testing.expectEqual(
        render_engine.terminal_diff.ShadowCommitState.committed,
        retry_result.shadow_state,
    );
    try std.testing.expect(runtime.shadow_vt.?.current_style.eql(.{}));
    try std.testing.expect(!runtime.shadow_vt.?.pending_wrap);

    for ("789A", 1..) |symbol, row| {
        row_text.clearRetainingCapacity();
        try runtime.shadow_vt.?.rowTextTrimmed(@intCast(row), &row_text);
        var expected_row: [cols]u8 = undefined;
        @memset(&expected_row, symbol);
        try std.testing.expectEqualStrings(&expected_row, row_text.items);
        const cell = runtime.shadow_vt.?.cellAt(@intCast(row), 1).?;
        try std.testing.expect(cell.style.flags.bold);
        try std.testing.expect(cell.style.flags.strike);
        try std.testing.expect(cell.style.fg.eql(.{ .indexed = 1 }));
        try std.testing.expect(cell.style.hyperlink_id != 0);
        try std.testing.expectEqualStrings(
            link_url,
            runtime.shadow_vt.?.hyperlinkUrl(cell.style.hyperlink_id).?,
        );
    }

    runtime.consumeTranscriptTransitionWithCommit(alloc, &retry_transition, retry_result, retry_result.scrollCommit(retry_transition.scroll_plan));
    const stable = runtime.stableTranscriptProjectionForFlow(grown_flow.items) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(retry_facts.target_visual_offset, stable.visual_offset);
    try std.testing.expectEqual(
        @as(?usize, grown_flow.items.len),
        retry_transition.materialized.flow_len,
    );
}

test "uncommitted stable-origin append retries from the materialized source endpoint" {
    const alloc = std.testing.allocator;
    const stable_flow = "base\n";
    const grown_flow = stable_flow ++ "0\n1\n2\n3\n4";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var stable_source = try testSource(alloc, stable_flow, runtime.layout.cols);
    defer stable_source.deinit(alloc);
    var stable_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &stable_source,
    );
    defer stable_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        stable_flow,
        stable_prepared.selection,
        0,
        stable_prepared.cursor.cursor_row,
        stable_prepared.cursor.cursor_col,
        413,
    );

    var first_source = try testSource(alloc, grown_flow, runtime.layout.cols);
    defer first_source.deinit(alloc);
    var first_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &first_source,
    );
    defer first_prepared.deinit(alloc);
    const first_facts = runtime.planTranscriptScrollForFrame(&first_prepared, false, false);
    const first_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        first_facts.planned_rows,
    );
    var first_plan = testPaintPlan(&runtime, first_prepared.selection);
    var first_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &first_source,
        &first_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(first_plan),
        &first_plan,
        first_scroll_plan,
    );
    defer first_transition.deinit(alloc);
    try expectDocumentWireEqualsLogical(
        alloc,
        grown_flow[stable_flow.len..],
        first_transition.document_append.bytes,
    );

    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 0,
            .full_repaint = false,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = stable_prepared.cursor.cursor_row,
            .committed_cursor_col = stable_prepared.cursor.cursor_col,
            .shadow_state = .terminal_partial_write,
            .cut = scrollCutForTest(),
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &first_transition, transition_commit_result, transition_commit_result.scrollCommit(first_transition.scroll_plan));
    }

    var retry_source = try testSource(alloc, grown_flow, runtime.layout.cols);
    defer retry_source.deinit(alloc);
    var retry_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &retry_source,
    );
    defer retry_prepared.deinit(alloc);
    const retry_facts = runtime.planTranscriptScrollForFrame(&retry_prepared, false, false);
    const retry_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        retry_facts.planned_rows,
    );
    var retry_plan = testPaintPlan(&runtime, retry_prepared.selection);
    var retry_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &retry_source,
        &retry_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(retry_plan),
        &retry_plan,
        retry_scroll_plan,
    );
    defer retry_transition.deinit(alloc);
    try expectDocumentWireEqualsLogical(
        alloc,
        grown_flow[stable_flow.len..],
        retry_transition.document_append.bytes,
    );
}

test "staged wrapped projection clips paint and flow at one renderer boundary" {
    const alloc = std.testing.allocator;
    const flow = "base\nabcdefghijklmnopqrst";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(5, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &source,
    );
    defer prepared.deinit(alloc);
    const projection = try transcript_painter.stagePreparedTranscriptForVisualOffset(
        alloc,
        runtime.layout,
        &prepared,
        .{ .top = 1, .bottom = 2 },
        2,
    );
    try std.testing.expectEqual(@as(?usize, "base\n".len + 15), projection.flow_end);
    try std.testing.expectEqual(@as(usize, 1), prepared.selection.start_line);
    try std.testing.expectEqual(@as(u16, 1), prepared.selection.partial_skip_rows);
    try std.testing.expectEqual(@as(u16, 3), prepared.cursor.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), prepared.cursor.cursor_col);

    var shadow = try vt_emulator.Grid.init(
        alloc,
        runtime.layout.cols,
        runtime.layout.rows,
    );
    defer shadow.deinit();
    var plan = testPaintPlan(&runtime, prepared.selection);
    plan.viewport = prepared.selection;
    var surface = try render_engine.frame_surface.FrameSurface.initFromShadow(
        alloc,
        plan,
        shadow,
    );
    defer surface.deinit();
    try runtime.paintPreparedTranscriptIntoSurface(
        alloc,
        &surface,
        &prepared,
    );
    var target = try surface.copyToTargetGrid(alloc);
    defer target.deinit();
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    try target.rowTextTrimmed(1, &row_text);
    try std.testing.expectEqualStrings("fghij", row_text.items);
    row_text.clearRetainingCapacity();
    try target.rowTextTrimmed(2, &row_text);
    try std.testing.expectEqualStrings("klmno", row_text.items);
    try std.testing.expectEqual(@as(u16, 3), target.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), target.cursor_col);
}

test "width change does not compare semantic offsets across projections" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    // Sixteen lines of one row at either width.
    const flow = "line00\nline01\nline02\nline03\nline04\nline05\nline06\nline07\n" ++
        "line08\nline09\nline10\nline11\nline12\nline13\nline14\nline15";
    try installStableAnchorForTest(&runtime, alloc, flow, testSelection(4), 4, 3, 1, 42);
    runtime.layout = transcriptTestLayout(10, 8, 4);

    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expectEqual(@as(u16, 0), facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);
}

test "stable origin projection rebase narrow to wide survives repeated partial and restores append" {
    const alloc = std.testing.allocator;
    const flow =
        "abcdefghijklmnopqrstuvwxyz0123456789\n" ++
        "one\n" ++
        "two\n" ++
        "three\n" ++
        "four\n" ++
        "five\n";
    const grown_flow = flow ++ "six\nseven\neight\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(5, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var stable_source = try testSource(alloc, flow, runtime.layout.cols);
    defer stable_source.deinit(alloc);
    var stable_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &stable_source,
    );
    defer stable_prepared.deinit(alloc);
    const narrow_offset = preparedVisualOffsetForTest(&stable_prepared);
    try std.testing.expect(narrow_offset > 0);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        stable_prepared.selection,
        narrow_offset,
        stable_prepared.cursor.cursor_row,
        stable_prepared.cursor.cursor_col,
        420,
    );

    runtime.layout = transcriptTestLayout(20, 8, 4);
    var first_source = try testSource(alloc, flow, runtime.layout.cols);
    defer first_source.deinit(alloc);
    var first_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &first_source,
    );
    defer first_prepared.deinit(alloc);
    const wide_offset = preparedVisualOffsetForTest(&first_prepared);
    try std.testing.expect(wide_offset < narrow_offset);

    const first_facts = runtime.planTranscriptScrollForFrame(&first_prepared, false, false);
    try std.testing.expect(first_facts.recovery_rebase);
    try std.testing.expectEqual(@as(u16, 0), first_facts.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 0), first_facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), first_facts.planned_rows);
    const first_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        first_facts.planned_rows,
    );
    var first_plan = testPaintPlan(&runtime, first_prepared.selection);
    var first_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &first_source,
        &first_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(first_plan),
        &first_plan,
        first_scroll_plan,
    );
    defer first_transition.deinit(alloc);
    try std.testing.expect(first_transition.recovery_rebase);
    try std.testing.expect(first_transition.document_append.isEmpty());

    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = first_transition.cursor_row,
            .committed_cursor_col = first_transition.cursor_col,
            .shadow_state = .terminal_partial_write,
            .cut = scrollCutForTest(),
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &first_transition, transition_commit_result, transition_commit_result.scrollCommit(first_transition.scroll_plan));
    }
    var recovery = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        recovery.state,
    );
    try std.testing.expectEqual(wide_offset, recovery.visual_offset);
    try std.testing.expectEqual(@as(u16, 0), remainingInlineRowsForTest(&runtime));
    try std.testing.expect(runtime.stableTranscriptProjectionForFlow(flow) == null);

    var repeated_source = try testSource(alloc, flow, runtime.layout.cols);
    defer repeated_source.deinit(alloc);
    var repeated_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &repeated_source,
    );
    defer repeated_prepared.deinit(alloc);
    const repeated_facts = runtime.planTranscriptScrollForFrame(&repeated_prepared, false, false);
    try std.testing.expect(repeated_facts.recovery_rebase);
    try std.testing.expectEqual(@as(u16, 0), repeated_facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), repeated_facts.planned_rows);
    const repeated_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        repeated_facts.planned_rows,
    );
    var repeated_plan = testPaintPlan(&runtime, repeated_prepared.selection);
    var repeated_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &repeated_source,
        &repeated_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(repeated_plan),
        &repeated_plan,
        repeated_scroll_plan,
    );
    defer repeated_transition.deinit(alloc);
    try std.testing.expect(repeated_transition.document_append.isEmpty());
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = repeated_transition.cursor_row,
            .committed_cursor_col = repeated_transition.cursor_col,
            .shadow_state = .terminal_partial_write,
            .cut = scrollCutForTest(),
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &repeated_transition, transition_commit_result, transition_commit_result.scrollCommit(repeated_transition.scroll_plan));
    }
    recovery = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        recovery.state,
    );
    try std.testing.expectEqual(wide_offset, recovery.visual_offset);

    var complete_source = try testSource(alloc, flow, runtime.layout.cols);
    defer complete_source.deinit(alloc);
    var complete_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &complete_source,
    );
    defer complete_prepared.deinit(alloc);
    const complete_facts = runtime.planTranscriptScrollForFrame(&complete_prepared, false, false);
    try std.testing.expect(complete_facts.recovery_rebase);
    const complete_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        complete_facts.planned_rows,
    );
    var complete_plan = testPaintPlan(&runtime, complete_prepared.selection);
    var complete_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &complete_source,
        &complete_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(complete_plan),
        &complete_plan,
        complete_scroll_plan,
    );
    defer complete_transition.deinit(alloc);
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = complete_scroll_plan.terminal_scroll_rows,
            .document_append_committed = false,
            .committed_cursor_row = complete_transition.cursor_row,
            .committed_cursor_col = complete_transition.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &complete_transition, transition_commit_result, transition_commit_result.scrollCommit(complete_transition.scroll_plan));
    }
    try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (complete_transition.recovery_projection_deferred) complete_transition.visual_offset else null);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
    const stable = runtime.stableTranscriptProjectionForFlow(flow) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(wide_offset, stable.visual_offset);
    try std.testing.expect(runtime.transcript_commit_state.stable.cursor_line_end_owed);

    var append_source = try testSource(alloc, grown_flow, runtime.layout.cols);
    defer append_source.deinit(alloc);
    var append_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &append_source,
    );
    defer append_prepared.deinit(alloc);
    const append_facts = runtime.planTranscriptScrollForFrame(&append_prepared, false, false);
    try std.testing.expect(!append_facts.recovery_rebase);
    try std.testing.expect(append_facts.semantic_rows > 0);
    const append_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        append_facts.planned_rows,
    );
    var append_plan = testPaintPlan(&runtime, append_prepared.selection);
    var append_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &append_source,
        &append_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(append_plan),
        &append_plan,
        append_scroll_plan,
    );
    defer append_transition.deinit(alloc);
    // `five` is the transcript area's last row and ends with a line feed, so
    // the cursor stays at the end of its text and still owes that line end:
    // the append writes it first.
    try expectDocumentWireEqualsLogical(
        alloc,
        grown_flow[flow.len - 1 ..],
        append_transition.document_append.bytes,
    );
    try expectAppendLandsUnderLastRow(alloc, &runtime, append_transition.document_append.bytes, "five", "six");
}

test "stable origin projection rebase wide to narrow retains debt until exhausted" {
    const alloc = std.testing.allocator;
    const flow = "stable\nbase\n";
    const grown_flow = flow ++ "next\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try enterResizeReflowRecovery(
        &runtime,
        alloc,
        null,
        .terminal_partial_write,
    );

    var repeated_source = try testSource(alloc, flow, runtime.layout.cols);
    defer repeated_source.deinit(alloc);
    var repeated_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &repeated_source,
    );
    defer repeated_prepared.deinit(alloc);
    const repeated_facts = runtime.planTranscriptScrollForFrame(&repeated_prepared, false, false);
    try std.testing.expect(repeated_facts.recovery_rebase);
    try std.testing.expectEqual(@as(u16, 1), repeated_facts.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 0), repeated_facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 1), repeated_facts.planned_rows);
    const repeated_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        repeated_facts.planned_rows,
    );
    var repeated_plan = testPaintPlan(&runtime, repeated_prepared.selection);
    var repeated_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &repeated_source,
        &repeated_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(repeated_plan),
        &repeated_plan,
        repeated_scroll_plan,
    );
    defer repeated_transition.deinit(alloc);
    try std.testing.expect(repeated_transition.document_append.isEmpty());
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = repeated_transition.cursor_row,
            .committed_cursor_col = repeated_transition.cursor_col,
            .shadow_state = .terminal_partial_write,
            .cut = scrollCutForTest(),
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &repeated_transition, transition_commit_result, transition_commit_result.scrollCommit(repeated_transition.scroll_plan));
    }
    var recovery = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        recovery.state,
    );
    try std.testing.expectEqual(@as(u16, 1), remainingInlineRowsForTest(&runtime));
    try std.testing.expect(runtime.stableTranscriptProjectionForFlow(flow) == null);

    var complete_source = try testSource(alloc, flow, runtime.layout.cols);
    defer complete_source.deinit(alloc);
    var complete_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &complete_source,
    );
    defer complete_prepared.deinit(alloc);
    const complete_facts = runtime.planTranscriptScrollForFrame(&complete_prepared, false, false);
    try std.testing.expect(complete_facts.recovery_rebase);
    try std.testing.expectEqual(@as(u16, 1), complete_facts.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 1), complete_facts.planned_rows);
    const complete_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        complete_facts.planned_rows,
    );
    var complete_plan = testPaintPlan(&runtime, complete_prepared.selection);
    var complete_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &complete_source,
        &complete_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(complete_plan),
        &complete_plan,
        complete_scroll_plan,
    );
    defer complete_transition.deinit(alloc);
    try std.testing.expect(complete_transition.document_append.isEmpty());
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = complete_scroll_plan.terminal_scroll_rows,
            .document_append_committed = false,
            .committed_cursor_row = complete_transition.cursor_row,
            .committed_cursor_col = complete_transition.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &complete_transition, transition_commit_result, transition_commit_result.scrollCommit(complete_transition.scroll_plan));
    }
    try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (complete_transition.recovery_projection_deferred) complete_transition.visual_offset else null);
    recovery = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        recovery.state,
    );
    try std.testing.expectEqual(@as(u16, 0), remainingInlineRowsForTest(&runtime));
    try std.testing.expect(runtime.transcript_commit_state.stable.cursor_line_end_owed);

    var append_source = try testSource(alloc, grown_flow, runtime.layout.cols);
    defer append_source.deinit(alloc);
    var append_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &append_source,
    );
    defer append_prepared.deinit(alloc);
    const append_facts = runtime.planTranscriptScrollForFrame(&append_prepared, false, false);
    try std.testing.expect(!append_facts.recovery_rebase);
    try std.testing.expect(append_facts.semantic_rows > 0);
    const append_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        append_facts.planned_rows,
    );
    var append_plan = testPaintPlan(&runtime, append_prepared.selection);
    var append_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &append_source,
        &append_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(append_plan),
        &append_plan,
        append_scroll_plan,
    );
    defer append_transition.deinit(alloc);
    // `base` is the transcript area's last row and ends with a line feed, so
    // the cursor stays at the end of its text and still owes that line end:
    // the append writes it first.
    try expectDocumentWireEqualsLogical(
        alloc,
        grown_flow[flow.len - 1 ..],
        append_transition.document_append.bytes,
    );
    try expectAppendLandsUnderLastRow(alloc, &runtime, append_transition.document_append.bytes, "base", "next");
}

test "overlay frame retains an exact-end measured history floor after reset" {
    const alloc = std.testing.allocator;
    const flow = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 40, 36),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &source,
    );
    defer prepared.deinit(alloc);

    var history_offset: u32 = 0;
    for (prepared.sourceVisualRows()) |rows| history_offset += rows;
    var history_selection = prepared.selection;
    history_selection.start_line = prepared.sourceVisualRows().len;
    history_selection.partial_skip_rows = 0;
    history_selection.last_visible_row = 1;

    var plan = testPaintPlan(&runtime, prepared.selection);
    const committed_layout =
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan);
    runtime.committed_frame_layout = committed_layout;
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        history_selection,
        history_offset,
        1,
        1,
        committed_layout.layout_id,
    );

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        committed_layout,
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    try std.testing.expectEqual(history_offset, transition.visual_offset);
    try std.testing.expectEqual(
        prepared.sourceVisualRows().len,
        transition.selection.start_line,
    );
}

test "zero measured reverse restores exact source origin" {
    const alloc = std.testing.allocator;
    const flow =
        "line 00 abcdefghij\n" ++
        "line 01 abcdefghij\n" ++
        "line 02 abcdefghij\n" ++
        "line 03 abcdefghij\n" ++
        "line 04 abcdefghij\n" ++
        "line 05 abcdefghij\n" ++
        "line 06 abcdefghij\n" ++
        "line 07 abcdefghij\n" ++
        "line 08 abcdefghij\n" ++
        "line 09 abcdefghij\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(24, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var wide_source = try testSource(alloc, flow, runtime.layout.cols);
    defer wide_source.deinit(alloc);
    var narrow_source = try testSource(alloc, flow, 12);
    defer narrow_source.deinit(alloc);

    try expectZeroReverseRestoresSourceOrigin(
        &runtime,
        alloc,
        &wide_source,
        &narrow_source,
        2,
        .seeded_exact,
    );
}

test "measured history origin matrix restores hard soft wide and folded sources" {
    const alloc = std.testing.allocator;
    const Case = struct {
        source_cols: u16,
        target_cols: u16,
        positive_delta: i32,
        flow: []const u8,
        endpoint_mode: MeasuredEndpointMode,
    };
    const cases = [_]Case{
        .{
            .source_cols = 24,
            .target_cols = 12,
            .positive_delta = 2,
            .flow = "hard 00\nhard 01\nhard 02\nhard 03\nhard 04\nhard 05\n" ++
                "hard 06\nhard 07\nhard 08\nhard 09\nhard 10\nhard 11\n",
            .endpoint_mode = .seeded_exact,
        },
        .{
            .source_cols = 20,
            .target_cols = 8,
            .positive_delta = 3,
            .flow = "soft-wrap-alpha-000\nsoft-wrap-beta-001\nsoft-wrap-gamma-002\n" ++
                "soft-wrap-delta-003\nsoft-wrap-epsilon-004\nsoft-wrap-zeta-005\n" ++
                "soft-wrap-eta-006\nsoft-wrap-theta-007\nsoft-wrap-iota-008\n" ++
                "soft-wrap-kappa-009\n",
            .endpoint_mode = .seeded_exact,
        },
        .{
            .source_cols = 16,
            .target_cols = 8,
            .positive_delta = 2,
            .flow = "wide 界界 00\nwide 界界 01\nwide 界界 02\nwide 界界 03\n" ++
                "wide 界界 04\nwide 界界 05\nwide 界界 06\nwide 界界 07\n" ++
                "wide 界界 08\nwide 界界 09\nwide 界界 10\nwide 界界 11\n",
            .endpoint_mode = .seeded_exact,
        },
    };

    for (cases) |case| {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(case.source_cols, 12, 8),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);

        var wide_source = try testSource(alloc, case.flow, case.source_cols);
        defer wide_source.deinit(alloc);
        var narrow_source = try testSource(alloc, case.flow, case.target_cols);
        defer narrow_source.deinit(alloc);

        try expectZeroReverseRestoresSourceOrigin(
            &runtime,
            alloc,
            &wide_source,
            &narrow_source,
            case.positive_delta,
            case.endpoint_mode,
        );
    }
}

test "a split selection commits no stable anchor, so a measured shrink after it has no origin" {
    // A split view shows rows that do not follow each other in the flow, so
    // its commit leaves no anchor and the flow unwritten; a
    // resize after it has no committed view to measure from.
    const alloc = std.testing.allocator;
    const flow =
        "line 00 abcdefghij\n" ++
        "line 01 abcdefghij\n" ++
        "line 02 abcdefghij\n" ++
        "line 03 abcdefghij\n" ++
        "line 04 abcdefghij\n" ++
        "line 05 abcdefghij\n" ++
        "line 06 abcdefghij\n" ++
        "line 07 abcdefghij\n" ++
        "line 08 abcdefghij\n" ++
        "line 09 abcdefghij\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(24, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var wide_source = try testSource(alloc, flow, runtime.layout.cols);
    defer wide_source.deinit(alloc);
    var wide_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &wide_source,
    );
    defer wide_prepared.deinit(alloc);
    var split_selection = wide_prepared.selection;
    split_selection.split_active = true;
    split_selection.split_prefix_lines = 1;
    split_selection.split_suffix_start_line = split_selection.start_line;
    const source_origin = preparedVisualOffsetForTest(&wide_prepared);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        split_selection,
        source_origin,
        wide_prepared.cursor.cursor_row,
        wide_prepared.cursor.cursor_col,
        705,
    );
    try std.testing.expect(runtime.transcript_commit_state == .invalid);
    try std.testing.expect(runtime.flow_unwritten);

    runtime.layout = transcriptTestLayout(12, 8, 4);
    runtime.resize_history_row_delta = 2;
    var narrow_source = try testSource(alloc, flow, runtime.layout.cols);
    defer narrow_source.deinit(alloc);
    var narrow_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &narrow_source,
    );
    defer narrow_prepared.deinit(alloc);
    try std.testing.expect(narrow_prepared.measured_history_origin == null);
}

test "zero measured history controls do not consume a nonqualifying origin" {
    const alloc = std.testing.allocator;
    const flow =
        "line 00 abcdefghij\n" ++
        "line 01 abcdefghij\n" ++
        "line 02 abcdefghij\n" ++
        "line 03 abcdefghij\n" ++
        "line 04 abcdefghij\n" ++
        "line 05 abcdefghij\n";

    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(12, 8, 4),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        var source = try testSource(alloc, flow, runtime.layout.cols);
        defer source.deinit(alloc);
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        const offset = preparedVisualOffsetForTest(&prepared);
        try installStableAnchorForTest(
            &runtime,
            alloc,
            flow,
            prepared.selection,
            offset,
            prepared.cursor.cursor_row,
            prepared.cursor.cursor_col,
            706,
        );
        runtime.resize_history_row_delta = 0;
        var generic_zero = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer generic_zero.deinit(alloc);
        try std.testing.expectEqual(offset, preparedVisualOffsetForTest(&generic_zero));
        try std.testing.expect(!generic_zero.measured_history_origin_consumed);
    }

    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(12, 8, 4),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        var narrow_source = try testSource(alloc, flow, runtime.layout.cols);
        defer narrow_source.deinit(alloc);
        var narrow_prepared = try prepareTestSourceForCurrentArea(
            &runtime,
            alloc,
            &narrow_source,
        );
        defer narrow_prepared.deinit(alloc);
        const narrow_offset = preparedVisualOffsetForTest(&narrow_prepared);
        try installStableAnchorWithOriginForTest(
            &runtime,
            alloc,
            flow,
            narrow_prepared.selection,
            narrow_offset,
            narrow_prepared.cursor.cursor_row,
            narrow_prepared.cursor.cursor_col,
            707,
            .{
                .source_cols = 24,
                .source_visual_offset = 1,
            },
        );

        runtime.resize_history_row_delta = 0;
        var same_width = try prepareTestSourceForCurrentArea(
            &runtime,
            alloc,
            &narrow_source,
        );
        defer same_width.deinit(alloc);
        try std.testing.expectEqual(
            narrow_offset,
            preparedVisualOffsetForTest(&same_width),
        );
        try std.testing.expect(!same_width.measured_history_origin_consumed);

        runtime.layout = transcriptTestLayout(18, 10, 6);
        var middle_source = try testSource(alloc, flow, runtime.layout.cols);
        defer middle_source.deinit(alloc);
        var non_source_width = try prepareTestSourceForCurrentArea(
            &runtime,
            alloc,
            &middle_source,
        );
        defer non_source_width.deinit(alloc);
        try std.testing.expect(!non_source_width.measured_history_origin_consumed);
    }
}

test "negative measured rewind consumes the retained exact origin" {
    const alloc = std.testing.allocator;
    const flow =
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n" ++
        "abcdefghijklmnopqrst\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(24, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var wide_source = try testSource(alloc, flow, runtime.layout.cols);
    defer wide_source.deinit(alloc);
    var wide_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &wide_source,
    );
    defer wide_prepared.deinit(alloc);
    try setPreparedVisualOffsetForTest(&wide_prepared, 10);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        wide_prepared.selection,
        10,
        wide_prepared.cursor.cursor_row,
        wide_prepared.cursor.cursor_col,
        708,
    );

    runtime.layout = transcriptTestLayout(12, 8, 4);
    runtime.resize_history_row_delta = 2;
    var narrow_source = try testSource(alloc, flow, runtime.layout.cols);
    defer narrow_source.deinit(alloc);
    var narrow_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &narrow_source,
    );
    defer narrow_prepared.deinit(alloc);
    const origin = narrow_prepared.measured_history_origin orelse
        return error.TestExpectedMeasuredHistoryOrigin;
    narrow_prepared.measured_history_origin = .{
        .source_cols = origin.source_cols,
        .source_visual_offset = origin.source_visual_offset,
        .endpoint = .{
            .span_start_flow_offset = 210,
            .flow_offset = 231,
            .hard_row_cols = 24,
        },
    };
    try std.testing.expectEqual(@as(u32, 22), preparedVisualOffsetForTest(&narrow_prepared));
    try commitPreparedForTest(&runtime, alloc, &narrow_source, &narrow_prepared);

    runtime.layout = transcriptTestLayout(18, 10, 6);
    runtime.resize_history_row_delta = -1;
    var rewind_source = try testSource(alloc, flow, runtime.layout.cols);
    defer rewind_source.deinit(alloc);
    var rewound = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &rewind_source,
    );
    defer rewound.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 21), preparedVisualOffsetForTest(&rewound));
    try std.testing.expect(rewound.measured_history_origin_consumed);
    try commitPreparedForTest(&runtime, alloc, &rewind_source, &rewound);
    const stable = runtime.stableTranscriptProjectionForFlow(flow) orelse
        return error.TestExpectedStableTranscript;
    try std.testing.expect(stable.measured_history_origin == null);
}

test "incompatible transcript replacement clears the retained origin" {
    const alloc = std.testing.allocator;
    const flow = "stable 0\nstable 1\nstable 2\nstable 3\nstable 4\nstable 5\n";
    const replacement =
        "replacement 0\nreplacement 1\nreplacement 2\nreplacement 3\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(12, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var stable_source = try testSource(alloc, flow, runtime.layout.cols);
    defer stable_source.deinit(alloc);
    var stable_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &stable_source,
    );
    defer stable_prepared.deinit(alloc);
    try installStableAnchorWithOriginForTest(
        &runtime,
        alloc,
        flow,
        stable_prepared.selection,
        preparedVisualOffsetForTest(&stable_prepared),
        stable_prepared.cursor.cursor_row,
        stable_prepared.cursor.cursor_col,
        709,
        .{
            .source_cols = 24,
            .source_visual_offset = 2,
        },
    );

    var replacement_source = try testSource(
        alloc,
        replacement,
        runtime.layout.cols,
    );
    defer replacement_source.deinit(alloc);
    var replacement_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &replacement_source,
    );
    defer replacement_prepared.deinit(alloc);
    try commitPreparedForTest(
        &runtime,
        alloc,
        &replacement_source,
        &replacement_prepared,
    );
    const stable = runtime.stableTranscriptProjectionForFlow(replacement) orelse
        return error.TestExpectedStableTranscript;
    try std.testing.expect(stable.measured_history_origin == null);
}

test "zero measured reverse restores source origin from recovery receipt" {
    const alloc = std.testing.allocator;
    const flow =
        "line 00 abcdefghij\n" ++
        "line 01 abcdefghij\n" ++
        "line 02 abcdefghij\n" ++
        "line 03 abcdefghij\n" ++
        "line 04 abcdefghij\n" ++
        "line 05 abcdefghij\n" ++
        "line 06 abcdefghij\n" ++
        "line 07 abcdefghij\n" ++
        "line 08 abcdefghij\n" ++
        "line 09 abcdefghij\n" ++
        "line 10 abcdefghij\n" ++
        "line 11 abcdefghij\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(24, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var wide_source = try testSource(alloc, flow, runtime.layout.cols);
    defer wide_source.deinit(alloc);
    var wide_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &wide_source,
    );
    defer wide_prepared.deinit(alloc);
    const natural_origin = preparedVisualOffsetForTest(&wide_prepared);
    const source_origin = natural_origin + 2;
    try setPreparedVisualOffsetForTest(&wide_prepared, source_origin);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        wide_prepared.selection,
        source_origin,
        wide_prepared.cursor.cursor_row,
        wide_prepared.cursor.cursor_col,
        710,
    );

    runtime.layout = transcriptTestLayout(12, 8, 4);
    runtime.resize_history_row_delta = 2;
    var narrow_source = try testSource(alloc, flow, runtime.layout.cols);
    defer narrow_source.deinit(alloc);
    var narrow_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &narrow_source,
    );
    defer narrow_prepared.deinit(alloc);
    try commitPreparedPartiallyForTest(
        &runtime,
        alloc,
        &narrow_source,
        &narrow_prepared,
    );
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        runtime.transcriptCommitDiagnostic().state,
    );
    try std.testing.expect(runtime.stableTranscriptProjectionForFlow(flow) == null);
    const recovering_origin = runtime.measuredHistoryOriginForFlow(flow) orelse
        return error.TestExpectedMeasuredHistoryOrigin;
    try std.testing.expectEqual(
        source_origin,
        recovering_origin.origin.source_visual_offset,
    );

    runtime.layout = transcriptTestLayout(24, 12, 8);
    runtime.resize_history_row_delta = 0;
    var restored = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &wide_source,
    );
    defer restored.deinit(alloc);
    try std.testing.expectEqual(
        source_origin,
        preparedVisualOffsetForTest(&restored),
    );
    try commitPreparedForTest(&runtime, alloc, &wide_source, &restored);
    const recovered = runtime.stableTranscriptProjectionForFlow(flow) orelse
        return error.TestExpectedStableTranscript;
    try std.testing.expectEqual(source_origin, recovered.visual_offset);
    try std.testing.expect(recovered.measured_history_origin == null);
    runtime.resize_history_row_delta = null;
    try expectRendererAppendRestored(
        &runtime,
        alloc,
        flow,
        flow ++
            "recovered append 0\nrecovered append 1\nrecovered append 2\n" ++
            "recovered append 3\nrecovered append 4\nrecovered append 5\n",
    );
}

test "zero measured reverse restores source origin after compatible paint" {
    const alloc = std.testing.allocator;
    const flow =
        "line 00 abcdefghij\n" ++
        "line 01 abcdefghij\n" ++
        "line 02 abcdefghij\n" ++
        "line 03 abcdefghij\n" ++
        "line 04 abcdefghij\n" ++
        "line 05 abcdefghij\n" ++
        "line 06 abcdefghij\n" ++
        "line 07 abcdefghij\n" ++
        "line 08 abcdefghij\n" ++
        "line 09 abcdefghij\n" ++
        "line 10 abcdefghij\n" ++
        "line 11 abcdefghij\n";
    const grown_flow = flow ++ "compatible append\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(24, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var wide_source = try testSource(alloc, flow, runtime.layout.cols);
    defer wide_source.deinit(alloc);
    var wide_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &wide_source,
    );
    defer wide_prepared.deinit(alloc);
    const source_origin = preparedVisualOffsetForTest(&wide_prepared) + 2;
    try setPreparedVisualOffsetForTest(&wide_prepared, source_origin);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        wide_prepared.selection,
        source_origin,
        wide_prepared.cursor.cursor_row,
        wide_prepared.cursor.cursor_col,
        720,
    );

    runtime.layout = transcriptTestLayout(12, 8, 4);
    runtime.resize_history_row_delta = 2;
    var narrow_source = try testSource(alloc, flow, runtime.layout.cols);
    defer narrow_source.deinit(alloc);
    var narrow_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &narrow_source,
    );
    defer narrow_prepared.deinit(alloc);
    try commitPreparedForTest(
        &runtime,
        alloc,
        &narrow_source,
        &narrow_prepared,
    );

    runtime.resize_history_row_delta = null;
    var grown_narrow_source = try testSource(
        alloc,
        grown_flow,
        runtime.layout.cols,
    );
    defer grown_narrow_source.deinit(alloc);
    var grown_narrow_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &grown_narrow_source,
    );
    defer grown_narrow_prepared.deinit(alloc);
    try commitPreparedForTest(
        &runtime,
        alloc,
        &grown_narrow_source,
        &grown_narrow_prepared,
    );
    const compatible = runtime.stableTranscriptProjectionForFlow(grown_flow) orelse
        return error.TestExpectedStableTranscript;
    const compatible_origin = compatible.measured_history_origin orelse
        return error.TestExpectedMeasuredHistoryOrigin;
    try std.testing.expectEqual(
        source_origin,
        compatible_origin.source_visual_offset,
    );

    runtime.layout = transcriptTestLayout(24, 12, 8);
    runtime.resize_history_row_delta = 0;
    var grown_wide_source = try testSource(
        alloc,
        grown_flow,
        runtime.layout.cols,
    );
    defer grown_wide_source.deinit(alloc);
    var restored = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &grown_wide_source,
    );
    defer restored.deinit(alloc);
    try std.testing.expectEqual(
        source_origin,
        preparedVisualOffsetForTest(&restored),
    );
    try commitPreparedForTest(
        &runtime,
        alloc,
        &grown_wide_source,
        &restored,
    );
    const restored_projection = runtime.stableTranscriptProjectionForFlow(
        grown_flow,
    ) orelse return error.TestExpectedStableTranscript;
    try std.testing.expectEqual(source_origin, restored_projection.visual_offset);
    try std.testing.expect(restored_projection.measured_history_origin == null);
    runtime.resize_history_row_delta = null;
    try expectRendererAppendRestored(
        &runtime,
        alloc,
        grown_flow,
        grown_flow ++
            "post-restore append 0\npost-restore append 1\n" ++
            "post-restore append 2\npost-restore append 3\n" ++
            "post-restore append 4\npost-restore append 5\n",
    );
}

test "unrepresentable zero reverse rebases to natural source projection" {
    const alloc = std.testing.allocator;
    const flow =
        "line 00\n" ++
        "line 01\n" ++
        "line 02\n" ++
        "line 03\n" ++
        "line 04\n" ++
        "line 05\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(12, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var narrow_source = try testSource(alloc, flow, runtime.layout.cols);
    defer narrow_source.deinit(alloc);
    var narrow_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &narrow_source,
    );
    defer narrow_prepared.deinit(alloc);
    try installStableAnchorWithOriginForTest(
        &runtime,
        alloc,
        flow,
        narrow_prepared.selection,
        preparedVisualOffsetForTest(&narrow_prepared),
        narrow_prepared.cursor.cursor_row,
        narrow_prepared.cursor.cursor_col,
        730,
        .{
            .source_cols = 24,
            .source_visual_offset = 99,
        },
    );

    runtime.layout = transcriptTestLayout(24, 12, 8);
    runtime.resize_history_row_delta = null;
    var wide_source = try testSource(alloc, flow, runtime.layout.cols);
    defer wide_source.deinit(alloc);
    var natural = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &wide_source,
    );
    defer natural.deinit(alloc);
    const natural_offset = preparedVisualOffsetForTest(&natural);

    runtime.resize_history_row_delta = 0;
    var rebased = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &wide_source,
    );
    defer rebased.deinit(alloc);
    try std.testing.expectEqual(
        natural_offset,
        preparedVisualOffsetForTest(&rebased),
    );
    try std.testing.expect(rebased.measured_history_origin_consumed);
}

test "measured resize history excludes synthetic reflow fallback" {
    const alloc = std.testing.allocator;
    const flow =
        "stable 00\nstable 01\nstable 02\nstable 03\nstable 04\n" ++
        "stable 05\nstable 06\nstable 07\nstable 08\nstable 09\n" ++
        "stable 10\nstable 11\nstable 12\nstable 13\nstable 14\n" ++
        "stable 15\nstable 16\nstable 17\nstable 18\nstable 19\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        testSelectionInArea(0, 1, 4),
        0,
        4,
        1,
        46,
    );

    const shadow = runtime.shadow_vt.?;
    shadow.cells[19].codepoint = 'x';
    shadow.cursor_row = 8;
    shadow.cursor_col = 1;
    runtime.viewport_clear_pending = true;
    runtime.layout = transcriptTestLayout(10, 8, 2);

    runtime.resize_history_row_delta = 2;
    var measured_source = try testSource(alloc, flow, runtime.layout.cols);
    defer measured_source.deinit(alloc);
    var measured_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &measured_source,
    );
    defer measured_prepared.deinit(alloc);
    const measured = runtime.planTranscriptScrollForFrame(&measured_prepared, false, false);
    try std.testing.expect(measured.recovery_rebase);
    try std.testing.expectEqual(@as(u16, 0), measured.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 0), measured.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), measured.planned_rows);
    if (measured_prepared.measured_history_origin == null) {
        return error.TestExpectedMeasuredHistoryOrigin;
    }
    const prepared_endpoint = measured_prepared.measured_history_origin.?.endpoint;

    runtime.resize_history_row_delta = 0;
    var zero_source = try testSource(alloc, flow, runtime.layout.cols);
    defer zero_source.deinit(alloc);
    var zero_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &zero_source,
    );
    defer zero_prepared.deinit(alloc);
    const zero = runtime.planTranscriptScrollForFrame(&zero_prepared, false, false);
    try std.testing.expect(zero.recovery_rebase);
    try std.testing.expectEqual(@as(u16, 0), zero.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 0), zero.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), zero.planned_rows);

    runtime.resize_history_row_delta = null;
    var fallback_source = try testSource(alloc, flow, runtime.layout.cols);
    defer fallback_source.deinit(alloc);
    var fallback_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &fallback_source,
    );
    defer fallback_prepared.deinit(alloc);
    const fallback = runtime.planTranscriptScrollForFrame(&fallback_prepared, false, false);
    try std.testing.expect(fallback.recovery_rebase);
    try std.testing.expectEqual(@as(u16, 2), fallback.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 0), fallback.semantic_rows);
    try std.testing.expectEqual(@as(u16, 2), fallback.planned_rows);

    runtime.resize_history_row_delta = 2;
    try commitPreparedForTest(
        &runtime,
        alloc,
        &measured_source,
        &measured_prepared,
    );
    const committed = runtime.stableTranscriptProjectionForFlow(flow) orelse
        return error.TestExpectedStableTranscript;
    try std.testing.expectEqualDeep(
        prepared_endpoint,
        committed.measured_history_origin.?.endpoint,
    );
}

test "measured resize releases one physical boundary row" {
    const alloc = std.testing.allocator;
    const flow =
        "stable 00\nstable 01\nstable 02\nstable 03\nstable 04\n" ++
        "stable 05\nstable 06\nstable 07\nstable 08\nstable 09\n" ++
        "stable 10\nstable 11\nstable 12\nstable 13\nstable 14\n" ++
        "stable 15\nstable 16\nstable 17\nstable 18\nstable 19\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
        .full_transcript = .{ .depth = .full },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        testSelectionInArea(0, 1, 4),
        0,
        4,
        1,
        46,
    );

    const shadow = runtime.shadow_vt.?;
    shadow.cells[19].codepoint = 'x';
    shadow.cursor_row = 8;
    shadow.cursor_col = 1;
    runtime.viewport_clear_pending = true;
    runtime.layout = transcriptTestLayout(10, 8, 3);
    runtime.resize_history_row_delta = 2;

    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &source,
    );
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);

    try std.testing.expect(facts.recovery_rebase);
    try std.testing.expectEqual(@as(u16, 1), facts.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 1), facts.planned_rows);
}

test "finalized transcript transition owns append suffix and commits one anchor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try installStableAnchorForTest(&runtime, alloc, "old\n", testSelection(0), 0, 3, 1, 43);

    var source = try testSource(alloc, "old\nnew\n", runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = transcript_painter.PreparedTranscriptSurfacePaint{
        .bytes = source.bytes,
        .selection = testSelection(1),
        .cursor = .{ .cursor_row = 4, .cursor_col = 1, .replaceable_row = 4 },
    };
    defer prepared.deinit(alloc);
    try prepared.line_visual_rows.appendSlice(alloc, &.{ 1, 1 });
    try fillPreparedLinesFromFlowForTest(&prepared, alloc, runtime.layout.cols);
    const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, 1);
    var plan = testPaintPlan(&runtime, prepared.selection);
    const target_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        target_layout,
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    try std.testing.expectEqualStrings("new\r\n", transition.document_append.bytes);
    try std.testing.expectEqual(@as(u16, 3), transition.document_append.start_row);
    try std.testing.expectEqual(@as(u16, 1), transition.document_append.start_col);

    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = false,
            .terminal_scroll_rows_committed = 1,
            .document_append_committed = true,
            .committed_cursor_row = 4,
            .committed_cursor_col = 1,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }

    const diagnostic = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(transcript_runtime.TranscriptCommitDiagnosticState.stable, diagnostic.state);
    try std.testing.expectEqual(@as(?usize, 1), diagnostic.stable_start_line);
    try std.testing.expectEqual(@as(u32, 1), diagnostic.visual_offset);
    const stable = runtime.stableTranscriptProjectionForFlow("old\nnew\n").?;
    try std.testing.expectEqual(@as(u16, 4), stable.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), stable.cursor_col);
}

test "transcript transition staging preserves prior commit across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkTranscriptTransitionStagingAllocationFailures,
        .{},
    );
}

test "committed transcript transition installation performs no allocation" {
    const backing = testing_allocator.no_resize;
    var failing = std.testing.FailingAllocator.init(backing, .{});
    const alloc = failing.allocator();
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try installStableAnchorForTest(&runtime, alloc, "old\n", testSelection(0), 0, 3, 1, 72);

    var source = try testSource(alloc, "old\nnew\n", runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = transcript_painter.PreparedTranscriptSurfacePaint{
        .bytes = source.bytes,
        .selection = testSelection(1),
        .cursor = .{ .cursor_row = 4, .cursor_col = 1, .replaceable_row = 4 },
    };
    defer prepared.deinit(alloc);
    try prepared.line_visual_rows.appendSlice(alloc, &.{ 1, 1 });
    try fillPreparedLinesFromFlowForTest(&prepared, alloc, runtime.layout.cols);
    const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, 1);
    var plan = testPaintPlan(&runtime, prepared.selection);
    const target_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        target_layout,
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    failing.fail_index = failing.alloc_index;
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = false,
            .terminal_scroll_rows_committed = 1,
            .document_append_committed = true,
            .committed_cursor_row = 4,
            .committed_cursor_col = 1,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }

    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
}

test "transcript recovery debt does not double count unmaterialized inline rows" {
    const alloc = std.testing.allocator;
    const flow =
        "00\n01\n02\n03\n04\n05\n06\n07\n" ++
        "08\n09\n10\n11\n12\n13\n14\n15";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "recovery-debt.log", .{ .read = true });
    defer sink.close(io_mod.getIo());
    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = transcriptTestLayout(20, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var stable_source = try testSource(alloc, flow, runtime.layout.cols);
    defer stable_source.deinit(alloc);
    var stable_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &stable_source,
    );
    defer stable_prepared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 8), stable_prepared.selection.start_line);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        stable_prepared.selection,
        8,
        stable_prepared.cursor.cursor_row,
        stable_prepared.cursor.cursor_col,
        44,
    );

    runtime.owned_top_row = 5;
    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 12), prepared.selection.start_line);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u16, 4), facts.semantic_rows);
    const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 5, 3, 4);
    try std.testing.expectEqual(@as(u16, 1), scroll_plan.remaining_inline_advance_rows);
    var plan = testPaintPlan(&runtime, prepared.selection);
    const target_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        target_layout,
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    runtime.ackPreservedRowReleaseAssumeValid(
        scroll_plan,
        scroll_plan.terminal_scroll_rows,
    );
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = false,
            .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
            .document_append_committed = false,
            .committed_cursor_row = prepared.cursor.cursor_row,
            .committed_cursor_col = prepared.cursor.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
    try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (transition.recovery_projection_deferred) transition.visual_offset else null);

    const diagnostic = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(transcript_runtime.TranscriptCommitDiagnosticState.recovering, diagnostic.state);
    try std.testing.expectEqual(@as(u16, 1), remainingInlineRowsForTest(&runtime));
    try std.testing.expectEqual(@as(u32, 11), diagnostic.visual_offset);

    var recovery_source = try testSource(alloc, flow, runtime.layout.cols);
    defer recovery_source.deinit(alloc);
    var recovery_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &recovery_source,
    );
    defer recovery_prepared.deinit(alloc);
    const recovery_facts = runtime.planTranscriptScrollForFrame(&recovery_prepared, false, false);
    try std.testing.expectEqual(@as(u16, 1), recovery_facts.planned_rows);
    const recovery_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        recovery_facts.planned_rows,
    );
    var recovery_plan = testPaintPlan(&runtime, recovery_prepared.selection);
    const recovery_layout =
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(recovery_plan);
    var recovery_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &recovery_source,
        &recovery_prepared,
        recovery_layout,
        &recovery_plan,
        recovery_scroll_plan,
    );
    defer recovery_transition.deinit(alloc);
    // The frame goes to the terminal's stand-in whole: the shadow takes its
    // bytes, and its own result says what it committed.
    var recovery_painter = PreparedTranscriptFramePainter{
        .runtime = &runtime,
        .alloc = alloc,
        .prepared = &recovery_prepared,
    };
    var recovery_metrics: Metrics = .{};
    const recovery_result = try render_engine.frame_builder.buildAndFlushFrame(alloc, &runtime, &recovery_metrics, .{
        .plan = recovery_plan,
        .scroll_plan = recovery_scroll_plan,
        .document_append = recovery_transition.document_append,
        .proven_clear_floor = recovery_transition.clear_floor,
        .body_painter = .{ .ctx = &recovery_painter, .paint = PreparedTranscriptFramePainter.paint },
    });
    try std.testing.expectEqual(render_engine.terminal_diff.ShadowCommitState.committed, recovery_result.shadow_state);
    runtime.ackPreservedRowReleaseAssumeValid(recovery_scroll_plan, recovery_result.terminal_scroll_rows_committed);
    runtime.consumeTranscriptTransitionWithCommit(alloc, &recovery_transition, recovery_result, recovery_result.scrollCommit(recovery_transition.scroll_plan));
    const settled = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(transcript_runtime.TranscriptCommitDiagnosticState.stable, settled.state);
    try std.testing.expectEqual(@as(u16, 0), remainingInlineRowsForTest(&runtime));
    try std.testing.expectEqual(@as(u32, 12), settled.visual_offset);
}

test "committed resize cleanup retains fallback recovery reflow debt" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try enterResizeReflowRecovery(
        &runtime,
        alloc,
        null,
        .committed,
    );
    const recovery_offset = runtime.transcriptCommitDiagnostic().visual_offset;

    runtime.resize_history_row_delta = null;
    var source = try testSource(alloc, "stable\nbase\n", runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u16, 1), facts.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 1), facts.planned_rows);

    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    const target_layout =
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        target_layout,
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    try std.testing.expect(transition.document_append.isEmpty());

    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 0,
            .changed_cells = 0,
            .full_repaint = true,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = 2,
            .committed_cursor_col = 1,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }

    const recovery = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        recovery.state,
    );
    try std.testing.expectEqual(recovery_offset, recovery.visual_offset);
    try std.testing.expectEqual(@as(u16, 1), remainingInlineRowsForTest(&runtime));

    var complete_source = try testSource(alloc, "stable\nbase\n", runtime.layout.cols);
    defer complete_source.deinit(alloc);
    var complete_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &complete_source,
    );
    defer complete_prepared.deinit(alloc);
    const complete_facts = runtime.planTranscriptScrollForFrame(&complete_prepared, false, false);
    try std.testing.expect(complete_facts.recovery_rebase);
    try std.testing.expectEqual(@as(u16, 1), complete_facts.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 0), complete_facts.semantic_rows);
    const complete_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        complete_facts.planned_rows,
    );
    var complete_plan = testPaintPlan(&runtime, complete_prepared.selection);
    var complete_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &complete_source,
        &complete_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(complete_plan),
        &complete_plan,
        complete_scroll_plan,
    );
    defer complete_transition.deinit(alloc);
    try std.testing.expectEqual(recovery_offset, complete_transition.visual_offset);
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = complete_scroll_plan.terminal_scroll_rows,
            .document_append_committed = false,
            .committed_cursor_row = complete_transition.cursor_row,
            .committed_cursor_col = complete_transition.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &complete_transition, transition_commit_result, transition_commit_result.scrollCommit(complete_transition.scroll_plan));
    }

    const stable = runtime.stableTranscriptProjectionForFlow("stable\nbase\n") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(recovery_offset, stable.visual_offset);
}

test "invalid origin partial recovery rebases until complete repaint then appends" {
    const alloc = std.testing.allocator;
    const flow = "0\n1\n2\n3\n4\n5\n6\n7";
    const grown_flow = flow ++ "\n8\n9";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var first_source = try testSource(alloc, flow, runtime.layout.cols);
    defer first_source.deinit(alloc);
    var first_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &first_source,
    );
    defer first_prepared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4), first_prepared.selection.start_line);

    const first_facts = runtime.planTranscriptScrollForFrame(&first_prepared, false, false);
    try std.testing.expect(first_facts.recovery_rebase);
    try std.testing.expect(!first_facts.recovery_projection_deferred);
    try std.testing.expectEqual(@as(u16, 0), first_facts.planned_rows);
    const first_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        first_facts.planned_rows,
    );
    var first_plan = testPaintPlan(&runtime, first_prepared.selection);
    var first_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &first_source,
        &first_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(first_plan),
        &first_plan,
        first_scroll_plan,
    );
    defer first_transition.deinit(alloc);
    try std.testing.expect(first_transition.recovery_rebase);
    try std.testing.expect(first_transition.document_append.isEmpty());
    try expectFinalizedRecoveryProjectionPaintsCoherently(
        &runtime,
        alloc,
        first_plan,
        &first_prepared,
        &first_transition,
        "4",
    );

    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = first_transition.cursor_row,
            .committed_cursor_col = first_transition.cursor_col,
            .shadow_state = .terminal_partial_write,
            .cut = scrollCutForTest(),
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &first_transition, transition_commit_result, transition_commit_result.scrollCommit(first_transition.scroll_plan));
    }
    var recovery = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        recovery.state,
    );
    try std.testing.expectEqual(@as(u16, 0), remainingInlineRowsForTest(&runtime));
    try std.testing.expect(runtime.stableTranscriptProjectionForFlow(flow) == null);

    var repeated_source = try testSource(alloc, flow, runtime.layout.cols);
    defer repeated_source.deinit(alloc);
    var repeated_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &repeated_source,
    );
    defer repeated_prepared.deinit(alloc);
    const repeated_facts = runtime.planTranscriptScrollForFrame(&repeated_prepared, false, false);
    try std.testing.expect(repeated_facts.source_compatible);
    try std.testing.expect(repeated_facts.recovery_rebase);
    try std.testing.expect(!repeated_facts.recovery_projection_deferred);
    try std.testing.expectEqual(@as(u16, 0), repeated_facts.resize_reflow_rows);
    try std.testing.expectEqual(@as(u16, 0), repeated_facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), repeated_facts.planned_rows);

    const repeated_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        repeated_facts.planned_rows,
    );
    var repeated_plan = testPaintPlan(&runtime, repeated_prepared.selection);
    var repeated_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &repeated_source,
        &repeated_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(repeated_plan),
        &repeated_plan,
        repeated_scroll_plan,
    );
    defer repeated_transition.deinit(alloc);
    try std.testing.expect(repeated_transition.recovery_rebase);
    try std.testing.expect(repeated_transition.document_append.isEmpty());
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = repeated_transition.cursor_row,
            .committed_cursor_col = repeated_transition.cursor_col,
            .shadow_state = .terminal_partial_write,
            .cut = scrollCutForTest(),
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &repeated_transition, transition_commit_result, transition_commit_result.scrollCommit(repeated_transition.scroll_plan));
    }
    recovery = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        recovery.state,
    );
    try std.testing.expectEqual(@as(u16, 0), remainingInlineRowsForTest(&runtime));
    try std.testing.expect(runtime.stableTranscriptProjectionForFlow(flow) == null);

    var complete_source = try testSource(alloc, flow, runtime.layout.cols);
    defer complete_source.deinit(alloc);
    var complete_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &complete_source,
    );
    defer complete_prepared.deinit(alloc);
    const complete_facts = runtime.planTranscriptScrollForFrame(&complete_prepared, false, false);
    try std.testing.expect(complete_facts.recovery_rebase);
    try std.testing.expect(!complete_facts.recovery_projection_deferred);
    const complete_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        complete_facts.planned_rows,
    );
    var complete_plan = testPaintPlan(&runtime, complete_prepared.selection);
    var complete_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &complete_source,
        &complete_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(complete_plan),
        &complete_plan,
        complete_scroll_plan,
    );
    defer complete_transition.deinit(alloc);
    try std.testing.expect(complete_transition.document_append.isEmpty());
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = complete_transition.cursor_row,
            .committed_cursor_col = complete_transition.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &complete_transition, transition_commit_result, transition_commit_result.scrollCommit(complete_transition.scroll_plan));
    }
    try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (complete_transition.recovery_projection_deferred) complete_transition.visual_offset else null);

    const settled = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        settled.state,
    );
    try std.testing.expectEqual(@as(u16, 0), remainingInlineRowsForTest(&runtime));
    const stable = runtime.stableTranscriptProjectionForFlow(flow) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 4), stable.selection.start_line);
    try std.testing.expectEqual(@as(u32, 4), stable.visual_offset);

    var append_source = try testSource(alloc, grown_flow, runtime.layout.cols);
    defer append_source.deinit(alloc);
    var append_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &append_source,
    );
    defer append_prepared.deinit(alloc);
    const append_facts = runtime.planTranscriptScrollForFrame(&append_prepared, false, false);
    try std.testing.expect(append_facts.source_compatible);
    try std.testing.expectEqual(@as(u16, 2), append_facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 2), append_facts.planned_rows);
    const append_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        append_facts.planned_rows,
    );
    var append_plan = testPaintPlan(&runtime, append_prepared.selection);
    var append_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &append_source,
        &append_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(append_plan),
        &append_plan,
        append_scroll_plan,
    );
    defer append_transition.deinit(alloc);
    try expectDocumentWireEqualsLogical(
        alloc,
        grown_flow[flow.len..],
        append_transition.document_append.bytes,
    );
    try std.testing.expectEqual(
        stable.cursor_row,
        append_transition.document_append.start_row,
    );
    try std.testing.expectEqual(
        stable.cursor_col,
        append_transition.document_append.start_col,
    );
}

test "recovery projection paints wrapped partial blank tail from acknowledged endpoint" {
    const alloc = std.testing.allocator;
    const flow = "abcdefghijklmno\nalpha\n\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(5, 10, 6),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const attempt_offset = try enterRendererDerivedSemanticRecovery(
        &runtime,
        alloc,
        flow,
        3,
        1,
        null,
    );
    try std.testing.expectEqual(@as(u32, 2), attempt_offset);
    runtime.layout = transcriptTestLayout(5, 10, 6);

    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), prepared.selection.start_line);
    try std.testing.expectEqual(@as(u16, 0), prepared.selection.partial_skip_rows);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u16, 1), facts.semantic_rows);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    try std.testing.expectEqual(@as(u32, 2), transition.visual_offset);
    try std.testing.expectEqual(@as(usize, 0), transition.selection.start_line);
    try std.testing.expectEqual(@as(u16, 2), transition.selection.partial_skip_rows);
    try std.testing.expectEqual(@as(u16, 3), transition.selection.last_visible_row);
    try std.testing.expect(transition.selection.last_visible_row_blank);
    try std.testing.expectEqual(@as(u16, 4), transition.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), transition.cursor_col);
    try expectFinalizedRecoveryProjectionPaintsCoherently(
        &runtime,
        alloc,
        plan,
        &prepared,
        &transition,
        "klmno",
    );
}

/// A recovery that owes one semantic row and whose progress the shadow
/// shows at the transcript area's top, as "recovery projection paints wrapped partial blank tail
/// from acknowledged endpoint" sets it up, then its next frame's source.
fn enterOneRowRecoveryForTest(runtime: *TranscriptRuntime, alloc: Allocator) !TranscriptPreparationSource {
    const flow = "abcdefghijklmno\nalpha\n\n";
    _ = try enterRendererDerivedSemanticRecovery(runtime, alloc, flow, 3, 1, null);
    runtime.layout = transcriptTestLayout(5, 10, 6);
    const receipt = &runtime.transcript_commit_state.recovering;
    try std.testing.expect(receipt.accepted_visual_offset > 0);
    var source = try testSource(alloc, flow, runtime.layout.cols);
    errdefer source.deinit(alloc);
    const area: render_engine.frame_layout.FrameRect = .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom };
    try std.testing.expect(try runtime.recoveryRunProvenForTest(alloc, &source, area) > 0);
    return source;
}

test "a recovery whose screen top is on its progress scrolls no row while rows are owed behind it" {
    // A scroll writes the screen's rows to scrollback after its history, so
    // with rows owed between the history and the progress, the top row on
    // the progress is not the row scrollback is owed next.
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(5, 10, 6),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var source = try enterOneRowRecoveryForTest(&runtime, alloc);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const receipt = &runtime.transcript_commit_state.recovering;
    receipt.accepted_history_visual_offset = receipt.accepted_visual_offset - 1;

    // A gap that owes nothing, as footer displacement leaves, still lets
    // the row scroll from the progress.
    receipt.history_catchup_pending = false;
    const gap = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u32, 1), gap.semantic_rows);
    try std.testing.expectEqual(receipt.accepted_visual_offset, gap.source_visual_offset);

    // Rows owed behind the progress: none scrolls, and the frame owes them
    // behind the live view.
    receipt.history_catchup_pending = true;
    const owed = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u32, 0), owed.semantic_rows);
    try std.testing.expect(owed.history_behind_live_view);
}

test "a recovery from rows owed behind the live view keeps its view at the frame's target" {
    // No scroll writes rows owed behind the live view, so the progress need
    // not fit the area: the view stays at the frame's target, which does.
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(5, 10, 6),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var source = try enterOneRowRecoveryForTest(&runtime, alloc);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const receipt = &runtime.transcript_commit_state.recovering;

    const progress = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(receipt.accepted_visual_offset, progress.source_visual_offset);
    try std.testing.expect(progress.source_visual_offset != progress.target_visual_offset);

    receipt.history_behind_live_view = true;
    const behind = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u32, 0), behind.semantic_rows);
    try std.testing.expectEqual(behind.target_visual_offset, behind.source_visual_offset);
}

test "recovery projection moves cursor for zero-row trailing newline growth" {
    const alloc = std.testing.allocator;
    const attempt_flow = "a\nb\nc";
    const grown_flow = attempt_flow ++ "\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const attempt_offset = try enterRendererDerivedSemanticRecovery(
        &runtime,
        alloc,
        attempt_flow,
        2,
        0,
        null,
    );
    try std.testing.expectEqual(@as(u32, 1), attempt_offset);
    runtime.layout = transcriptTestLayout(20, 8, 3);

    var source = try testSource(alloc, grown_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u16, 1), facts.semantic_rows);
    try std.testing.expectEqual(@as(u32, 0), facts.target_visual_offset);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    try std.testing.expectEqual(@as(u32, 1), transition.visual_offset);
    try std.testing.expectEqual(@as(usize, 1), transition.selection.start_line);
    try std.testing.expectEqual(@as(u16, 2), transition.selection.last_visible_row);
    try std.testing.expectEqual(@as(u16, 3), transition.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), transition.cursor_col);
    try expectFinalizedRecoveryProjectionPaintsCoherently(
        &runtime,
        alloc,
        plan,
        &prepared,
        &transition,
        "b",
    );
}

test "recovery projection relocates replaceable row through production painter" {
    const alloc = std.testing.allocator;
    const flow = "a\nb\nc\nreplace";
    const replaceable_start = std.mem.findScalarLast(u8, flow, '\n').? + 1;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 5),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const attempt_offset = try enterRendererDerivedSemanticRecovery(
        &runtime,
        alloc,
        flow,
        2,
        1,
        replaceable_start,
    );
    try std.testing.expectEqual(@as(u32, 2), attempt_offset);
    runtime.layout = transcriptTestLayout(20, 8, 6);

    var source = try testSourceWithReplaceableTail(
        alloc,
        flow,
        runtime.layout.cols,
        replaceable_start,
    );
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 4), prepared.cursor.replaceable_row);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u16, 1), facts.semantic_rows);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    try std.testing.expectEqual(@as(u32, 2), transition.visual_offset);
    try std.testing.expectEqual(@as(usize, 2), transition.selection.start_line);
    try std.testing.expectEqual(@as(u16, 2), transition.selection.replaceable_start_row);
    try std.testing.expectEqual(@as(u16, 2), transition.replaceable_row);
    try expectFinalizedRecoveryProjectionPaintsCoherently(
        &runtime,
        alloc,
        plan,
        &prepared,
        &transition,
        "c",
    );
}

test "row-only shrink defers wrapped recovery projection and later converges" {
    const alloc = std.testing.allocator;
    const flow = "abcdefghijklmno\nalpha\n\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(5, 10, 6),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const attempt_offset = try enterRendererDerivedSemanticRecovery(
        &runtime,
        alloc,
        flow,
        3,
        1,
        null,
    );
    try std.testing.expectEqual(@as(u32, 2), attempt_offset);
    runtime.layout = transcriptTestLayout(5, 10, 2);

    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), prepared.selection.start_line);
    try std.testing.expectEqual(@as(u16, 0), prepared.selection.partial_skip_rows);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u16, 1), facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);
    try std.testing.expect(facts.recovery_projection_deferred);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    try std.testing.expect(transition.document_append.isEmpty());
    try std.testing.expect(transition.recovery_projection_deferred);
    try std.testing.expectEqual(@as(u32, 3), transition.visual_offset);
    try expectFinalizedRecoveryProjectionPaintsCoherently(
        &runtime,
        alloc,
        plan,
        &prepared,
        &transition,
        "alpha",
    );

    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = 0,
            .document_append_committed = false,
            .committed_cursor_row = transition.cursor_row,
            .committed_cursor_col = transition.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
    try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (transition.recovery_projection_deferred) transition.visual_offset else null);
    var diagnostic = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        diagnostic.state,
    );
    try std.testing.expectEqual(@as(u16, 1), remainingInlineRowsForTest(&runtime));
    try std.testing.expectEqual(@as(u32, 1), diagnostic.visual_offset);

    runtime.layout = transcriptTestLayout(5, 10, 3);
    var recovery_source = try testSource(alloc, flow, runtime.layout.cols);
    defer recovery_source.deinit(alloc);
    var recovery_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &recovery_source,
    );
    defer recovery_prepared.deinit(alloc);
    const recovery_facts = runtime.planTranscriptScrollForFrame(&recovery_prepared, false, false);
    // The deferred frame painted view row 3 at the area's top while the
    // progress is at row 1. The area grows back: scrolling from the progress
    // would put that screen row into scrollback where row 1 belongs. The row
    // is owed behind the live view, and the frame paints at its target
    // (`tests/tla/screen_proof/ScreenProof.tla` Trust).
    try std.testing.expectEqual(@as(u16, 0), recovery_facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), recovery_facts.planned_rows);
    try std.testing.expect(!recovery_facts.recovery_projection_deferred);
    try std.testing.expect(recovery_facts.history_behind_live_view);
    try std.testing.expectEqual(@as(u32, 2), recovery_facts.target_visual_offset);
    const recovery_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        recovery_facts.planned_rows,
    );
    var recovery_plan = testPaintPlan(&runtime, recovery_prepared.selection);
    var recovery_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &recovery_source,
        &recovery_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(recovery_plan),
        &recovery_plan,
        recovery_scroll_plan,
    );
    defer recovery_transition.deinit(alloc);
    try std.testing.expect(!recovery_transition.recovery_projection_deferred);
    try std.testing.expectEqual(@as(u32, 2), recovery_transition.visual_offset);
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = recovery_scroll_plan.terminal_scroll_rows,
            .document_append_committed = !recovery_transition.document_append.isEmpty(),
            .committed_cursor_row = recovery_transition.cursor_row,
            .committed_cursor_col = recovery_transition.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &recovery_transition, transition_commit_result, transition_commit_result.scrollCommit(recovery_transition.scroll_plan));
    }
    try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (recovery_transition.recovery_projection_deferred) recovery_transition.visual_offset else null);
    diagnostic = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(transcript_runtime.TranscriptCommitDiagnosticState.stable, diagnostic.state);
    try std.testing.expectEqual(@as(u32, 2), diagnostic.visual_offset);
    try std.testing.expectEqual(@as(u32, 1), diagnostic.history_visual_offset);
    try std.testing.expect(runtime.historyCatchupPending());

    // The stable anchor writes the owed row as a history slice and converges.
    var slice_source = try testSource(alloc, flow, runtime.layout.cols);
    defer slice_source.deinit(alloc);
    var slice_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &slice_source);
    defer slice_prepared.deinit(alloc);
    const slice_facts = runtime.planTranscriptScrollForFrame(&slice_prepared, false, false);
    const slice_scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        slice_facts.planned_rows,
    );
    var slice_plan = testPaintPlan(&runtime, slice_prepared.selection);
    var slice_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &slice_source,
        &slice_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(slice_plan),
        &slice_plan,
        slice_scroll_plan,
    );
    defer slice_transition.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 1), slice_facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 1), slice_facts.planned_rows);
    try std.testing.expect(slice_facts.history_behind_live_view);
    try std.testing.expectEqual(render_engine.frame_scroll_plan.FrameDocumentAppendClear{ .rows = 1 }, slice_transition.document_append.clear);
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = slice_scroll_plan.terminal_scroll_rows,
            .document_append_committed = !slice_transition.document_append.isEmpty(),
            .committed_cursor_row = slice_transition.cursor_row,
            .committed_cursor_col = slice_transition.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &slice_transition, transition_commit_result, transition_commit_result.scrollCommit(slice_transition.scroll_plan));
    }
    try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (slice_transition.recovery_projection_deferred) slice_transition.visual_offset else null);
    diagnostic = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(transcript_runtime.TranscriptCommitDiagnosticState.stable, diagnostic.state);
    try std.testing.expectEqual(@as(u32, 2), diagnostic.visual_offset);
    try std.testing.expectEqual(@as(u32, 2), diagnostic.history_visual_offset);
    try std.testing.expect(!runtime.historyCatchupPending());
    const projection = runtime.stableTranscriptProjectionForFlow(flow) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), projection.selection.start_line);
    try std.testing.expectEqual(@as(u16, 2), projection.selection.partial_skip_rows);
    try std.testing.expectEqual(@as(u16, 3), projection.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), projection.cursor_col);
}

test "attempt source projections leave transcript runtime and commit state unchanged" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 12, 8),
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .last_paint_bottom_reserved_rows = 3,
        .pending_scroll_compact = true,
        .replaceable_row = 7,
        .notebook = .{ .last_rendered_cols = 17, .replaceable_last_line = true, .replaceable_start = 2 },
    };
    defer runtime.deinit(alloc);
    var metrics: Metrics = .{};
    try runtime.writeTranscript(
        alloc,
        &metrics,
        "alpha\nbeta\ngamma\ndelta\nepsilon\nzeta\neta\ntheta\n",
        true,
    );
    const entry_id = runtime.notebook.entries.items[0].id();
    runtime.paint_trace.transcript_initialized = true;
    runtime.paint_trace.transcript_top = 9;
    runtime.paint_trace.transcript_bottom = 10;
    runtime.paint_trace.transcript_start_line = 42;
    runtime.paint_trace.transcript_total_lines = 43;
    runtime.paint_trace.transcript_visible_rows = 2;
    runtime.paint_trace.transcript_partial_skip_rows = 1;
    runtime.paint_trace.transcript_entries = 99;
    runtime.paint_trace.transcript_log_frame = true;
    try installStableAnchorForTest(
        &runtime,
        alloc,
        runtime.notebook.transcript.items,
        testSelection(2),
        2,
        6,
        1,
        9,
    );

    const transcript_ptr = runtime.notebook.transcript.items.ptr;
    const transcript_capacity = runtime.notebook.transcript.capacity;
    const transcript_snapshot = try alloc.dupe(u8, runtime.notebook.transcript.items);
    defer alloc.free(transcript_snapshot);
    const paint_trace_snapshot = runtime.paint_trace;
    const commit_snapshot = runtime.transcriptCommitDiagnostic();
    const cursor_row = runtime.cursor_row;
    const cursor_col = runtime.cursor_col;
    const replaceable_last_line = runtime.notebook.replaceable_last_line;
    const replaceable_row = runtime.replaceable_row;
    const replaceable_start = runtime.notebook.replaceable_start;
    const last_rendered_cols = runtime.notebook.last_rendered_cols;
    const last_paint_bottom_reserved_rows = runtime.last_paint_bottom_reserved_rows;

    var source = try runtime.prepareTranscriptSource(alloc, entry_id);
    defer source.deinit(alloc);
    var collapsed = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &source,
        .{ .top = 4, .bottom = 3 },
    );
    collapsed.deinit(alloc);
    var compact = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &source,
        .{ .top = 1, .bottom = 2 },
    );
    defer compact.deinit(alloc);
    var expanded = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &source,
        .{ .top = 1, .bottom = 8 },
    );
    defer expanded.deinit(alloc);
    _ = runtime.planTranscriptScrollForFrame(&compact, false, false);
    _ = runtime.planTranscriptScrollForFrame(&expanded, false, false);

    try std.testing.expectEqual(transcript_ptr, runtime.notebook.transcript.items.ptr);
    try std.testing.expectEqual(transcript_capacity, runtime.notebook.transcript.capacity);
    try std.testing.expectEqualStrings(transcript_snapshot, runtime.notebook.transcript.items);
    try std.testing.expectEqual(last_rendered_cols, runtime.notebook.last_rendered_cols);
    try std.testing.expectEqual(last_paint_bottom_reserved_rows, runtime.last_paint_bottom_reserved_rows);
    try std.testing.expect(runtime.pending_scroll_compact);
    try std.testing.expectEqualDeep(paint_trace_snapshot, runtime.paint_trace);
    try std.testing.expectEqualDeep(commit_snapshot, runtime.transcriptCommitDiagnostic());
    try std.testing.expectEqual(cursor_row, runtime.cursor_row);
    try std.testing.expectEqual(cursor_col, runtime.cursor_col);
    try std.testing.expectEqual(replaceable_last_line, runtime.notebook.replaceable_last_line);
    try std.testing.expectEqual(replaceable_row, runtime.replaceable_row);
    try std.testing.expectEqual(replaceable_start, runtime.notebook.replaceable_start);
}

fn checkPrepareTranscriptSourceAllocationFailures(alloc: Allocator) !void {
    const welcome =
        "fx welcome banner line one\n" ++
        "fx welcome banner line two\n";
    const summary = "● 2 command lines folded\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(24, 10, 6),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 1024 },
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, welcome, .welcome);
    const summary_entry_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        summary,
        .subagent_status,
    );

    var uncapped = try runtime.prepareTranscriptSource(alloc, summary_entry_id);
    defer uncapped.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 6), uncapped.preview.natural_visual_rows);
    try std.testing.expectEqual(
        transcript_blocks.LeadingWelcomeBoundary{
            .full_cut_line = 3,
            .tail_replay_line = 1,
        },
        uncapped.welcome_boundary.?,
    );
    try std.testing.expectEqual(@as(?usize, 3), uncapped.welcome_cut_line);

    runtime.notebook.max_transcript_bytes = summary.len;
    var source = try runtime.prepareTranscriptSource(alloc, summary_entry_id);
    defer source.deinit(alloc);

    try std.testing.expect(welcome.len + summary.len > runtime.notebook.max_transcript_bytes);
    try std.testing.expectEqualStrings(uncapped.bytes, source.bytes);
    try std.testing.expect(source.bytes.len > runtime.notebook.max_transcript_bytes);
    try std.testing.expectEqual(@as(u16, 6), source.preview.natural_visual_rows);
    try std.testing.expectEqual(
        transcript_blocks.LeadingWelcomeBoundary{
            .full_cut_line = 3,
            .tail_replay_line = 1,
        },
        source.welcome_boundary.?,
    );
    try std.testing.expectEqual(@as(?usize, 3), source.welcome_cut_line);
}

test "structured transcript source frees every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkPrepareTranscriptSourceAllocationFailures,
        .{},
    );
}

fn checkPreviewPreparationFailureLeavesRuntimeUnchanged(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(24, 10, 6),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 128, .last_rendered_cols = 17 },
    };
    defer runtime.deinit(alloc);
    try runtime.initBacking(alloc);

    const entry_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "recorded source\n",
        .subagent_status,
    );
    runtime.notebook.transcript.clearRetainingCapacity();
    try runtime.notebook.transcript.appendSlice(alloc, "poisoned cache\n");
    runtime.notebook.transcript_cache_origin_untrimmed = false;
    runtime.transcript_band_dirty = false;
    runtime.paint_trace.transcript_initialized = true;
    runtime.paint_trace.transcript_start_line = 41;

    const entry_count = runtime.notebook.entries.items.len;
    const next_entry_id = runtime.notebook.next_entry_id;
    const commit_state = runtime.transcriptCommitDiagnostic();
    const paint_trace = runtime.paint_trace;
    const pending_repaints = runtime.render_requests.pendingReasonCount();

    _ = previewTranscriptFlowForTest(&runtime, alloc) catch |err| {
        try std.testing.expectEqualStrings("poisoned cache\n", runtime.notebook.transcript.items);
        try std.testing.expectEqual(entry_count, runtime.notebook.entries.items.len);
        try std.testing.expectEqual(entry_id, runtime.notebook.entries.items[0].id());
        try std.testing.expectEqualStrings(
            "recorded source\n",
            runtime.notebook.entries.items[0].raw_bytes.bytes,
        );
        try std.testing.expectEqual(next_entry_id, runtime.notebook.next_entry_id);
        try std.testing.expectEqualDeep(commit_state, runtime.transcriptCommitDiagnostic());
        try std.testing.expectEqualDeep(paint_trace, runtime.paint_trace);
        try std.testing.expectEqual(
            pending_repaints,
            runtime.render_requests.pendingReasonCount(),
        );
        try std.testing.expect(!runtime.transcript_band_dirty);
        return err;
    };
}

test "preview preparation failure leaves cache entries anchors and repaint state unchanged" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkPreviewPreparationFailureLeavesRuntimeUnchanged,
        .{},
    );
}

test "structured source keeps tracked entries before the cache tail" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 10, 6),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "removed\n",
        .subagent_status,
    );
    const retained_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "tracked\n",
        .subagent_status,
    );
    runtime.notebook.max_transcript_bytes = "tracked".len + 1;

    var retained = try runtime.prepareTranscriptSource(alloc, retained_id);
    defer retained.deinit(alloc);
    try std.testing.expectEqualStrings("removed\ntracked", retained.bytes);

    runtime.notebook.max_transcript_bytes = 4;
    var partial = try runtime.prepareTranscriptSource(alloc, retained_id);
    defer partial.deinit(alloc);
    try std.testing.expectEqualStrings("removed\ntracked", partial.bytes);
}

test "structured source keeps welcome boundary before the cache tail" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 10, 6),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "welcome one\nwelcome two\n",
        .welcome,
    );
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "tail\n",
        .subagent_status,
    );

    var uncapped = try runtime.prepareTranscriptSource(alloc, null);
    defer uncapped.deinit(alloc);
    try std.testing.expectEqual(
        transcript_blocks.LeadingWelcomeBoundary{
            .full_cut_line = 3,
            .tail_replay_line = 1,
        },
        uncapped.welcome_boundary.?,
    );
    try std.testing.expectEqual(@as(?usize, 3), uncapped.welcome_cut_line);

    runtime.notebook.max_transcript_bytes = "tail".len + 1;
    var capped = try runtime.prepareTranscriptSource(alloc, null);
    defer capped.deinit(alloc);
    try std.testing.expectEqualStrings("welcome one\nwelcome two\n\ntail", capped.bytes);
    try std.testing.expectEqual(
        transcript_blocks.LeadingWelcomeBoundary{
            .full_cut_line = 3,
            .tail_replay_line = 1,
        },
        capped.welcome_boundary.?,
    );
    try std.testing.expectEqual(@as(?usize, 3), capped.welcome_cut_line);
}

test "structured source derives replaceable span from full bytes" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 5),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "prefix\n",
        .subagent_status,
    );
    _ = try transcript_store.appendReplaceableTranscriptLineSilentClassified(
        &runtime,
        alloc,
        "0123456789",
        .subagent_status,
    );

    runtime.notebook.max_transcript_bytes = "0123456789".len + 1;
    var whole_tail = try runtime.prepareTranscriptSource(alloc, null);
    defer whole_tail.deinit(alloc);
    try std.testing.expectEqualStrings("prefix\n0123456789", whole_tail.bytes);
    try std.testing.expect(whole_tail.replaceable_last_line);
    try std.testing.expectEqual(@as(usize, "prefix\n".len), whole_tail.replaceable_start);

    runtime.notebook.max_transcript_bytes = 4;
    var partial_tail = try runtime.prepareTranscriptSource(alloc, null);
    defer partial_tail.deinit(alloc);
    try std.testing.expectEqualStrings("prefix\n0123456789", partial_tail.bytes);
    try std.testing.expect(partial_tail.replaceable_last_line);
    try std.testing.expectEqual(@as(usize, "prefix\n".len), partial_tail.replaceable_start);

    var partial_paint = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &partial_tail,
    );
    defer partial_paint.deinit(alloc);
    try std.testing.expect(partial_paint.replaceable_last_line);
    try std.testing.expectEqual(@as(usize, "prefix\n".len), partial_paint.replaceable_start);
    try std.testing.expectEqual(@as(u16, 2), partial_paint.selection.replaceable_start_row);

    runtime.notebook.max_transcript_bytes = 0;
    var empty = try runtime.prepareTranscriptSource(alloc, null);
    defer empty.deinit(alloc);
    try std.testing.expectEqualStrings("prefix\n0123456789", empty.bytes);
    try std.testing.expect(empty.replaceable_last_line);
    try std.testing.expectEqual(@as(usize, "prefix\n".len), empty.replaceable_start);
    try std.testing.expectEqual(@as(u16, 2), empty.preview.natural_visual_rows);
    try std.testing.expectEqual(@as(u16, 0), empty.preview.trailing_boundary_blank_rows);
    try std.testing.expectEqual(@as(u16, 1), empty.preview.footer_boundary_gap_rows);
    try std.testing.expectEqual(
        @as(?transcript_blocks.TranscriptBlockKind, .subagent_status),
        empty.preview.tail_kind,
    );
}

test "structured source preview matches full paint geometry" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(4, 8, 5),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "removed-long\n",
        .subagent_status,
    );
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "tail\n\n",
        .subagent_status,
    );
    runtime.notebook.max_transcript_bytes = "tail".len + 1;

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqualStrings("removed-long\ntail", source.bytes);
    try std.testing.expectEqual(@as(u16, 4), source.preview.natural_visual_rows);
    try std.testing.expect(source.preview.trailing_boundary_blank_rows >= 1);
    try std.testing.expect(source.preview.footer_boundary_gap_rows >= 1);
    try std.testing.expectEqual(
        @as(?transcript_blocks.TranscriptBlockKind, .subagent_status),
        source.preview.tail_kind,
    );

    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    try std.testing.expect(prepared.total_lines >= 1);
    try std.testing.expect(prepared.sourceVisualRows().len > 0);

    const solved = render_engine.frame_layout.solve(.{
        .terminal = runtime.layout,
        .owned_top = runtime.owned_top_row,
        .footer = .{ .natural_rows = 2, .min_rows = 2, .max_rows = 2 },
        .transcript = source.preview,
    });
    try std.testing.expect(!solved.transcript_area.isEmpty());
}

test "hidden context notices do not change compact footer or activity tail policy" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "visible response");
    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "context",
        .tone = .warning,
        .body = "hidden trailing context",
        .visibility = .full_only,
    });

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "hidden trailing context") == null);
    try std.testing.expectEqual(
        @as(?transcript_blocks.TranscriptBlockKind, .assistant_turn),
        source.preview.tail_kind,
    );
    try std.testing.expectEqual(@as(u16, 1), source.preview.footer_boundary_gap_rows);
    try std.testing.expectEqual(@as(u16, 1), runtime.transientAssistantGapRows());
    try std.testing.expect(transcript_blocks.footerBoundaryGapRowsForTail(transcript_blocks.compactTailVisibleBlockKindForProjection(runtime.notebook.entries.items, null, &.{})) != 0);

    var only_context = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 12, 8),
        .owned_top_row = 1,
    };
    defer only_context.deinit(alloc);
    _ = try only_context.appendSemanticNotice(alloc, .{
        .topic = "context",
        .tone = .warning,
        .body = "only hidden context",
        .visibility = .full_only,
    });
    var empty_source = try only_context.prepareTranscriptSource(alloc, null);
    defer empty_source.deinit(alloc);
    try std.testing.expectEqualStrings("", empty_source.bytes);
    try std.testing.expectEqual(@as(?transcript_blocks.TranscriptBlockKind, null), empty_source.preview.tail_kind);
    try std.testing.expectEqual(@as(u16, 0), empty_source.preview.footer_boundary_gap_rows);
    try std.testing.expectEqual(@as(u16, 0), only_context.transientAssistantGapRows());
    try std.testing.expectEqual(@as(u16, 0), transcript_blocks.footerBoundaryGapRowsForTail(transcript_blocks.compactTailVisibleBlockKindForProjection(only_context.notebook.entries.items, null, &.{})));
}

test "recorded projection ignores a poisoned cache without rebuilding it" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "recorded first\n",
        .subagent_status,
    );
    const tracked_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "recorded tracked\n",
        .subagent_status,
    );
    runtime.notebook.transcript.clearRetainingCapacity();
    try runtime.notebook.transcript.appendSlice(alloc, "poisoned cache\n");
    runtime.notebook.transcript_cache_origin_untrimmed = false;

    const preview = try previewTranscriptFlowForTest(&runtime, alloc);
    try std.testing.expectEqual(@as(u16, 2), preview.natural_visual_rows);

    var source = try runtime.prepareTranscriptSource(alloc, tracked_id);
    defer source.deinit(alloc);
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &source,
        .{ .top = 1, .bottom = 4 },
    );
    defer prepared.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, prepared.bytes, "recorded first") != null);
    try std.testing.expect(std.mem.find(u8, prepared.bytes, "recorded tracked") != null);
    try std.testing.expect(std.mem.find(u8, prepared.bytes, "poisoned cache") == null);

    var shadow = try vt_emulator.Grid.init(
        alloc,
        runtime.layout.cols,
        runtime.layout.rows,
    );
    defer shadow.deinit();
    const plan = testPaintPlan(&runtime, prepared.selection);
    var surface = try render_engine.frame_surface.FrameSurface.initFromShadow(
        alloc,
        plan,
        shadow,
    );
    defer surface.deinit();
    try runtime.paintPreparedTranscriptIntoSurface(
        alloc,
        &surface,
        &prepared,
    );
    var target = try surface.copyToTargetGrid(alloc);
    defer target.deinit();
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    try target.rowTextTrimmed(1, &row_text);
    try std.testing.expectEqualStrings("recorded first", row_text.items);
    row_text.clearRetainingCapacity();
    try target.rowTextTrimmed(2, &row_text);
    try std.testing.expectEqualStrings("recorded tracked", row_text.items);

    try std.testing.expectEqualStrings("poisoned cache\n", runtime.notebook.transcript.items);
}

test "cache-only paint excludes record false transient bytes" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 10, 6),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.notebook.transcript.appendSlice(alloc, "cache only\n");

    var metrics: Metrics = .{};
    try runtime.writeTranscript(alloc, &metrics, "transient only\n", false);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.entries.items.len);
    try std.testing.expectEqualStrings("cache only\n", runtime.notebook.transcript.items);

    const preview = try previewTranscriptFlowForTest(&runtime, alloc);
    try std.testing.expectEqual(@as(u16, 1), preview.natural_visual_rows);
    var prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer prepared_source.deinit(alloc);
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &prepared_source,
        .{ .top = 1, .bottom = 3 },
    );
    defer prepared.deinit(alloc);
    try std.testing.expectEqualStrings("cache only\n", prepared.bytes);
}

test "zero-column preparation uses cache fallback even when entries exist" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 10, 6),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "recorded source\n",
        .subagent_status,
    );
    runtime.notebook.transcript.clearRetainingCapacity();
    try runtime.notebook.transcript.appendSlice(alloc, "bootstrap cache\n");
    runtime.layout.cols = 0;

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqualStrings("bootstrap cache\n", source.bytes);
}

test "append-only source remains compatible while tail replacement invalidates anchor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    var metrics: Metrics = .{};
    try runtime.writeTranscript(alloc, &metrics, "stable", true);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        runtime.notebook.transcript.items,
        testSelection(0),
        0,
        1,
        7,
        19,
    );

    try runtime.writeTranscript(alloc, &metrics, " append", true);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
    try std.testing.expect(runtime.stableTranscriptProjectionForFlow(runtime.notebook.transcript.items) != null);

    const tail_id = runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].id();
    try std.testing.expect(try runtime.updateRawBytesEntry(
        alloc,
        tail_id,
        " append extended",
    ));
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.invalid,
        runtime.transcriptCommitDiagnostic().state,
    );
}

test "prepared wrapped line delta creates visual-row inline scroll rows" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 10,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
        },
        .viewport_top_row = 1,
        .owned_top_row = 1,
        .cursor_row = 4,
        .cursor_col = 1,
        .has_painted_transcript = true,
        .has_committed_frame = true,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        "abcdefghijklmnopqrstuvwxyz\nshort\nend",
        testSelection(0),
        0,
        4,
        1,
        11,
    );

    var metrics: Metrics = .{};
    var prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer prepared_source.deinit(alloc);
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &prepared_source,
        .{ .top = 1, .bottom = 2 },
    );
    defer prepared.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), prepared.selection.start_line);
    try std.testing.expectEqual(@as(u16, 3), prepared.sourceVisualRows()[0]);

    const planned = runtime.planTranscriptScrollForFrame(&prepared, false, false).planned_rows;

    try std.testing.expectEqual(@as(u16, 3), planned);
}

test "prepareTranscriptSurfacePaintForArea keeps rows inside solved transcript rect" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 40,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
        },
        .viewport_top_row = 1,
        .owned_top_row = 1,
        .cursor_row = 8,
        .cursor_col = 1,
        .has_painted_transcript = true,
        .last_paint_bottom_reserved_rows = 3,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try runtime.notebook.transcript.appendSlice(alloc, "line 1\nline 2\nline 3\nline 4\nline 5\nline 6\n");

    var metrics: Metrics = .{};
    var prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer prepared_source.deinit(alloc);
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &prepared_source,
        .{ .top = 3, .bottom = 5 },
    );
    defer prepared.deinit(alloc);

    try std.testing.expect(prepared.selection.top_row >= 3);
    try std.testing.expect(prepared.selection.bottom_row <= 5);
    try std.testing.expect(prepared.selection.last_visible_row <= 5);
    try std.testing.expectEqual(@as(u16, 3), runtime.last_paint_bottom_reserved_rows);
}

test "prepared transcript source can omit one active entry without changing durable entries" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 40,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
        },
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "before\n", .subagent_status);
    const active_id = try runtime.appendRawTranscriptEntryClassified(alloc, "running\n", .subagent_status);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "after\n", .subagent_status);

    var active = try @import("source_preparation.zig").prepareTranscriptSourceInterruptible(&runtime, alloc, null, null, active_id, null);
    defer active.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, active.bytes, "running") == null);
    try std.testing.expect(std.mem.find(u8, active.bytes, "before") != null);
    try std.testing.expect(std.mem.find(u8, active.bytes, "after") != null);
    try std.testing.expect(!active.cache_origin_untrimmed);

    var terminal = try runtime.prepareTranscriptSource(alloc, null);
    defer terminal.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, terminal.bytes, "running") != null);
    try std.testing.expect(terminal.cache_origin_untrimmed);
}

test "prepareTranscriptSurfacePaintForArea does not update committed inline scroll baseline" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 40,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
        },
        .viewport_top_row = 4,
        .owned_top_row = 4,
        .cursor_row = 8,
        .cursor_col = 1,
        .has_painted_transcript = true,
        .has_committed_frame = true,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        "line 1\nline 2\nline 3\nline 4\nline 5\nline 6\n",
        testSelection(1),
        1,
        8,
        1,
        12,
    );
    const commit_before = runtime.transcriptCommitDiagnostic();

    var metrics: Metrics = .{};
    var prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer prepared_source.deinit(alloc);
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &prepared_source,
        .{ .top = 1, .bottom = 3 },
    );
    defer prepared.deinit(alloc);

    try std.testing.expectEqualDeep(commit_before, runtime.transcriptCommitDiagnostic());
    try std.testing.expectEqual(@as(u16, 4), runtime.owned_top_row);
    try std.testing.expectEqual(@as(u16, 4), runtime.viewport_top_row);
}

test "record false command output remains transient" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 12, 8) };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};

    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        commandOutputTestStyles(),
        .stdout,
        "transient\n",
        false,
    );
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqualStrings("transient", runtime.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.transcript.items.len);

    try runtime.flushCommandOutputSummary(
        alloc,
        &metrics,
        commandOutputTestStyles(),
        false,
    );
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expect(runtime.notebook.command_output_display.open_command_block == null);
}

test "command output consolidation preserves committed prompt scrollback anchor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const prompt = try alloc.dupe(u8, "give me a table of my system information");
    _ = try transcript_store.appendUserTurnOwnedForTest(&runtime, alloc, .{
        .text = prompt,
        .images = &.{},
    });

    var live_entry_ids: [18]u32 = undefined;
    for (0..18) |index| {
        var line: [48]u8 = undefined;
        const text = try std.mem.print(&line, "SYSTEM OUTPUT {d:0>2}\\n", .{index + 1});
        const bytes = try alloc.dupe(u8, text);
        live_entry_ids[index] = try runtime.appendRawBytesEntryClassified(
            alloc,
            bytes,
            .unknown_raw,
        );
    }

    const first_assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&runtime, alloc);
    const first_assistant = transcript_store.lookupAssistantSegments(&runtime, first_assistant_id) orelse
        return error.TestExpectedAssistantSegments;
    for (0..24) |index| {
        var line: [48]u8 = undefined;
        const text = try std.mem.print(&line, "assistant table row {d}\n", .{index + 1});
        try first_assistant.text.appendSlice(alloc, text);
    }
    // The assistant content above is complete; report producer closure so
    // the finality floor does not hold the tail.
    runtime.notebook.transcript_release = runtime.notebook.transcript_release.with_assistant_tail_writable(false);

    var live_source = try runtime.prepareTranscriptSource(alloc, null);
    defer live_source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, live_source.bytes, "give me a table") != null);
    try std.testing.expect(std.mem.find(u8, live_source.bytes, "SYSTEM OUTPUT 01") != null);
    try std.testing.expect(std.mem.find(u8, live_source.bytes, "assistant table row 24") != null);
    var live_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &live_source,
    );
    defer live_prepared.deinit(alloc);
    try commitPreparedForTest(&runtime, alloc, &live_source, &live_prepared);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );

    try removeRawEntriesForTest(&runtime, alloc, &live_entry_ids);
    const compact_bytes = try alloc.dupe(
        u8,
        "SYSTEM OUTPUT 01\n... 16 command lines folded\nSYSTEM OUTPUT 18\n",
    );
    _ = try runtime.appendRawBytesEntryClassified(
        alloc,
        compact_bytes,
        .unknown_raw,
    );
    try runtime.rebuildTranscriptCacheAfterStructuredRewrite(
        alloc,
        "command output consolidation",
    );
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );

    var metrics = Metrics{};
    try runtime.writeTranscriptClassified(
        alloc,
        &metrics,
        "permission accepted\n",
        true,
        .subagent_status,
    );
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );

    const second_assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&runtime, alloc);
    const second_assistant = transcript_store.lookupAssistantSegments(&runtime, second_assistant_id) orelse
        return error.TestExpectedAssistantSegments;
    for (0..60) |index| {
        var line: [40]u8 = undefined;
        const text = try std.mem.print(&line, "follow-up table row {d}\n", .{index + 1});
        try second_assistant.text.appendSlice(alloc, text);
    }

    var compact_source = try runtime.prepareTranscriptSource(alloc, null);
    defer compact_source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, compact_source.bytes, "give me a table") != null);
    try std.testing.expect(std.mem.find(u8, compact_source.bytes, "follow-up table row 60") != null);
    var compact_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &compact_source,
    );
    defer compact_prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&compact_prepared, false, false);
    try std.testing.expect(facts.target_visual_offset > facts.source_visual_offset);
    // The intervening recorded write rebases the committed prompt/assistant
    // prefix before the new table is admitted, so release can start here.
    try std.testing.expect(facts.source_compatible);
    try std.testing.expect(!facts.recovery_rebase);
    try std.testing.expect(facts.semantic_rows > 0);
    try std.testing.expect(facts.planned_rows > 0);
    try std.testing.expect(std.mem.startsWith(u8, compact_source.bytes, runtime.transcript_commit_state.stable.flow));
    try std.testing.expect(std.mem.find(u8, runtime.transcript_commit_state.stable.flow, "give me a table") != null);
    try std.testing.expect(std.mem.find(u8, runtime.transcript_commit_state.stable.flow, "follow-up table row") == null);
    const history_before_release = runtime.transcriptCommitDiagnostic().history_visual_offset;
    try commitPreparedForTest(&runtime, alloc, &compact_source, &compact_prepared);
    try std.testing.expect(runtime.transcriptCommitDiagnostic().history_visual_offset > history_before_release);
    try std.testing.expect(runtime.transcriptCommitDiagnostic().history_visual_offset - history_before_release <= facts.semantic_rows);

    // This fixture settles in that release; a repeated frame must be quiet.
    var settle_source = try runtime.prepareTranscriptSource(alloc, null);
    defer settle_source.deinit(alloc);
    var settle_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &settle_source,
    );
    defer settle_prepared.deinit(alloc);
    const settle_facts = runtime.planTranscriptScrollForFrame(&settle_prepared, false, false);
    try std.testing.expect(settle_facts.source_compatible);
    try std.testing.expectEqual(@as(u32, 0), settle_facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), settle_facts.planned_rows);
    const settled_history = runtime.transcriptCommitDiagnostic().history_visual_offset;
    try commitPreparedForTest(&runtime, alloc, &settle_source, &settle_prepared);
    try std.testing.expectEqual(settled_history, runtime.transcriptCommitDiagnostic().history_visual_offset);
    try std.testing.expectEqual(runtime.transcript_commit_state.stable.visual_offset, settled_history);
}

fn removeRawEntriesForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    ids: []const u32,
) !void {
    for (ids) |id| {
        var index: usize = 0;
        while (index < runtime.notebook.entries.items.len) : (index += 1) {
            const entry = runtime.notebook.entries.items[index];
            if (entry == .raw_bytes and entry.raw_bytes.id == id) {
                var removed = runtime.notebook.entries.orderedRemove(index);
                removed.deinit(alloc);
                break;
            }
        } else return error.TestExpectedRawEntry;
    }
}

test "command output stores terminal-safe text for live consolidated and full transcript views" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();
    const raw = "\x1b[2JCSI_CLEAR_TOKEN\x1b[31mCSI_SGR_TOKEN\x1b[0m\r\x08\x07\x7f\n";
    const safe = "\\x08\\x07\\x7f";

    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, raw, true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stderr, "unterminated-final", true);

    try std.testing.expectEqualStrings(safe, runtime.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqualStrings("unterminated-final", runtime.notebook.command_output_blocks.items[0].lines.items[1].text);

    // Compact view never renders command_output; verify stored raw entry bytes stay terminal-safe.
    const live_compact = try renderEntriesToBytes(alloc, runtime.notebook.entries.items, 80);
    defer alloc.free(live_compact);
    try std.testing.expectEqualStrings("", live_compact);
    var live_raw: std.ArrayList(u8) = .empty;
    defer live_raw.deinit(alloc);
    for (runtime.notebook.entries.items) |entry| {
        if (entry == .raw_bytes) try live_raw.appendSlice(alloc, entry.raw_bytes.bytes);
    }
    try std.testing.expect(std.mem.find(u8, live_raw.items, safe) != null);
    try std.testing.expect(std.mem.find(u8, live_raw.items, "\x1b[2JCSI_CLEAR_TOKEN") == null);

    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);
    const consolidated_compact = try renderEntriesToBytes(alloc, runtime.notebook.entries.items, 80);
    defer alloc.free(consolidated_compact);
    try std.testing.expectEqualStrings("", consolidated_compact);
    var consolidated_raw: std.ArrayList(u8) = .empty;
    defer consolidated_raw.deinit(alloc);
    for (runtime.notebook.entries.items) |entry| {
        if (entry == .raw_bytes) try consolidated_raw.appendSlice(alloc, entry.raw_bytes.bytes);
    }
    try std.testing.expect(std.mem.find(u8, consolidated_raw.items, safe) != null);
    try std.testing.expect(std.mem.find(u8, consolidated_raw.items, "\x1b[2JCSI_CLEAR_TOKEN") == null);

    runtime.has_committed_frame = true;
    runtime.owned_top_row = 5;
    try std.testing.expect(runtime.setTranscriptPresentationDepth(.full));
    var projection = try full_transcript_screen.buildProjectionWithDiffResolverAndTailInterruptible(alloc, runtime.notebook.entries.items, runtime.notebook.tool_details.items, runtime.notebook.command_output_blocks.items, runtime.command_output_render.styles, runtime.layout.cols, runtime.fullTranscriptAnchorEntryId(), null, .{}, null);
    defer projection.deinit(alloc);
    const source_bytes = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, runtime.layout.cols, 16, 0, std.math.maxInt(usize), null);
    var source = try runtime.prepareFullTranscriptViewportSource(alloc, source_bytes);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, safe) != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "\x1b[2JCSI_CLEAR_TOKEN") == null);
}

test "command output keeps capped and folded transcript behavior" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();

    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "line-one\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stderr, "line-two\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "line-three\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "line-four\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "line-five\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "line-six\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "line-seven\n", true);
    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 7), runtime.notebook.command_output_blocks.items[0].lines.items.len);
    try std.testing.expectEqualStrings("line-one", runtime.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqualStrings("line-seven", runtime.notebook.command_output_blocks.items[0].lines.items[6].text);
}

test "command output state keeps one authoritative folded hint" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    const styles = commandOutputTestStyles();

    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "fast-1\nfast-2\nfast-3\nfast-4\nfast-5\nfast-6\n",
        true,
    );
    const old_hint_entry_id = runtime.notebook.command_output_blocks.items[0].lines.items[5].entry_id.?;
    try expectRawEntryBytes(
        &runtime,
        old_hint_entry_id,
        "│ … 1 line more (ctrl+o to view)",
    );

    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "fast-7\nfast-8\n",
        true,
    );
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 8), block.total_lines);
    try std.testing.expectEqual(@as(usize, 8), block.lines.items.len);
    const newest_entry_id = block.lines.items[7].entry_id.?;
    try expectRawEntryBytes(
        &runtime,
        old_hint_entry_id,
        "│ … 1 line more (ctrl+o to view)",
    );
    try expectRawEntryBytes(&runtime, newest_entry_id, "");

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), source.bytes.len);
}

test "command output consolidation replaces live row before following transcript rows" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "before\n", .subagent_status);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "middle\n", true);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "after\n", .subagent_status);

    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);

    const before_pos = std.mem.find(u8, source.bytes, "before") orelse
        return error.MissingBeforeRow;
    const after_pos = std.mem.find(u8, source.bytes, "after") orelse
        return error.MissingAfterRow;

    try std.testing.expect(before_pos < after_pos);
    try std.testing.expect(std.mem.find(u8, source.bytes, "middle") == null);
    try std.testing.expectEqualStrings("middle", runtime.notebook.command_output_blocks.items[0].lines.items[0].text);
}

test "command output consolidation preserves rows between noncontiguous live rows" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "before\n", .subagent_status);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "command-one\n", true);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "intervening\n", .subagent_status);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "command-two\n", true);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "after\n", .subagent_status);

    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);

    const before_pos = std.mem.find(u8, source.bytes, "before") orelse
        return error.MissingBeforeRow;
    const intervening_pos = std.mem.find(u8, source.bytes, "intervening") orelse
        return error.MissingInterveningRow;
    const after_pos = std.mem.find(u8, source.bytes, "after") orelse
        return error.MissingAfterRow;

    try std.testing.expect(before_pos < intervening_pos);
    try std.testing.expect(intervening_pos < after_pos);
    try std.testing.expect(std.mem.find(u8, source.bytes, "command-one") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "command-two") == null);
    try std.testing.expectEqualStrings("command-one", runtime.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqualStrings("command-two", runtime.notebook.command_output_blocks.items[0].lines.items[1].text);
}

test "command output folding preserves rows between noncontiguous live rows" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "before\n", .subagent_status);
    for (0..5) |index| {
        var line: [32]u8 = undefined;
        const text = try std.mem.print(&line, "command-visible-{d}\n", .{index + 1});
        try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, text, true);
    }
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "intervening\n", .subagent_status);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "command-two\n", true);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "after\n", .subagent_status);

    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);

    const before_pos = std.mem.find(u8, source.bytes, "before") orelse
        return error.MissingBeforeRow;
    const intervening_pos = std.mem.find(u8, source.bytes, "intervening") orelse
        return error.MissingInterveningRow;
    const after_pos = std.mem.find(u8, source.bytes, "after") orelse
        return error.MissingAfterRow;

    try std.testing.expect(before_pos < intervening_pos);
    try std.testing.expect(intervening_pos < after_pos);
    try std.testing.expect(std.mem.find(u8, source.bytes, "command-visible-1") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "ctrl+o to view") == null);
    try std.testing.expectEqual(@as(usize, 6), runtime.notebook.command_output_blocks.items[0].lines.items.len);
}

test "partial command records remain durable across an intervening notice" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);
    runtime.layout.cols = 16;

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();
    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "first record wraps across many physical rows and remains intentionally long",
        true,
    );
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "intervening-notice\n", .subagent_status);
    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "\nlater-hidden-record\n",
        true,
    );

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    const notice_pos = std.mem.find(u8, source.bytes, "intervening-notice") orelse
        return error.MissingInterveningRow;
    try std.testing.expect(notice_pos < source.bytes.len);
    try std.testing.expect(std.mem.find(u8, source.bytes, "first record") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "later-hidden-record") == null);
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.command_output_blocks.items[0].lines.items.len);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.command_output_blocks.items[0].lines.items[0].text, "first record") != null);
    try std.testing.expectEqualStrings("later-hidden-record", runtime.notebook.command_output_blocks.items[0].lines.items[1].text);
}

test "command output detail retargets when first split source row is pruned" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();
    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 3, .call_id = "split-prune" };

    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = lifecycle_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf split\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, lifecycle_id, .stdout, "command-one\n", true);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "intervening\n", .subagent_status);
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, lifecycle_id, .stdout, "command-two\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, lifecycle_id, true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = lifecycle_id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf split" },
    } });

    const status_entry_id = runtime.toolActivityRecord(lifecycle_id).?.entry_id;
    const first_source_id = runtime.notebook.command_output_blocks.items[0].source_entry_ids.items[0];
    const second_source_id = runtime.notebook.command_output_blocks.items[0].source_entry_ids.items[1];
    try std.testing.expectEqual(first_source_id, runtime.toolDetailForEntry(status_entry_id).?.command_output_entry_id.?);

    for (runtime.notebook.entries.items, 0..) |entry, entry_index| {
        if (entry.id() != first_source_id) continue;
        var removed = runtime.notebook.entries.orderedRemove(entry_index);
        removed.deinit(alloc);
        break;
    }

    try runtime.pruneOrphanedCommandState(alloc);

    try std.testing.expectEqual(second_source_id, runtime.notebook.command_output_blocks.items[0].entry_id.?);
    try std.testing.expectEqual(second_source_id, runtime.toolDetailForEntry(status_entry_id).?.command_output_entry_id.?);
    try std.testing.expectEqual(status_entry_id, runtime.detailEntryIdForCommandOutputSource(second_source_id).?);
}

test "command output retains records within the compact storage limit" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();

    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "retained-one\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stderr, "retained-two\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "retained-three\n", true);
    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

    try std.testing.expectEqual(@as(usize, 3), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(@as(usize, 3), runtime.notebook.command_output_blocks.items[0].lines.items.len);
    try std.testing.expectEqualStrings("retained-one", runtime.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqualStrings("retained-two", runtime.notebook.command_output_blocks.items[0].lines.items[1].text);
    try std.testing.expectEqualStrings("retained-three", runtime.notebook.command_output_blocks.items[0].lines.items[2].text);
}

test "command output entries are classified" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();

    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "line one\n", true);
    try std.testing.expect(runtime.notebook.entries.items.len > 0);
    try std.testing.expectEqual(RawEntryClass.command_output, runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].raw_bytes.class);

    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

    try std.testing.expect(runtime.notebook.entries.items.len > 0);
    try std.testing.expectEqual(RawEntryClass.command_output, runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].raw_bytes.class);
}

test "pre-flush live command output chunks match consolidated row geometry" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputAnsiTestStyles();

    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "one\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stderr, "two\n", true);

    var live: std.ArrayList(u8) = .empty;
    defer live.deinit(alloc);
    for (runtime.notebook.entries.items) |entry| {
        if (entry == .raw_bytes) try live.appendSlice(alloc, entry.raw_bytes.bytes);
    }

    try std.testing.expect(std.mem.find(u8, live.items, "\x1b[2m│ one\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, live.items, "\x1b[2m│ two\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, live.items, "\x1b[31m") == null);

    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);
    var consolidated: std.ArrayList(u8) = .empty;
    defer consolidated.deinit(alloc);
    for (runtime.notebook.entries.items) |entry| {
        if (entry == .raw_bytes) try consolidated.appendSlice(alloc, entry.raw_bytes.bytes);
    }

    try std.testing.expectEqualStrings(live.items, consolidated.items);
}

test "concurrent command output lifecycles remain isolated" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();
    const active_id = types.ToolLifecycleId{ .turn_id = 7, .call_id = "active-command" };
    const foreign_id = types.ToolLifecycleId{ .turn_id = 7, .call_id = "foreign-command" };

    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, active_id, .stdout, "active-one\n", true);
    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        foreign_id,
        .stderr,
        "foreign\n",
        true,
    );
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, foreign_id, true);

    try std.testing.expect(runtime.notebook.command_output_display.open_command_block == null);
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items[0].lines.items.len);
    try std.testing.expectEqualStrings("active-one", runtime.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items[1].lines.items.len);
    try std.testing.expectEqualStrings("foreign", runtime.notebook.command_output_blocks.items[1].lines.items[0].text);

    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, active_id, .stderr, "active-two\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, active_id, true);

    try std.testing.expect(runtime.notebook.command_output_display.open_command_block == null);
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.command_output_blocks.items[0].lines.items.len);
    try std.testing.expectEqual(command_output_content.Stream.stdout, runtime.notebook.command_output_blocks.items[0].lines.items[0].stream);
    try std.testing.expectEqual(command_output_content.Stream.stderr, runtime.notebook.command_output_blocks.items[0].lines.items[1].stream);
    try std.testing.expectEqualStrings("active-one", runtime.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqualStrings("active-two", runtime.notebook.command_output_blocks.items[0].lines.items[1].text);
    try std.testing.expectEqualStrings("foreign", runtime.notebook.command_output_blocks.items[1].lines.items[0].text);
}

test "command output display caps at five physical rows" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
        },
    };
    defer runtime.deinit(std.testing.allocator);

    var metrics = Metrics{};
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
    };

    var line_index: usize = 0;
    while (line_index < 26) : (line_index += 1) {
        const line = try std.testing.allocator.print("line-{d}\n", .{line_index});
        defer std.testing.allocator.free(line);
        try runtime.writeCommandOutputChunk(std.testing.allocator, &metrics, styles, .stdout, line, true);
    }
    try runtime.flushCommandOutputSummary(std.testing.allocator, &metrics, styles, true);

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 26), runtime.notebook.command_output_blocks.items[0].lines.items.len);
    var projection = try command_output_runtime.renderCompactCommandOutputWithProcessPresentation(
        std.testing.allocator,
        runtime.notebook.command_output_blocks.items[0],
        .{ .styles = styles },
        80,
        null,
    );
    defer projection.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, projection.bytes.items, "│ line-"));
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, "│ line-4") != null);
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, "│ line-5") == null);
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, "│ … 21 lines more (ctrl+o to view)") != null);
}

test "hidden command output becomes count-only at the hard cap" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = testing_allocator.no_resize;
    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{ .rows = 24, .cols = 80, .content_bottom = 21, .divider_top_row = 22, .input_row = 23 },
        .notebook = .{ .max_transcript_bytes = 512 },
    };
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();
    const retained_lines = [_][]const u8{
        "line-00\n",
        "line-01\n",
        "line-02\n",
        "line-03\n",
        "line-04\n",
        "line-05\n",
    };
    for (retained_lines, 0..) |line, index| {
        const stream: command_output_content.Stream = if (index % 2 == 0) .stdout else .stderr;
        try runtime.writeCommandOutputChunk(alloc, &metrics, styles, stream, line, true);
    }

    runtime.notebook.command_output_block_cap = command_output_runtime.commandOutputBlockRetainedBytes(runtime.notebook.command_output_blocks.items[0]);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "line-06\n", true);

    try std.testing.expectEqual(@as(usize, 6), runtime.notebook.command_output_blocks.items[0].lines.items.len);
    try std.testing.expectEqualStrings("line-00", runtime.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.command_output_blocks.items[0].lines.items[5].text, "line-06") == null);
    try std.testing.expect(command_output_runtime.commandOutputBlockRetainedBytes(runtime.notebook.command_output_blocks.items[0]) <= runtime.notebook.command_output_block_cap);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try runtime.writeCommandOutputChunk(
        failing.allocator(),
        &metrics,
        styles,
        .stderr,
        "line-07\n",
        true,
    );
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);

    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 8), block.total_lines);
    const expected_summary = try alloc.print(
        "│ … {d} lines more (ctrl+o to view)",
        .{block.total_lines - @min(@as(usize, 5), block.lines.items.len)},
    );
    defer alloc.free(expected_summary);
    var projection = try command_output_runtime.renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block,
        .{ .styles = styles },
        80,
        null,
    );
    defer projection.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, expected_summary) != null);
    var retained_text_bytes: usize = 0;
    for (block.lines.items) |line| retained_text_bytes += line.text.len;
    try std.testing.expectEqual(retained_text_bytes, block.retained_text_bytes);

    _ = try runtime.streamAssistantChunk(alloc, &metrics, "assistant after cap");
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "assistant after cap") != null);
}

test "command output becomes count-only at the hard cap" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = testing_allocator.no_resize;
    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{ .rows = 24, .cols = 80, .content_bottom = 21, .divider_top_row = 22, .input_row = 23 },
        .notebook = .{ .max_transcript_bytes = 512 },
    };
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "line-00\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stderr, "line-01\n", true);

    runtime.notebook.command_output_block_cap = command_output_runtime.commandOutputBlockRetainedBytes(runtime.notebook.command_output_blocks.items[0]);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "line-02\n", true);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try runtime.writeCommandOutputChunk(
        failing.allocator(),
        &metrics,
        styles,
        .stderr,
        "line-03\n",
        true,
    );

    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 4), block.total_lines);
    try std.testing.expect(block.lines.items.len < block.total_lines);
    try std.testing.expect(command_output_runtime.commandOutputBlockRetainedBytes(block) <= runtime.notebook.command_output_block_cap);
}

test "blank hidden command output becomes count-only at the hard cap" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = testing_allocator.no_resize;
    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{ .rows = 24, .cols = 80, .content_bottom = 21, .divider_top_row = 22, .input_row = 23 },
        .notebook = .{ .max_transcript_bytes = 256, .command_output_block_cap = 64 },
    };
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles = commandOutputTestStyles();
    for (0..8) |_| {
        try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "\n", true);
    }

    const block = &runtime.notebook.command_output_blocks.items[0];
    try std.testing.expect(block.lines.items.len < block.total_lines);
    try std.testing.expectEqual(@as(usize, 8), block.total_lines);
    try std.testing.expectEqual(@as(usize, 0), block.retained_text_bytes);
    try std.testing.expect(command_output_runtime.commandOutputBlockRetainedBytes(block.*) <= runtime.notebook.command_output_block_cap);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try runtime.writeCommandOutputChunk(
        failing.allocator(),
        &metrics,
        styles,
        .stderr,
        "\n",
        true,
    );
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expectEqual(@as(usize, 9), block.total_lines);
}

test "clearTranscript frees entries and command output blocks" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{ .rows = 24, .cols = 80, .content_bottom = 21, .divider_top_row = 22, .input_row = 23 },
        .notebook = .{ .max_transcript_bytes = 128 },
    };
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
    };

    try runtime.writeTranscript(alloc, &metrics, "first-entry-to-prune\n", true);
    try runtime.writeTranscript(alloc, &metrics, "second-entry-to-keep\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "hidden-command-line\n", true);
    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

    runtime.flow_unwritten = true;
    runtime.clearTranscript(alloc);

    // Every entry is gone: the notebook holds a fresh flow, and the terminal
    // holds none of its rows.
    try std.testing.expect(runtime.flow_unwritten);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 0), transcript_store.retainedStructuredBytes(&runtime));

    const after = try alloc.dupe(u8, "after-clear\n");
    const id = try transcript_store.appendRawBytesEntry(&runtime, alloc, after);
    try std.testing.expect(id > 0);
}

test "recomputeCursorFromTranscript respects resized width" {
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 6,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        },
    };
    defer runtime.deinit(std.testing.allocator);

    try runtime.notebook.transcript.appendSlice(std.testing.allocator, "hello world\nabc");
    runtime.cursor_row = 99;
    runtime.cursor_col = 99;

    runtime.recomputeCursorFromTranscript();

    try std.testing.expectEqual(@as(u16, 3), runtime.cursor_row);
    try std.testing.expectEqual(@as(u16, 4), runtime.cursor_col);
}

test "recomputeCursorFromTranscript skips ANSI in styled rows" {
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        },
    };
    defer runtime.deinit(std.testing.allocator);

    const bar_row = "\x1b[48;5;235m\x1b[39m❯ hello\x1b[0m";
    try runtime.notebook.transcript.appendSlice(std.testing.allocator, bar_row);

    runtime.cursor_row = 99;
    runtime.cursor_col = 99;
    runtime.recomputeCursorFromTranscript();

    try std.testing.expectEqual(@as(u16, 8), runtime.cursor_col);
}

test "resize reservation never moves viewport above launch-owned row" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{
            .rows = 46,
            .cols = 131,
            .content_bottom = 42,
            .divider_top_row = 43,
            .input_row = 44,
        },
    };
    defer runtime.deinit(std.testing.allocator);

    var metrics = Metrics{};
    try runtime.initViewportWithReservedRows(&metrics, 45, 11);

    try std.testing.expectEqual(@as(u16, 32), runtime.viewport_top_row);

    runtime.layout = .{
        .rows = 44,
        .cols = 132,
        .content_bottom = 40,
        .divider_top_row = 41,
        .input_row = 42,
    };
    runtime.reserveVisibleViewportRows(11);

    try std.testing.expectEqual(@as(u16, 32), runtime.viewport_top_row);
}

test "clearTranscript preserves launch-owned row" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
        },
    };
    defer runtime.deinit(std.testing.allocator);

    var metrics = Metrics{};
    try runtime.initViewport(&metrics, 7);
    try runtime.writeTranscript(std.testing.allocator, &metrics, "hello\n", true);

    runtime.clearTranscript(std.testing.allocator);

    try std.testing.expectEqual(@as(u16, 7), runtime.owned_top_row);
    try std.testing.expectEqual(@as(u16, 7), runtime.viewport_top_row);
    try std.testing.expectEqual(@as(u16, 7), runtime.cursor_row);
}

test "writeTranscript overflow defers terminal scroll to frame selection delta" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{
            .rows = 10,
            .cols = 80,
            .content_bottom = 7,
            .divider_top_row = 8,
            .input_row = 9,
        },
    };
    defer runtime.deinit(std.testing.allocator);

    var metrics = Metrics{};
    try runtime.initViewport(&metrics, 5);
    runtime.has_painted_transcript = true;
    try std.testing.expectEqual(@as(u16, 5), runtime.viewport_top_row);

    try runtime.writeTranscript(std.testing.allocator, &metrics, "a\nb\nc\nd\ne\nf\ng\nh\n", true);
    try std.testing.expectEqual(@as(u16, 5), runtime.viewport_top_row);
    try std.testing.expectEqual(@as(u16, 5), runtime.owned_top_row);
    try std.testing.expectEqual(@as(u16, 7), runtime.cursor_row);
}

test "appendRawBytesEntry stamps monotonic ids from 1" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const a = try alloc.dupe(u8, "first");
    const id_a = try transcript_store.appendRawBytesEntry(&runtime, alloc, a);
    const b = try alloc.dupe(u8, "second");
    const id_b = try transcript_store.appendRawBytesEntry(&runtime, alloc, b);

    try std.testing.expectEqual(@as(u32, 1), id_a);
    try std.testing.expectEqual(@as(u32, 2), id_b);
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(@as(u32, 1), runtime.notebook.entries.items[0].id());
    try std.testing.expectEqualStrings("first", runtime.notebook.entries.items[0].raw_bytes.bytes);
}

test "append helpers cover all three variants with unique ids" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const raw = try alloc.dupe(u8, "banner");
    const raw_id = try transcript_store.appendRawBytesEntry(&runtime, alloc, raw);

    const prompt = try alloc.dupe(u8, "hello");
    const user_id = try transcript_store.appendUserTurnOwnedForTest(&runtime, alloc, .{ .text = prompt, .images = &.{} });

    const assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&runtime, alloc);
    const segs = transcript_store.lookupAssistantSegments(&runtime, assistant_id) orelse unreachable;
    try segs.text.appendSlice(alloc, "streaming");

    try std.testing.expectEqual(@as(u32, 1), raw_id);
    try std.testing.expectEqual(@as(u32, 2), user_id);
    try std.testing.expectEqual(@as(u32, 3), assistant_id);
    try std.testing.expectEqualStrings("streaming", runtime.notebook.entries.items[2].assistant_turn.segments.text.items);
}

test "appendRawTranscriptEntryClassified stores raw entry class" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const entry_id = try runtime.appendRawTranscriptEntryClassified(alloc, "running tests\n", .tool_status);

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expect(runtime.notebook.entries.items[0] == .raw_bytes);
    try std.testing.expectEqual(entry_id, runtime.notebook.entries.items[0].raw_bytes.id);
    try std.testing.expectEqual(RawEntryClass.tool_status, runtime.notebook.entries.items[0].raw_bytes.class);
    try std.testing.expectEqual(RawEntryClass.tool_status, rawEntryClassForTest(&runtime, entry_id).?);
}

test "updateRawBytesEntry preserves raw entry class" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const entry_id = try runtime.appendRawTranscriptEntryClassified(alloc, "running\n", .tool_status);
    try std.testing.expect(try runtime.updateRawBytesEntry(alloc, entry_id, "done\n"));

    try std.testing.expectEqual(RawEntryClass.tool_status, rawEntryClassForTest(&runtime, entry_id).?);
    try std.testing.expectEqualStrings("done\n", runtime.notebook.entries.items[0].raw_bytes.bytes);
}

test "setRawEntryClass updates only matching raw entry" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const raw_id = try runtime.appendRawTranscriptEntryClassified(alloc, "raw entry\n", .unknown_raw);
    _ = try transcript_store.appendAssistantTurnEntryForTest(&runtime, alloc);

    try std.testing.expect(transcript_store.setRawEntryClass(&runtime, raw_id, .subagent_status));
    try std.testing.expectEqual(RawEntryClass.subagent_status, rawEntryClassForTest(&runtime, raw_id).?);
    try std.testing.expect(!transcript_store.setRawEntryClass(&runtime, 999_999, .tool_status));
}

test "streamAssistantChunk opens a new assistant_turn when there is no trailing one" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    const alloc = std.testing.allocator;

    var runtime = TranscriptRuntime{ .stdout_file = sink, .layout = .{ .rows = 10, .cols = 80, .content_bottom = 7, .divider_top_row = 8, .input_row = 9 } };
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    try runtime.initViewport(&metrics, 5);

    const id = try runtime.streamAssistantChunk(alloc, &metrics, "first chunk");

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expect(runtime.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expectEqual(id, runtime.notebook.entries.items[0].id());
    try std.testing.expectEqualStrings("first chunk", runtime.notebook.entries.items[0].assistant_turn.segments.text.items);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "first chunk") != null);
}

test "streamAssistantChunk extends the trailing assistant_turn on subsequent chunks" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    const alloc = std.testing.allocator;

    var runtime = TranscriptRuntime{ .stdout_file = sink, .layout = .{ .rows = 10, .cols = 80, .content_bottom = 7, .divider_top_row = 8, .input_row = 9 } };
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    try runtime.initViewport(&metrics, 5);

    const id_a = try runtime.streamAssistantChunk(alloc, &metrics, "alpha ");
    const id_b = try runtime.streamAssistantChunk(alloc, &metrics, "beta");

    try std.testing.expectEqual(id_a, id_b);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expect(runtime.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expectEqualStrings("alpha beta", runtime.notebook.entries.items[0].assistant_turn.segments.text.items);
}

test "paced assistant continuations do not clone retained history per chunk" {
    const backing = testing_allocator.no_resize;
    var counted = std.testing.FailingAllocator.init(backing, .{});
    const alloc = counted.allocator();
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 24, 20),
        .notebook = .{ .max_transcript_bytes = 4096 },
    };
    defer runtime.deinit(alloc);
    try runtime.initBacking(alloc);

    for (0..48) |_| {
        _ = try runtime.appendRawTranscriptEntryClassified(
            alloc,
            "retained transcript history row\n",
            .subagent_status,
        );
    }

    var metrics = Metrics{};
    const entry_id = try runtime.streamAssistantChunk(alloc, &metrics, "a");
    const allocations_before = counted.allocations;
    for (0..256) |_| {
        try std.testing.expectEqual(
            entry_id,
            try runtime.streamAssistantChunk(alloc, &metrics, "b"),
        );
    }

    try std.testing.expect(counted.allocations - allocations_before <= 8);
    try std.testing.expectEqual(@as(usize, 49), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(@as(usize, 257), transcript_store.lookupAssistantSegments(&runtime, entry_id).?.text.items.len);
}

test "streamAssistantChunk opens a new assistant_turn after a user_turn" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    const alloc = std.testing.allocator;

    var runtime = TranscriptRuntime{ .stdout_file = sink, .layout = .{ .rows = 10, .cols = 80, .content_bottom = 7, .divider_top_row = 8, .input_row = 9 } };
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    try runtime.initViewport(&metrics, 5);

    _ = try runtime.streamAssistantChunk(alloc, &metrics, "assistant A");
    const user_text = try alloc.dupe(u8, "next user prompt");
    _ = try transcript_store.appendUserTurnOwnedForTest(&runtime, alloc, .{ .text = user_text, .images = &.{} });
    const id_after = try runtime.streamAssistantChunk(alloc, &metrics, "assistant B");

    try std.testing.expectEqual(@as(usize, 3), runtime.notebook.entries.items.len);
    try std.testing.expect(runtime.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expect(runtime.notebook.entries.items[1] == .user_turn);
    try std.testing.expect(runtime.notebook.entries.items[2] == .assistant_turn);
    try std.testing.expectEqual(id_after, runtime.notebook.entries.items[2].id());
    try std.testing.expectEqualStrings("assistant B", runtime.notebook.entries.items[2].assistant_turn.segments.text.items);
}

test "appendUserTurnOwned frees text, images, and image slices when entries.append OOMs" {
    const base = testing_allocator.no_resize;
    // Fail after all transferred slices exist, when the entries list first grows.
    var failing = std.testing.FailingAllocator.init(base, .{ .fail_index = 4 });
    const alloc = failing.allocator();

    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const text = try alloc.dupe(u8, "prompt");
    const images = try alloc.alloc(types.ImageAttachment, 1);
    images[0] = .{
        .path = try alloc.dupe(u8, "/tmp/image.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    };

    try std.testing.expectError(
        error.OutOfMemory,
        transcript_store.appendUserTurnOwnedForTest(&runtime, alloc, .{ .text = text, .images = images }),
    );

    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "appendUserTurnOwnedWithSkillTokens stores selected skill metadata for reflow" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 24, 20) };
    defer runtime.deinit(alloc);

    var prompt_text = "raw $review then $review".*;
    const tokens = [_]input_visual_layout.SkillTokenSpan{.{
        .raw_start = "raw $review then ".len,
        .raw_end = prompt_text.len,
        .name = "review",
        .path = "/tmp/review",
    }};

    var metrics: Metrics = .{};
    _ = try transcript_store.writeUserPromptCard(&runtime, alloc, &metrics, .{ .text = &prompt_text, .images = &.{} }, true, &tokens);

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items[0].user_turn.skill_tokens.len);
    try std.testing.expectEqualStrings("review", runtime.notebook.entries.items[0].user_turn.skill_tokens[0].name);
    try std.testing.expectEqual(
        @as(usize, prompt_text.len + "review".len + "/tmp/review".len),
        transcript_store.retainedStructuredBytes(&runtime),
    );

    const rendered = try renderEntriesToBytes(alloc, runtime.notebook.entries.items, 80);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "$review then ") != null);
    try std.testing.expect(std.mem.find(u8, rendered, shared_theme.fx_dark.user_card_accent_style ++ "review") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "$review then $review") == null);
}

const UserPromptCardAdmissionCase = enum {
    text_with_separator,
    image_with_skill_token,
};

const prompt_card_skill_tokens = [_]input_visual_layout.SkillTokenSpan{.{
    .raw_start = "inspect ".len,
    .raw_end = "inspect $review".len,
    .name = "review",
    .path = "/tmp/review",
}};

fn setup_user_prompt_card_admission_runtime(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    test_case: UserPromptCardAdmissionCase,
) !u32 {
    const seed_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "seed",
        .subagent_status,
    );
    runtime.cursor_row = 2;
    runtime.cursor_col = switch (test_case) {
        .text_with_separator => 5,
        .image_with_skill_token => 1,
    };
    runtime.notebook.replaceable_last_line = true;
    runtime.notebook.replaceable_start = 1;
    runtime.replaceable_row = 2;
    runtime.notebook.transcript_cache_origin_untrimmed = true;
    runtime.full_transcript.depth = .full;
    runtime.full_transcript.scroll_rows = 3;
    runtime.full_transcript.follow_tail = false;
    runtime.full_transcript.anchor_entry_id = seed_id;
    runtime.full_transcript.anchor_pending = true;
    runtime.render_requests.clearReason(.transcript);
    runtime.transcript_band_dirty = false;
    return seed_id;
}

fn user_prompt_card_admission_input(
    test_case: UserPromptCardAdmissionCase,
    images: []types.ImageAttachment,
) struct {
    user: types.UserTurn,
    skill_tokens: []const input_visual_layout.SkillTokenSpan,
    has_prior_turns: bool,
} {
    return switch (test_case) {
        .text_with_separator => .{
            .user = .{ .text = @constCast("plain prompt"), .images = &.{} },
            .skill_tokens = &.{},
            .has_prior_turns = false,
        },
        .image_with_skill_token => .{
            .user = .{ .text = @constCast("inspect $review"), .images = images },
            .skill_tokens = &prompt_card_skill_tokens,
            .has_prior_turns = true,
        },
    };
}

fn check_user_prompt_card_admission_success(
    test_case: UserPromptCardAdmissionCase,
) !void {
    const alloc = std.testing.allocator;
    const layout = transcriptTestLayout(48, 12, 8);
    var actual = TranscriptRuntime{ .layout = layout };
    defer actual.deinit(alloc);
    const seed_id = try setup_user_prompt_card_admission_runtime(&actual, alloc, test_case);

    var images = [_]types.ImageAttachment{.{
        .id = 7,
        .path = @constCast("/tmp/prompt-card.png"),
        .media_type = @constCast("image/png"),
    }};
    const input = user_prompt_card_admission_input(test_case, &images);
    const input_images_ptr = input.user.images.ptr;
    const card = try user_message_card.buildUserPromptCardWithSkillTokensForTerminalPresentation(
        alloc,
        input.user.text,
        input.user.images,
        actual.layout.cols,
        input.skill_tokens,
    );
    defer alloc.free(card);
    const separator = if (input.has_prior_turns) "" else "\n";
    const expected_transcript = try alloc.print(
        "seed{s}{s}",
        .{ separator, card },
    );
    defer alloc.free(expected_transcript);
    const expected_reconstructed = try alloc.print(
        "seed\n\n{s}",
        .{card},
    );
    defer alloc.free(expected_reconstructed);

    var actual_metrics = Metrics{};
    const actual_id = try actual.writeUserPromptCard(
        alloc,
        &actual_metrics,
        input.user,
        input.has_prior_turns,
        input.skill_tokens,
    );

    const expected_id = seed_id + @as(u32, if (input.has_prior_turns) 1 else 2);
    try std.testing.expectEqual(expected_id, actual_id);
    try std.testing.expectEqualStrings(expected_transcript, actual.notebook.transcript.items);
    try std.testing.expectEqual(
        @as(usize, if (input.has_prior_turns) 2 else 3),
        actual.notebook.entries.items.len,
    );
    try std.testing.expectEqual(expected_id +% 1, actual.notebook.next_entry_id);
    var expected_cursor = TranscriptRuntime{
        .layout = layout,
        .cursor_row = 2,
        .cursor_col = switch (test_case) {
            .text_with_separator => 5,
            .image_with_skill_token => 1,
        },
    };
    _ = expected_cursor.advanceCursor(expected_transcript["seed".len..]);
    try std.testing.expectEqual(expected_cursor.cursor_row, actual.cursor_row);
    try std.testing.expectEqual(expected_cursor.cursor_col, actual.cursor_col);
    try std.testing.expect(!actual.notebook.replaceable_last_line);
    try std.testing.expectEqual(@as(usize, 0), actual.notebook.replaceable_start);
    try std.testing.expectEqual(@as(u16, 2), actual.replaceable_row);
    try std.testing.expect(!actual.notebook.transcript_cache_origin_untrimmed);
    try std.testing.expect(actual.render_requests.hasReason(.transcript));
    try std.testing.expectEqual(@as(usize, 1), actual.render_requests.pendingReasonCount());
    try std.testing.expectEqual(@as(u32, 3), actual.full_transcript.scroll_rows);
    try std.testing.expect(!actual.full_transcript.follow_tail);
    try std.testing.expectEqual(@as(?u32, seed_id), actual.full_transcript.anchor_entry_id);
    try std.testing.expect(actual.full_transcript.anchor_pending);

    const actual_reconstructed = try renderEntriesToBytes(
        alloc,
        actual.notebook.entries.items,
        actual.layout.cols,
    );
    defer alloc.free(actual_reconstructed);
    try std.testing.expectEqualStrings(expected_reconstructed, actual_reconstructed);
    var expected_retained_bytes = "seed".len + separator.len + input.user.text.len;
    for (input.user.images) |image| {
        expected_retained_bytes += image.path.len + image.media_type.len;
    }
    for (input.skill_tokens) |token| {
        expected_retained_bytes += token.name.len + token.path.len;
    }
    try std.testing.expectEqual(
        expected_retained_bytes,
        transcript_store.retainedStructuredBytes(&actual),
    );
    try std.testing.expectEqualStrings(input.user.text, actual.notebook.entries.items[actual.notebook.entries.items.len - 1].user_turn.turn.text);
    try std.testing.expectEqual(input_images_ptr, input.user.images.ptr);
}

test "recorded user prompt card admission preserves immediate and reconstructive rendering" {
    try check_user_prompt_card_admission_success(.text_with_separator);
    try check_user_prompt_card_admission_success(.image_with_skill_token);
}

test "recorded user prompt card admission preserves an authoritative committed anchor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 256 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    const long_tail = try makeLongPastePrompt(alloc, 80);
    defer alloc.free(long_tail);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        long_tail,
        .subagent_status,
    );
    try std.testing.expect(!runtime.notebook.transcript_cache_origin_untrimmed);

    var metrics = Metrics{};
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try std.testing.expect(committed_source.recorded_entries_authoritative);
    try std.testing.expect(committed_source.bytes.len > runtime.notebook.transcript.items.len);
    var committed_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer committed_prepared_source.deinit(alloc);
    var committed_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &committed_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer committed_prepared.deinit(alloc);
    const committed_offset = preparedVisualOffsetForTest(&committed_prepared);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        committed_prepared.selection,
        committed_offset,
        committed_prepared.cursor.cursor_row,
        committed_prepared.cursor.cursor_col,
        1,
    );
    const committed_diagnostic = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        committed_diagnostic.state,
    );

    _ = try runtime.writeUserPromptCard(
        alloc,
        &metrics,
        .{ .text = @constCast("run the prepared two commands"), .images = &.{} },
        true,
        &.{},
    );

    try std.testing.expectEqualDeep(
        committed_diagnostic,
        runtime.transcriptCommitDiagnostic(),
    );
    var appended_source = try runtime.prepareTranscriptSource(alloc, null);
    defer appended_source.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(
        u8,
        appended_source.bytes,
        committed_source.bytes,
    ));
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, appended_source.bytes, "LONG_PASTE_LAST_MARKER"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, appended_source.bytes, "run the prepared two commands"),
    );
    const appended_flow = try alloc.dupe(u8, appended_source.bytes);
    defer alloc.free(appended_flow);

    var appended_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer appended_prepared_source.deinit(alloc);
    var appended_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &appended_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer appended_prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&appended_prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expect(facts.semantic_rows > 0);
    try std.testing.expectEqual(committed_offset, facts.source_visual_offset);

    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, appended_prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &appended_source,
        &appended_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    const settled_offset = transition.visual_offset;
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
            .document_append_committed = !transition.document_append.isEmpty(),
            .committed_cursor_row = transition.cursor_row,
            .committed_cursor_col = transition.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
    const settled = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        settled.state,
    );
    try std.testing.expectEqual(settled_offset, settled.visual_offset);
    const projection = runtime.stableTranscriptProjectionForFlow(
        appended_flow,
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(settled_offset, projection.visual_offset);
}

test "recorded user prompt card preserves a committed anchor after a non-prefix rewrite" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(24, 10, 6),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    var metrics = Metrics{};
    _ = try runtime.streamAssistantChunk(
        alloc,
        &metrics,
        "alpha beta gamma delta epsilon zeta eta theta",
    );
    const committed_flow = try alloc.dupe(u8, runtime.notebook.transcript.items);
    defer alloc.free(committed_flow);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_flow,
        testSelection(0),
        0,
        runtime.cursor_row,
        runtime.cursor_col,
        1,
    );

    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "response",
        .tone = .cancelled,
        .body = "Interrupted by user",
    });
    var notice_source = try runtime.prepareTranscriptSource(alloc, null);
    defer notice_source.deinit(alloc);
    try std.testing.expect(!std.mem.startsWith(
        u8,
        notice_source.bytes,
        committed_flow,
    ));
    switch (runtime.transcript_commit_state) {
        .stable => |anchor| try std.testing.expect(anchor.normal_buffer_recovery_pending),
        .invalid, .recovering => return error.TestExpectedStableTranscript,
    }

    _ = try runtime.writeUserPromptCard(
        alloc,
        &metrics,
        .{ .text = @constCast("queued prompt"), .images = &.{} },
        true,
        &.{},
    );

    switch (runtime.transcript_commit_state) {
        .stable => |anchor| try std.testing.expect(anchor.normal_buffer_recovery_pending),
        .invalid, .recovering => return error.TestExpectedStableTranscript,
    }
    var appended_source = try runtime.prepareTranscriptSource(alloc, null);
    defer appended_source.deinit(alloc);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, appended_source.bytes, "queued prompt"),
    );
}

test "a frame between the on-screen history offset and the logical offset commits without a rewind" {
    const alloc = std.testing.allocator;
    // A footer shrink leaves the committed anchor at logical offset 30 while
    // the screen shows 27. The 38-row flow tails into this 10-row area, so the
    // next frame's target is 28: between the two offsets.
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(60, 14, 10),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const flow = try makeLongPastePrompt(alloc, 36);
    defer alloc.free(flow);
    try installStableAnchorForTest(&runtime, alloc, flow, testSelection(30), 30, 12, 1, 73);
    switch (runtime.transcript_commit_state) {
        .stable => |*anchor| {
            anchor.history_visual_offset = 27;
            anchor.total_visual_rows = 38;
            anchor.normal_buffer_recovery_pending = true;
        },
        .invalid, .recovering => return error.TestExpectedStableTranscript,
    }
    try expectStableNormalBufferRecoveryForTest(&runtime, 27);

    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expect(!facts.geometry_rebase);
    try std.testing.expectEqual(@as(u32, 28), facts.target_visual_offset);

    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try finalizeTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
        false,
        false,
    );
    defer transition.deinit(alloc);
    runtime.consumeFrameScrollCommit(alloc, scroll_plan, .{
        .bytes_written = 1,
        .changed_cells = 1,
        .full_repaint = true,
        .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
        .document_append_committed = !transition.document_append.isEmpty(),
        .committed_cursor_row = transition.cursor_row,
        .committed_cursor_col = transition.cursor_col,
        .shadow_state = .committed,
        .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
    }, &transition);

    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
    try std.testing.expectEqual(
        @as(u32, 28),
        try stableHistoryVisualOffsetForTest(&runtime),
    );
    try std.testing.expect(!runtime.normalBufferRecoveryPending());
}

test "recorded transcript append preserves an authoritative committed anchor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    const long_tail = try makeLongPastePrompt(alloc, 40);
    defer alloc.free(long_tail);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        long_tail,
        .subagent_status,
    );

    var metrics = Metrics{};
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try std.testing.expect(committed_source.recorded_entries_authoritative);
    try std.testing.expect(committed_source.bytes.len > runtime.notebook.transcript.items.len);
    var committed_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer committed_prepared_source.deinit(alloc);
    var committed_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &committed_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer committed_prepared.deinit(alloc);
    const committed_offset = preparedVisualOffsetForTest(&committed_prepared);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        committed_prepared.selection,
        committed_offset,
        committed_prepared.cursor.cursor_row,
        committed_prepared.cursor.cursor_col,
        1,
    );
    const committed_diagnostic = runtime.transcriptCommitDiagnostic();

    const notice = "permission accepted\ncommand starting\n";
    try runtime.writeTranscriptClassified(
        alloc,
        &metrics,
        notice,
        true,
        .subagent_status,
    );

    try std.testing.expectEqualDeep(
        committed_diagnostic,
        runtime.transcriptCommitDiagnostic(),
    );
    var appended_source = try runtime.prepareTranscriptSource(alloc, null);
    defer appended_source.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(
        u8,
        appended_source.bytes,
        committed_source.bytes,
    ));
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, appended_source.bytes, "LONG_PASTE_FIRST_MARKER"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, appended_source.bytes, "LONG_PASTE_LAST_MARKER"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, appended_source.bytes, "permission accepted"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, appended_source.bytes, "command starting"),
    );

    var appended_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer appended_prepared_source.deinit(alloc);
    var appended_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &appended_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer appended_prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&appended_prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expect(facts.semantic_rows > 0);
    try std.testing.expectEqual(committed_offset, facts.source_visual_offset);
}

test "theme retint preserves a capped canonical anchor and visual geometry" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    const long_tail = try makeLongPastePrompt(alloc, 40);
    defer alloc.free(long_tail);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        long_tail,
        .subagent_status,
    );
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[38;5;252mRETINT_THEME_MARKER\x1b[39m\n",
        .subagent_status,
    );

    var metrics: Metrics = .{};
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try std.testing.expect(committed_source.recorded_entries_authoritative);
    try std.testing.expect(committed_source.bytes.len > runtime.notebook.transcript.items.len);
    var committed_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer committed_prepared_source.deinit(alloc);
    var committed_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &committed_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer committed_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        committed_prepared.selection,
        preparedVisualOffsetForTest(&committed_prepared),
        committed_prepared.cursor.cursor_row,
        committed_prepared.cursor.cursor_col,
        1,
    );
    const committed_diagnostic = runtime.transcriptCommitDiagnostic();

    try runtime.retintEntriesForTheme(alloc, shared_theme.fx_dark, shared_theme.fx_light);

    try std.testing.expectEqualDeep(
        committed_diagnostic,
        runtime.transcriptCommitDiagnostic(),
    );
    var retinted_source = try runtime.prepareTranscriptSource(alloc, null);
    defer retinted_source.deinit(alloc);
    const first_marker = std.mem.find(
        u8,
        retinted_source.bytes,
        "LONG_PASTE_FIRST_MARKER",
    ) orelse return error.TestUnexpectedResult;
    const last_marker = std.mem.find(
        u8,
        retinted_source.bytes,
        "LONG_PASTE_LAST_MARKER",
    ) orelse return error.TestUnexpectedResult;
    const theme_marker = std.mem.find(
        u8,
        retinted_source.bytes,
        "RETINT_THEME_MARKER",
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(first_marker < last_marker);
    try std.testing.expect(last_marker < theme_marker);
    try std.testing.expect(std.mem.find(
        u8,
        retinted_source.bytes,
        "\x1b[38;5;238mRETINT_THEME_MARKER",
    ) != null);

    var retinted_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer retinted_prepared_source.deinit(alloc);
    var retinted_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &retinted_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer retinted_prepared.deinit(alloc);
    try std.testing.expectEqualDeep(
        committed_prepared.selection,
        retinted_prepared.selection,
    );
    try std.testing.expectEqualSlices(
        u16,
        committed_prepared.sourceVisualRows(),
        retinted_prepared.sourceVisualRows(),
    );
    try std.testing.expectEqual(
        committed_prepared.cursor.cursor_row,
        retinted_prepared.cursor.cursor_row,
    );
    try std.testing.expectEqual(
        committed_prepared.cursor.cursor_col,
        retinted_prepared.cursor.cursor_col,
    );

    const retinted_diagnostic = runtime.transcriptCommitDiagnostic();
    const retinted_bytes = try alloc.dupe(u8, retinted_source.bytes);
    defer alloc.free(retinted_bytes);
    try runtime.retintEntriesForTheme(alloc, shared_theme.fx_light, shared_theme.fx_light);
    var unchanged_source = try runtime.prepareTranscriptSource(alloc, null);
    defer unchanged_source.deinit(alloc);
    try std.testing.expectEqualStrings(retinted_bytes, unchanged_source.bytes);
    try std.testing.expectEqualDeep(
        retinted_diagnostic,
        runtime.transcriptCommitDiagnostic(),
    );
}

test "light to dark theme retint preserves retention with equal-width tokens" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "OLDER_RETINT_ENTRY\n",
        .subagent_status,
    );
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[38;5;238mRETINT_GROWTH_MARKER\x1b[39m\n",
        .subagent_status,
    );
    const retained_before_retint = transcript_store.retainedStructuredBytes(&runtime);
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        testSelection(0),
        0,
        4,
        1,
        1,
    );

    try runtime.retintEntriesForTheme(alloc, shared_theme.fx_light, shared_theme.fx_dark);

    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
    // Equal-width tokens: the retint does not grow what is held.
    try std.testing.expect(transcript_store.retainedStructuredBytes(&runtime) <= retained_before_retint);
    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(
        u8,
        source.bytes,
        "\x1b[38;5;252mRETINT_GROWTH_MARKER",
    ) != null);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, source.bytes, "OLDER_RETINT_ENTRY"),
    );
}

/// The grid a transcript shows for a hint line and a reply that `markdown`
/// renders to, both drawn in `drawn_in`, after a live switch to `shown_in`.
/// With the two themes the same, it is the grid as drawn. Caller owns it.
fn gridAfterLiveSwitch(alloc: Allocator, drawn_in: shared_theme.Theme, shown_in: shared_theme.Theme, markdown: []const u8) !vt_emulator.Grid {
    const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
    ui_render.applyTheme(drawn_in, null);
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    try processor.push(alloc, markdown, &reply);
    try processor.flush(alloc, &reply);
    const hint = try std.mem.concat(alloc, u8, &.{ drawn_in.hint_style, "hint words", shared_theme.closingFor(drawn_in.hint_style), " after\n" });
    defer alloc.free(hint);

    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    var metrics: Metrics = .{};
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, hint, .subagent_status);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, reply.items);
    ui_render.applyTheme(shown_in, null);
    try runtime.retintEntriesForTheme(alloc, drawn_in, shown_in);

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    const fed = try std.mem.replaceOwned(u8, alloc, source.bytes, "\n", "\r\n");
    defer alloc.free(fed);
    var grid = try vt_emulator.Grid.init(alloc, 48, 12);
    errdefer grid.deinit();
    try grid.feed(fed);
    return grid;
}

test "a live switch from off keeps the close after each span, so the text after it keeps the default color" {
    // `off` must not give its first `39` slot the bytes of the foreground
    // close, `ESC[39m`, or the switch's map rewrites the close after every
    // span into the new theme's hint color.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer ui_render.applyTheme(previous, null);
    const markdown = "## Head one two\n\ntext `code a b` words\n";

    var switched = try gridAfterLiveSwitch(alloc, shared_theme.off(false), shared_theme.fx_dark, markdown);
    defer switched.deinit();
    var drawn = try gridAfterLiveSwitch(alloc, shared_theme.fx_dark, shared_theme.fx_dark, markdown);
    defer drawn.deinit();

    var row: u16 = 1;
    while (row <= 12) : (row += 1) {
        var col: u16 = 1;
        while (col <= 48) : (col += 1) {
            const got = switched.cellAt(row, col).?;
            const want = drawn.cellAt(row, col).?;
            errdefer std.debug.print("row {d} col {d} '{u}': fg {any}, want '{u}' fg {any}\n", .{ row, col, got.codepoint, got.style.fg, want.codepoint, want.style.fg });
            try std.testing.expectEqual(want.codepoint, got.codepoint);
            try std.testing.expect(got.style.fg.eql(want.style.fg));
            try std.testing.expect(got.style.bg.eql(want.style.bg));
            try std.testing.expect(std.meta.eql(got.style.flags, want.style.flags));
        }
    }
}

test "a live switch from off to each shipped theme draws the cells a render in that theme draws" {
    // `off` gives each slot its own bytes, so the switch's map
    // takes every span to its slot's new escape, for every theme fx ships,
    // in either mode and color depth.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer ui_render.applyTheme(previous, null);
    const markdown = "## Head one two\n\ntext `code a b` and [link c d](https://example.com/x) words\n";
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var targets: std.ArrayList(shared_theme.Theme) = .empty;
    try targets.appendSlice(arena.allocator(), &.{ shared_theme.fx_dark, shared_theme.fx_light });
    for (shared_theme.named_themes) |named| {
        for ([_]bool{ false, true }) |light| {
            for ([_]bool{ false, true }) |truecolor| {
                try targets.append(arena.allocator(), try shared_theme.parse(arena.allocator(), named.bytes(light), .{ .truecolor = truecolor }));
            }
        }
    }
    for (targets.items, 0..) |target, index| {
        errdefer std.debug.print("target {d}: {s} light={}\n", .{ index, target.name, target.light });
        var switched = try gridAfterLiveSwitch(alloc, shared_theme.off(target.light), target, markdown);
        defer switched.deinit();
        var drawn = try gridAfterLiveSwitch(alloc, target, target, markdown);
        defer drawn.deinit();
        var row: u16 = 1;
        while (row <= 12) : (row += 1) {
            var col: u16 = 1;
            while (col <= 48) : (col += 1) {
                const got = switched.cellAt(row, col).?;
                const want = drawn.cellAt(row, col).?;
                errdefer std.debug.print("row {d} col {d} '{u}': {any}, want '{u}' {any}\n", .{ row, col, got.codepoint, got.style, want.codepoint, want.style });
                try std.testing.expectEqual(want.codepoint, got.codepoint);
                try std.testing.expect(got.style.eql(want.style));
            }
        }
    }
}

test "a live switch between shipped themes draws the cells a render in the new theme draws, in 256 colors too" {
    // In 256 colors each shipped theme draws its slots in escapes of their
    // own, so after a switch inline code, links, and list markers never take
    // another slot's new color. fx's own theme as either end is left out:
    // its slots share bytes and leave headings, quotes, and lists without
    // a color of their own.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer ui_render.applyTheme(previous, null);
    const samples = [_][]const u8{
        "## Head one two\n\ntext `code a b` and [link c d](https://example.com/x) words\n",
        "> quote `code q` end\n\n- item `code l`\n- [x] done\n\n1. one [link e](https://example.com/y)\n",
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    for ([_]bool{ true, false }) |truecolor| {
        var themes: std.ArrayList(shared_theme.Theme) = .empty;
        for ([_]bool{ false, true }) |light| {
            try themes.append(arena.allocator(), shared_theme.off(light));
            for (shared_theme.named_themes) |named| {
                try themes.append(arena.allocator(), try shared_theme.parse(arena.allocator(), named.bytes(light), .{ .truecolor = truecolor }));
            }
        }
        // Shipped theme files keep the builtin's name, so a pair is told
        // apart by its place in the list.
        for (themes.items, 0..) |from, from_index| {
            for (themes.items, 0..) |to, to_index| {
                if (from_index == to_index) continue;
                for (samples) |markdown| {
                    errdefer std.debug.print("truecolor={} theme {d} -> {d}\n", .{ truecolor, from_index, to_index });
                    var switched = try gridAfterLiveSwitch(alloc, from, to, markdown);
                    defer switched.deinit();
                    var drawn = try gridAfterLiveSwitch(alloc, to, to, markdown);
                    defer drawn.deinit();
                    var row: u16 = 1;
                    while (row <= 12) : (row += 1) {
                        var col: u16 = 1;
                        while (col <= 48) : (col += 1) {
                            const got = switched.cellAt(row, col).?;
                            const want = drawn.cellAt(row, col).?;
                            errdefer std.debug.print("row {d} col {d} '{u}': {any}, want '{u}' {any}\n", .{ row, col, got.codepoint, got.style, want.codepoint, want.style });
                            try std.testing.expectEqual(want.codepoint, got.codepoint);
                            try std.testing.expect(got.style.eql(want.style));
                        }
                    }
                }
            }
        }
    }
}

fn checkThemeRetintAllocationFailures(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "ALLOCATION TRANSCRIPT 01\n" ++
            "ALLOCATION TRANSCRIPT 02\n" ++
            "ALLOCATION TRANSCRIPT 03\n" ++
            "\x1b[38;5;252mRETINT ALLOCATION MARKER\x1b[39m\n",
        .subagent_status,
    );
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        testSelection(0),
        0,
        4,
        1,
        1,
    );

    var source_before = try runtime.prepareTranscriptSource(std.testing.allocator, null);
    defer source_before.deinit(std.testing.allocator);
    const cache_before = try std.testing.allocator.dupe(u8, runtime.notebook.transcript.items);
    defer std.testing.allocator.free(cache_before);
    const diagnostic_before = runtime.transcriptCommitDiagnostic();
    const cursor_row_before = runtime.cursor_row;
    const cursor_col_before = runtime.cursor_col;
    const pending_repaints_before = runtime.render_requests.pendingReasonCount();
    const cache_origin_before = runtime.notebook.transcript_cache_origin_untrimmed;

    runtime.retintEntriesForTheme(alloc, shared_theme.fx_dark, shared_theme.fx_light) catch |err| {
        var source_after = try runtime.prepareTranscriptSource(std.testing.allocator, null);
        defer source_after.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(source_before.bytes, source_after.bytes);
        try std.testing.expectEqualStrings(cache_before, runtime.notebook.transcript.items);
        try std.testing.expectEqualDeep(
            diagnostic_before,
            runtime.transcriptCommitDiagnostic(),
        );
        try std.testing.expectEqual(cursor_row_before, runtime.cursor_row);
        try std.testing.expectEqual(cursor_col_before, runtime.cursor_col);
        try std.testing.expectEqual(
            pending_repaints_before,
            runtime.render_requests.pendingReasonCount(),
        );
        try std.testing.expectEqual(
            cache_origin_before,
            runtime.notebook.transcript_cache_origin_untrimmed,
        );
        return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => err,
        };
    };

    try std.testing.expectEqualDeep(
        diagnostic_before,
        runtime.transcriptCommitDiagnostic(),
    );
    var retinted_source = try runtime.prepareTranscriptSource(std.testing.allocator, null);
    defer retinted_source.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(
        u8,
        retinted_source.bytes,
        "\x1b[38;5;238mRETINT ALLOCATION MARKER",
    ) != null);
}

test "theme retint is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkThemeRetintAllocationFailures,
        .{},
    );
}

fn check_user_prompt_card_admission_allocation_failures(
    alloc: Allocator,
    test_case: UserPromptCardAdmissionCase,
) !void {
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(48, 12, 8) };
    defer runtime.deinit(alloc);
    const seed_id = try setup_user_prompt_card_admission_runtime(&runtime, alloc, test_case);

    var images = [_]types.ImageAttachment{.{
        .id = 7,
        .path = @constCast("/tmp/prompt-card.png"),
        .media_type = @constCast("image/png"),
    }};
    const input = user_prompt_card_admission_input(test_case, &images);
    const input_images_ptr = input.user.images.ptr;
    const transcript_before = try std.testing.allocator.dupe(u8, runtime.notebook.transcript.items);
    defer std.testing.allocator.free(transcript_before);
    const reconstructed_before = try renderEntriesToBytes(
        std.testing.allocator,
        runtime.notebook.entries.items,
        runtime.layout.cols,
    );
    defer std.testing.allocator.free(reconstructed_before);
    const entry_count_before = runtime.notebook.entries.items.len;
    const next_entry_id_before = runtime.notebook.next_entry_id;
    const cursor_row_before = runtime.cursor_row;
    const cursor_col_before = runtime.cursor_col;
    const retained_before = transcript_store.retainedStructuredBytes(&runtime);
    const replaceable_before = runtime.notebook.replaceable_last_line;
    const replaceable_start_before = runtime.notebook.replaceable_start;
    const replaceable_row_before = runtime.replaceable_row;
    const cache_origin_before = runtime.notebook.transcript_cache_origin_untrimmed;
    const repaint_count_before = runtime.render_requests.pendingReasonCount();
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        testSelection(0),
        0,
        runtime.cursor_row,
        runtime.cursor_col,
        1,
    );
    const commit_before = runtime.transcriptCommitDiagnostic();
    const projection_before = runtime.stableTranscriptProjectionForFlow(
        committed_source.bytes,
    ) orelse return error.TestUnexpectedResult;
    const full_transcript_before = runtime.full_transcript;
    var metrics = Metrics{};

    _ = runtime.writeUserPromptCard(
        alloc,
        &metrics,
        input.user,
        input.has_prior_turns,
        input.skill_tokens,
    ) catch |err| {
        try std.testing.expectEqual(entry_count_before, runtime.notebook.entries.items.len);
        try std.testing.expectEqual(seed_id, runtime.notebook.entries.items[0].id());
        try std.testing.expectEqualStrings(transcript_before, runtime.notebook.transcript.items);
        const reconstructed_after = try renderEntriesToBytes(
            std.testing.allocator,
            runtime.notebook.entries.items,
            runtime.layout.cols,
        );
        defer std.testing.allocator.free(reconstructed_after);
        try std.testing.expectEqualStrings(reconstructed_before, reconstructed_after);
        try std.testing.expectEqual(next_entry_id_before, runtime.notebook.next_entry_id);
        try std.testing.expectEqual(cursor_row_before, runtime.cursor_row);
        try std.testing.expectEqual(cursor_col_before, runtime.cursor_col);
        try std.testing.expectEqual(retained_before, transcript_store.retainedStructuredBytes(&runtime));
        try std.testing.expectEqual(replaceable_before, runtime.notebook.replaceable_last_line);
        try std.testing.expectEqual(replaceable_start_before, runtime.notebook.replaceable_start);
        try std.testing.expectEqual(replaceable_row_before, runtime.replaceable_row);
        try std.testing.expectEqual(cache_origin_before, runtime.notebook.transcript_cache_origin_untrimmed);
        try std.testing.expectEqual(repaint_count_before, runtime.render_requests.pendingReasonCount());
        try std.testing.expect(!runtime.render_requests.hasReason(.transcript));
        try std.testing.expect(!runtime.transcript_band_dirty);
        try std.testing.expectEqualDeep(commit_before, runtime.transcriptCommitDiagnostic());
        const projection_after = runtime.stableTranscriptProjectionForFlow(
            committed_source.bytes,
        ) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualDeep(projection_before, projection_after);
        try std.testing.expectEqual(full_transcript_before.scroll_rows, runtime.full_transcript.scroll_rows);
        try std.testing.expectEqual(full_transcript_before.follow_tail, runtime.full_transcript.follow_tail);
        try std.testing.expectEqual(full_transcript_before.anchor_entry_id, runtime.full_transcript.anchor_entry_id);
        try std.testing.expectEqual(full_transcript_before.anchor_pending, runtime.full_transcript.anchor_pending);
        try std.testing.expectEqualStrings(input.user.text, switch (test_case) {
            .text_with_separator => "plain prompt",
            .image_with_skill_token => "inspect $review",
        });
        try std.testing.expectEqual(input_images_ptr, input.user.images.ptr);
        return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => err,
        };
    };

    try std.testing.expect(runtime.render_requests.hasReason(.transcript));
    try std.testing.expectEqual(repaint_count_before + 1, runtime.render_requests.pendingReasonCount());
    try std.testing.expectEqualStrings(input.user.text, runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].user_turn.turn.text);
    try std.testing.expectEqual(input_images_ptr, input.user.images.ptr);
}

test "recorded user prompt card admission is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        check_user_prompt_card_admission_allocation_failures,
        .{UserPromptCardAdmissionCase.text_with_separator},
    );
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        check_user_prompt_card_admission_allocation_failures,
        .{UserPromptCardAdmissionCase.image_with_skill_token},
    );
}

test "appendTailReplyText adds to the trailing reply only" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    try std.testing.expect(try transcript_store.appendTailReplyText(&runtime, alloc, "none") == null);

    const bytes = try alloc.dupe(u8, "banner");
    _ = try transcript_store.appendRawBytesEntry(&runtime, alloc, bytes);
    try std.testing.expect(try transcript_store.appendTailReplyText(&runtime, alloc, "none") == null);

    const assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&runtime, alloc);
    const segs = transcript_store.lookupAssistantSegments(&runtime, assistant_id) orelse unreachable;
    try segs.text.appendSlice(alloc, "tok1");
    try std.testing.expectEqual(@as(?u32, assistant_id), try transcript_store.appendTailReplyText(&runtime, alloc, "tok2"));
    try std.testing.expectEqualStrings("tok1tok2", segs.text.items);

    const trailing = try alloc.dupe(u8, "later");
    _ = try transcript_store.appendRawBytesEntry(&runtime, alloc, trailing);
    try std.testing.expect(try transcript_store.appendTailReplyText(&runtime, alloc, "none") == null);
    const reply = transcript_store.lookupAssistantSegments(&runtime, assistant_id) orelse unreachable;
    try std.testing.expectEqualStrings("tok1tok2", reply.text.items);
}

test "lookupAssistantSegments resolves assistant ids and rejects others" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const prompt = try alloc.dupe(u8, "hello");
    const user_id = try transcript_store.appendUserTurnOwnedForTest(&runtime, alloc, .{ .text = prompt, .images = &.{} });

    const assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&runtime, alloc);
    const segs = transcript_store.lookupAssistantSegments(&runtime, assistant_id) orelse unreachable;
    try segs.text.appendSlice(alloc, "tok");

    const looked_up = transcript_store.lookupAssistantSegments(&runtime, assistant_id);
    try std.testing.expect(looked_up != null);
    try std.testing.expectEqualStrings("tok", looked_up.?.text.items);

    const raw = try alloc.dupe(u8, "banner");
    const raw_id = try transcript_store.appendRawBytesEntry(&runtime, alloc, raw);
    try std.testing.expect(transcript_store.lookupAssistantSegments(&runtime, raw_id) == null);

    try std.testing.expect(transcript_store.lookupAssistantSegments(&runtime, user_id) == null);

    try std.testing.expect(transcript_store.lookupAssistantSegments(&runtime, std.math.maxInt(u32)) == null);
}

test "clearTranscript drops entries but preserves next_entry_id" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const first = try alloc.dupe(u8, "first");
    _ = try transcript_store.appendRawBytesEntry(&runtime, alloc, first);
    const second = try alloc.dupe(u8, "second");
    _ = try transcript_store.appendRawBytesEntry(&runtime, alloc, second);

    runtime.clearTranscript(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.entries.items.len);

    const after = try alloc.dupe(u8, "after-clear");
    const id_after = try transcript_store.appendRawBytesEntry(&runtime, alloc, after);
    try std.testing.expectEqual(@as(u32, 3), id_after);
}

test "writeTranscript auto-mirrors a raw_bytes entry" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    const alloc = std.testing.allocator;

    var runtime = TranscriptRuntime{ .stdout_file = sink, .layout = .{ .rows = 10, .cols = 80, .content_bottom = 7, .divider_top_row = 8, .input_row = 9 } };
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    try runtime.initViewport(&metrics, 5);
    try runtime.writeTranscript(alloc, &metrics, "banner line\n", true);

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expect(runtime.notebook.entries.items[0] == .raw_bytes);
    try std.testing.expectEqualStrings("banner line\n", runtime.notebook.entries.items[0].raw_bytes.bytes);
}

test "writeTranscriptClassified records raw entry class" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);
    var metrics = Metrics{};

    try runtime.writeTranscriptClassified(alloc, &metrics, "cancelled\n", true, .question_resolution);

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(RawEntryClass.question_resolution, runtime.notebook.entries.items[0].raw_bytes.class);
}

test "a pinned line takes no replaceable line's place, so a later trailing replace leaves it as it is" {
    // The pinned line does not keep the replaceable state of the line before
    // it, so the next trailing replace, such as a status line's, never
    // overwrites Esc's "Cancelling…".
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    _ = try transcript_store.appendReplaceableTranscriptLine(&runtime, alloc, &metrics, "STATUS_ONE\n");
    const pinned = try runtime.appendPinnedLine(alloc, "PINNED_LINE\n", .turn_cancellation);
    try std.testing.expect(!runtime.notebook.replaceable_last_line);
    try std.testing.expect(transcript_store.replaceableEntryId(&runtime) == null);
    try std.testing.expect(try runtime.settlePinnedLine(alloc, pinned, "SETTLED_LINE\n"));
    try std.testing.expect(!runtime.notebook.replaceable_last_line);
    try std.testing.expect(transcript_store.replaceableEntryId(&runtime) == null);
    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "STATUS_ONE") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "SETTLED_LINE") != null);
}

/// A runtime whose tail is a replaceable line, for the tests below of each
/// write that changes the tail.
fn runtimeWithReplaceableLine(alloc: std.mem.Allocator, metrics: *Metrics) !TranscriptRuntime {
    var runtime: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
    errdefer runtime.deinit(alloc);
    _ = try transcript_store.appendReplaceableTranscriptLine(&runtime, alloc, metrics, "STATUS_ONE\n");
    try std.testing.expect(runtime.notebook.replaceable_last_line);
    return runtime;
}

/// The replaceable state is cleared, and the transcript still shows `kept`.
fn expectReplaceLeavesTail(runtime: *TranscriptRuntime, kept: []const u8) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(!runtime.notebook.replaceable_last_line);
    try std.testing.expect(transcript_store.replaceableEntryId(runtime) == null);
    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, kept) != null);
}

/// What a failed write must leave as it was.
const WriteState = struct {
    entries_len: usize,
    tail_id: u32,
    next_entry_id: u32,
    transcript: []u8,
    replaceable_last_line: bool,
    replaceable_start: usize,
    assistant_tail_len: usize,

    fn of(runtime: *const TranscriptRuntime) !WriteState {
        const entries = runtime.notebook.entries.items;
        return .{
            .entries_len = entries.len,
            .tail_id = entries[entries.len - 1].id(),
            .next_entry_id = runtime.notebook.next_entry_id,
            .transcript = try std.testing.allocator.dupe(u8, runtime.notebook.transcript.items),
            .replaceable_last_line = runtime.notebook.replaceable_last_line,
            .replaceable_start = runtime.notebook.replaceable_start,
            .assistant_tail_len = runtime.assistant_tail.items.len,
        };
    }

    fn deinit(self: WriteState) void {
        std.testing.allocator.free(self.transcript);
    }
};

/// Runs `write` with each allocation refused in turn, on a runtime with a
/// replaceable tail line, a shown assistant tail, and no spare room in its
/// entries or transcript. A write that fails before its entry lands leaves
/// the entries, the next id, the transcript, the replaceable line, and the
/// assistant tail as they were.
fn expectFailedWriteChangesNothing(comptime write: fn (*TranscriptRuntime, std.mem.Allocator) anyerror!void) !void {
    const alloc = testing_allocator.no_resize;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var metrics = Metrics{};
        var runtime: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        _ = try transcript_store.appendRawTranscriptEntryClassified(&runtime, alloc, "EARLIER_LINE\n", .question_resolution);
        _ = try transcript_store.appendReplaceableTranscriptLine(&runtime, alloc, &metrics, "STATUS_ONE\n");
        const tail = try alloc.alloc(transcript_blocks.TranscriptEntry, 1);
        tail[0] = .{ .assistant_turn = .{ .id = runtime.notebook.next_entry_id + 100, .segments = .{} } };
        transcript_store.setAssistantTail(&runtime, alloc, tail);
        runtime.notebook.entries.shrinkAndFree(alloc, runtime.notebook.entries.items.len);
        runtime.notebook.transcript.shrinkAndFree(alloc, runtime.notebook.transcript.items.len);
        const before = try WriteState.of(&runtime);
        defer before.deinit();

        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        write(&runtime, failing.allocator()) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            const after = try WriteState.of(&runtime);
            defer after.deinit();
            if (after.entries_len == before.entries_len and after.tail_id == before.tail_id) {
                try std.testing.expectEqual(before.next_entry_id, after.next_entry_id);
                try std.testing.expectEqualStrings(before.transcript, after.transcript);
                try std.testing.expectEqual(before.replaceable_last_line, after.replaceable_last_line);
                try std.testing.expectEqual(before.replaceable_start, after.replaceable_start);
                try std.testing.expectEqual(before.assistant_tail_len, after.assistant_tail_len);
            }
            continue;
        };
        if (!failing.has_induced_failure) return;
    }
}

test "a raw entry append that fails an allocation changes nothing" {
    // The store's appends take the next id, drop the shown assistant tail,
    // or trim the transcript only after the step that can fail.
    try expectFailedWriteChangesNothing(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            const bytes = try alloc.dupe(u8, "RAW_LINE\n");
            errdefer alloc.free(bytes);
            _ = try transcript_store.appendRawBytesEntryClassified(runtime, alloc, bytes, .question_resolution);
        }
    }.write);
}

test "a raw entry insert at the tail that fails an allocation changes nothing" {
    try expectFailedWriteChangesNothing(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            const entries = runtime.notebook.entries.items;
            const bytes = try alloc.dupe(u8, "INSERTED_LINE\n");
            errdefer alloc.free(bytes);
            _ = try transcript_store.insertRawBytesEntryClassifiedAfter(runtime, alloc, entries[entries.len - 1].id(), bytes, .question_resolution);
        }
    }.write);
}

test "a raw transcript line that fails an allocation changes nothing" {
    try expectFailedWriteChangesNothing(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            _ = try transcript_store.appendRawTranscriptEntryClassified(runtime, alloc, "RAW_LINE\n", .question_resolution);
        }
    }.write);
}

test "a user prompt append that fails an allocation changes nothing" {
    try expectFailedWriteChangesNothing(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            const text = try alloc.dupe(u8, "USER_PROMPT");
            _ = try transcript_store.appendUserTurnOwnedForTest(runtime, alloc, .{ .text = text, .images = &.{} });
        }
    }.write);
}

test "a reply append that fails an allocation changes nothing" {
    try expectFailedWriteChangesNothing(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            _ = try transcript_store.appendAssistantTurnEntryForTest(runtime, alloc);
        }
    }.write);
}

test "a replaceable line append that fails an allocation changes nothing" {
    try expectFailedWriteChangesNothing(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            _ = try transcript_store.appendReplaceableTranscriptLineSilent(runtime, alloc, "STATUS_TWO\n");
        }
    }.write);
}

test "a recorded write that fails an allocation keeps the shimmer and the untrimmed cache origin" {
    // The write forgets the shimmer only after the append that can fail, and
    // a failed append keeps the cache origin.
    const alloc = testing_allocator.no_resize;
    var metrics = Metrics{};
    var runtime: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
    defer runtime.deinit(alloc);
    _ = try transcript_store.appendRawTranscriptEntryClassified(&runtime, alloc, "EARLIER_LINE\n", .question_resolution);
    runtime.notebook.transcript.shrinkAndFree(alloc, runtime.notebook.transcript.items.len);
    runtime.notebook.transcript_cache_origin_untrimmed = true;
    runtime.shimmer_active = true;
    runtime.live_row_beat_clock = .{ .started_ms = 500 };

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, runtime.writeTranscriptBytes(failing.allocator(), &metrics, "MORE\n", true));
    try std.testing.expectEqualStrings("EARLIER_LINE\n", runtime.notebook.transcript.items);
    try std.testing.expect(runtime.notebook.transcript_cache_origin_untrimmed);
    try std.testing.expect(runtime.shimmer_active);
    try std.testing.expectEqual(@as(?i64, 500), if (runtime.live_row_beat_clock) |c| c.started_ms else null);
}

test "a streamed reply chunk that fails an allocation changes nothing" {
    // The chunk drops the shown assistant tail only after the reservations
    // that can fail.
    try expectFailedWriteChangesNothing(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            var metrics = Metrics{};
            _ = try transcript_store.streamAssistantChunk(runtime, alloc, &metrics, "REPLY_TEXT");
        }
    }.write);
}

/// Runs `write` with each allocation refused in turn, on a runtime whose tail
/// is a replaceable line and whose entries list has no spare room. A write
/// that fails and leaves that line at the tail leaves it replaceable, as it
/// was; one that moved the tail ends it.
fn expectFailedWriteKeepsReplaceableLine(comptime write: fn (*TranscriptRuntime, std.mem.Allocator) anyerror!void) !void {
    const alloc = testing_allocator.no_resize;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var metrics = Metrics{};
        var runtime: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        const line = try transcript_store.appendReplaceableTranscriptLine(&runtime, alloc, &metrics, "STATUS_ONE\n");
        const start = runtime.notebook.replaceable_start;
        runtime.notebook.entries.shrinkAndFree(alloc, runtime.notebook.entries.items.len);

        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        write(&runtime, failing.allocator()) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            const entries = runtime.notebook.entries.items;
            if (entries[entries.len - 1].id() == line) {
                try std.testing.expectEqual(line, transcript_store.replaceableEntryId(&runtime).?);
                try std.testing.expectEqual(start, runtime.notebook.replaceable_start);
            } else try std.testing.expect(!runtime.notebook.replaceable_last_line);
            continue;
        };
        // A write can swallow a failed allocation that is only a spare
        // capacity's shrink, so success after the refusal still counts.
        try std.testing.expect(transcript_store.replaceableEntryId(&runtime) == null);
        if (!failing.has_induced_failure) return;
    }
}

test "a turn's summary that fails an allocation keeps the replaceable line before it" {
    // Each append ends the line before it only once its own write cannot
    // fail.
    try expectFailedWriteKeepsReplaceableLine(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 61_000 });
        }
    }.write);
}

test "a user prompt that fails an allocation keeps the replaceable line before it" {
    try expectFailedWriteKeepsReplaceableLine(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            const text = try alloc.dupe(u8, "USER_PROMPT");
            _ = try transcript_store.appendUserTurnOwnedForTest(runtime, alloc, .{ .text = text, .images = &.{} });
        }
    }.write);
}

test "a reply that fails an allocation keeps the replaceable line before it" {
    try expectFailedWriteKeepsReplaceableLine(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            _ = try transcript_store.appendAssistantTurnEntryForTest(runtime, alloc);
        }
    }.write);
}

test "a raw line that fails an allocation keeps the replaceable line before it" {
    try expectFailedWriteKeepsReplaceableLine(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            _ = try transcript_store.appendRawTranscriptEntryClassified(runtime, alloc, "RAW_LINE\n", .question_resolution);
        }
    }.write);
}

test "a notice that fails an allocation keeps the replaceable line before it" {
    try expectFailedWriteKeepsReplaceableLine(struct {
        fn write(runtime: *TranscriptRuntime, alloc: std.mem.Allocator) !void {
            _ = try runtime.appendSemanticNotice(alloc, .{ .topic = "", .tone = .neutral, .body = "NOTICE_LINE" });
        }
    }.write);
}

test "a rewrite of a hidden replaceable line, which the transcript does not hold, ends the line" {
    // This pins the check at the subtraction. The
    // render ends every entry with a line break, so the cap never cuts into
    // a line no longer than itself; a line hidden from the inline transcript
    // is one the transcript holds none of.
    const alloc = std.testing.allocator;
    var metrics = Metrics{};
    var runtime: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
    defer runtime.deinit(alloc);
    _ = try transcript_store.appendRawTranscriptEntryClassified(&runtime, alloc, "EE\n", .question_resolution);
    const line = try transcript_store.appendReplaceableTranscriptLine(&runtime, alloc, &metrics, "STATUS_ONE\n");
    try std.testing.expect(transcript_store.hideEntryInline(&runtime, line));
    const rewritten = "A REWRITTEN STATUS LINE\n";
    try std.testing.expect(try runtime.updateRawBytesEntry(alloc, line, rewritten));
    try std.testing.expect(runtime.notebook.transcript.items.len < rewritten.len);
    try std.testing.expect(!runtime.notebook.replaceable_last_line);
    try std.testing.expect(transcript_store.replaceableEntryId(&runtime) == null);
}

test "a rewrite of the replaceable line too long for the transcript is an error, and changes nothing" {
    // The line's start is the transcript's length less the line's, which
    // would underflow when the cap trims the transcript shorter than the
    // line.
    const alloc = std.testing.allocator;
    var metrics = Metrics{};
    var runtime = try runtimeWithReplaceableLine(alloc, &metrics);
    defer runtime.deinit(alloc);
    runtime.notebook.max_transcript_bytes = 32;
    const line = transcript_store.replaceableEntryId(&runtime).?;
    const start = runtime.notebook.replaceable_start;
    const long = text_utils.repeat("L", 64) ++ "\n";
    try std.testing.expectError(error.ReplaceableLineTooLong, runtime.updateRawBytesEntry(alloc, line, long));
    try std.testing.expectEqual(line, transcript_store.replaceableEntryId(&runtime).?);
    try std.testing.expectEqual(start, runtime.notebook.replaceable_start);
    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "STATUS_ONE") != null);
}

test "a turn's summary ends the replaceable line, so a later trailing replace leaves it as it is" {
    const alloc = std.testing.allocator;
    var metrics = Metrics{};
    var runtime = try runtimeWithReplaceableLine(alloc, &metrics);
    defer runtime.deinit(alloc);
    _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 61_000 });
    try expectReplaceLeavesTail(&runtime, "1m 1s");
}

test "a notice ends the replaceable line, so a later trailing replace leaves it as it is" {
    const alloc = std.testing.allocator;
    var metrics = Metrics{};
    var runtime = try runtimeWithReplaceableLine(alloc, &metrics);
    defer runtime.deinit(alloc);
    _ = try runtime.appendSemanticNotice(alloc, .{ .topic = "", .tone = .neutral, .body = "NOTICE_LINE" });
    try expectReplaceLeavesTail(&runtime, "NOTICE_LINE");
}

test "a user prompt ends the replaceable line, so a later trailing replace leaves it as it is" {
    const alloc = std.testing.allocator;
    var metrics = Metrics{};
    var runtime = try runtimeWithReplaceableLine(alloc, &metrics);
    defer runtime.deinit(alloc);
    _ = try transcript_store.appendUserTurnOwnedForTest(&runtime, alloc, .{ .text = try alloc.dupe(u8, "USER_PROMPT"), .images = &.{} });
    try expectReplaceLeavesTail(&runtime, "USER_PROMPT");
}

test "a raw line inserted at the tail ends the replaceable line, so a later trailing replace leaves it as it is" {
    const alloc = std.testing.allocator;
    var metrics = Metrics{};
    var runtime = try runtimeWithReplaceableLine(alloc, &metrics);
    defer runtime.deinit(alloc);
    const tail = transcript_store.replaceableEntryId(&runtime).?;
    _ = (try runtime.insertRawBytesEntryClassifiedAfter(alloc, tail, try alloc.dupe(u8, "INSERTED_LINE\n"), .question_resolution)).?;
    try runtime.rebuildTranscriptCacheFromEntries(alloc, "test insert");
    try expectReplaceLeavesTail(&runtime, "INSERTED_LINE");
}

test "a pinned tool status moved to the tail ends the replaceable line, so a later trailing replace leaves it as it is" {
    const alloc = std.testing.allocator;
    var metrics = Metrics{};
    var runtime: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
    defer runtime.deinit(alloc);
    const status = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Read notes.txt\n");
    _ = try transcript_store.appendReplaceableTranscriptLine(&runtime, alloc, &metrics, "STATUS_ONE\n");
    try std.testing.expect(try transcript_store.replacePinnedToolStatusAtEndAtomic(&runtime, alloc, status, "● Read notes.txt (2 lines)\n"));
    try expectReplaceLeavesTail(&runtime, "(2 lines)");
}

test "a rewrite of a tail line that the replace did not write keeps it out of the replace" {
    // `updateRawBytesEntry` made any tail line replaceable, a pinned one too.
    const alloc = std.testing.allocator;
    var metrics = Metrics{};
    var runtime = try runtimeWithReplaceableLine(alloc, &metrics);
    defer runtime.deinit(alloc);
    const pinned = try runtime.appendPinnedLine(alloc, "PINNED_LINE\n", .turn_cancellation);
    try std.testing.expect(try runtime.updateRawBytesEntry(alloc, pinned, "REWRITTEN_LINE\n"));
    try expectReplaceLeavesTail(&runtime, "REWRITTEN_LINE");
}

test "a rewrite of the replaceable line keeps it replaceable" {
    const alloc = std.testing.allocator;
    var metrics = Metrics{};
    var runtime = try runtimeWithReplaceableLine(alloc, &metrics);
    defer runtime.deinit(alloc);
    const line = transcript_store.replaceableEntryId(&runtime).?;
    try std.testing.expect(try runtime.updateRawBytesEntry(alloc, line, "STATUS_REWRITTEN\n"));
    try std.testing.expect(runtime.notebook.replaceable_last_line);
    try std.testing.expectEqual(line, transcript_store.replaceableEntryId(&runtime).?);
    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "STATUS_REWRITTEN") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "STATUS_ONE") == null);
}

test "a drop of the replaceable line ends it, so a later trailing replace leaves the line before it as it is" {
    const alloc = std.testing.allocator;
    var metrics = Metrics{};
    var runtime: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
    defer runtime.deinit(alloc);
    _ = try transcript_store.appendRawTranscriptEntryClassified(&runtime, alloc, "EARLIER_LINE\n", .question_resolution);
    const line = try transcript_store.appendReplaceableTranscriptLine(&runtime, alloc, &metrics, "STATUS_ONE\n");
    try std.testing.expect(try transcript_store.dropEntriesAtomic(&runtime, alloc, &.{line}));
    try expectReplaceLeavesTail(&runtime, "EARLIER_LINE");
}

test "Esc's Cancelling line becomes Cancelled in place once the cancel is saved, wherever later lines put it (D108)" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    try runtime.writeTranscript(alloc, &metrics, "KEPT_PART\n", true);
    const line = try runtime.writeTurnCancelling(alloc, &metrics, .ask);
    {
        var source = try runtime.prepareTranscriptSource(alloc, null);
        defer source.deinit(alloc);
        // `tests/tla/recovery/Resume.tla` ShownCancelKept: no "Cancelled"
        // before the cancel's mark is synced.
        try std.testing.expect(std.mem.find(u8, source.bytes, "Cancelling") != null);
        try std.testing.expect(std.mem.find(u8, source.bytes, "Cancelled") == null);
    }
    try runtime.finishTurnCancelling(alloc, &metrics, line, .ask);
    {
        var source = try runtime.prepareTranscriptSource(alloc, null);
        defer source.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, source.bytes, "Cancelling") == null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source.bytes, "Cancelled"));
    }

    // A line that came after "Cancelling" stays below it, and "Cancelled"
    // takes the Cancelling line's own place.
    var later: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
    defer later.deinit(alloc);
    var later_metrics = Metrics{};
    const later_line = try later.writeTurnCancelling(alloc, &later_metrics, .ask);
    try later.writeTranscript(alloc, &later_metrics, "LATER_LINE\n", true);
    try later.finishTurnCancelling(alloc, &later_metrics, later_line, .ask);
    var source = try later.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    const later_at = std.mem.find(u8, source.bytes, "LATER_LINE").?;
    const cancelled_at = std.mem.find(u8, source.bytes, "Cancelled").?;
    try std.testing.expect(cancelled_at < later_at);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Cancelling") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source.bytes, "Cancelled"));
    // One cancel asks what fx can do differently once, on its own line.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source.bytes, "What can fx do differently?"));
    try std.testing.expect(std.mem.find(u8, source.bytes, "What can fx do differently?").? < later_at);

    // When the line is gone, as after a clear, "Cancelled" goes below.
    var cleared: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 }, .owned_top_row = 1 };
    defer cleared.deinit(alloc);
    var cleared_metrics = Metrics{};
    const cleared_line = try cleared.writeTurnCancelling(alloc, &cleared_metrics, .ask);
    cleared.clearTranscript(alloc);
    try cleared.finishTurnCancelling(alloc, &cleared_metrics, cleared_line, .ask);
    var cleared_source = try cleared.prepareTranscriptSource(alloc, null);
    defer cleared_source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, cleared_source.bytes, "Cancelled"));
    try std.testing.expect(std.mem.find(u8, cleared_source.bytes, "Cancelling") == null);
}

test "a call's Ctrl+O line that comes after the turn's Cancelled line goes above it, and the inline rows stay" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{
        .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    const call_line = struct {
        fn of(body: []const u8) types.SemanticNotice {
            return .{ .topic = "model call", .tone = .@"error", .body = body, .visibility = .full_only, .of_stopped_turn = true };
        }
    }.of;

    try runtime.writeTranscript(alloc, &metrics, "KEPT_PART\n", true);
    // Esc writes the turn's end at once; the calls it stopped settle after.
    try runtime.writeTurnCancellation(alloc, &metrics, true, .ask);
    try runtime.writeNotice(alloc, &metrics, call_line("FAILED_CALL_LINE"), true);
    try runtime.writeNotice(alloc, &metrics, call_line("STOPPED_CALL_LINE"), true);

    // The same lines appended after the turn's end draw the same rows
    // inline: a line shown only in Ctrl+O draws none.
    var appended: TranscriptRuntime = .{
        .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 },
        .owned_top_row = 1,
    };
    defer appended.deinit(alloc);
    var appended_metrics = Metrics{};
    try appended.writeTranscript(alloc, &appended_metrics, "KEPT_PART\n", true);
    try appended.writeTurnCancellation(alloc, &appended_metrics, true, .ask);
    _ = try appended.appendSemanticNotice(alloc, call_line("FAILED_CALL_LINE"));
    _ = try appended.appendSemanticNotice(alloc, call_line("STOPPED_CALL_LINE"));
    var inline_appended = try appended.prepareTranscriptSource(alloc, null);
    defer inline_appended.deinit(alloc);
    var inline_moved = try runtime.prepareTranscriptSource(alloc, null);
    defer inline_moved.deinit(alloc);
    try std.testing.expectEqualStrings(inline_appended.bytes, inline_moved.bytes);
    const entries = runtime.notebook.entries.items;
    try std.testing.expectEqual(@as(usize, 4), entries.len);
    try std.testing.expectEqualStrings("FAILED_CALL_LINE", entries[1].semantic_notice.body);
    try std.testing.expectEqualStrings("STOPPED_CALL_LINE", entries[2].semantic_notice.body);
    try std.testing.expectEqual(RawEntryClass.turn_cancellation, entries[3].raw_bytes.class);

    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, 80, 20, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    const failed_at = std.mem.find(u8, full, "FAILED_CALL_LINE") orelse return error.TestExpectedCallLine;
    const stopped_at = std.mem.find(u8, full, "STOPPED_CALL_LINE") orelse return error.TestExpectedCallLine;
    const cancelled_at = std.mem.find(u8, full, "Cancelled") orelse return error.TestExpectedCancelledLine;
    try std.testing.expect(failed_at < stopped_at and stopped_at < cancelled_at);

    // A line shown inline keeps its place after the turn's end.
    try runtime.writeNotice(alloc, &metrics, .{ .topic = "system", .tone = .information, .body = "INLINE_NOTICE" }, true);
    try std.testing.expect(runtime.notebook.entries.items[4] == .semantic_notice);
}

test "a Ctrl+O line that a later command writes stays below the stopped turn's Cancelled line" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{
        .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};

    try runtime.writeTranscript(alloc, &metrics, "KEPT_PART\n", true);
    try runtime.writeTurnCancellation(alloc, &metrics, true, .ask);
    // After the turn ended, `/skills` reports a skill it skipped. The
    // warning shows only in Ctrl+O, and it is not the stopped turn's.
    try runtime.writeNotice(alloc, &metrics, .{ .topic = "skills", .tone = .warning, .body = "SKILLS_WARNING", .visibility = .full_only }, true);

    const entries = runtime.notebook.entries.items;
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqual(RawEntryClass.turn_cancellation, entries[1].raw_bytes.class);
    try std.testing.expectEqualStrings("SKILLS_WARNING", entries[2].semantic_notice.body);

    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, 80, 20, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    const cancelled_at = std.mem.find(u8, full, "Cancelled") orelse return error.TestExpectedCancelledLine;
    const warning_at = std.mem.find(u8, full, "SKILLS_WARNING") orelse return error.TestExpectedWarning;
    try std.testing.expect(cancelled_at < warning_at);
}

test "a stopped turn's call line that settles after a command's notices still goes above the turn's Cancelled line, and the inline rows stay" {
    const alloc = std.testing.allocator;
    const layout: Layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 };
    const inline_notice: types.SemanticNotice = .{ .topic = "system", .tone = .information, .body = "INLINE_NOTICE" };
    const warning: types.SemanticNotice = .{ .topic = "skills", .tone = .warning, .body = "SKILLS_WARNING", .visibility = .full_only };
    const call_line: types.SemanticNotice = .{ .topic = "model call", .tone = .@"error", .body = "STOPPED_CALL_LINE", .visibility = .full_only, .of_stopped_turn = true };

    var runtime: TranscriptRuntime = .{ .layout = layout, .owned_top_row = 1 };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    try runtime.writeTranscript(alloc, &metrics, "KEPT_PART\n", true);
    try runtime.writeTurnCancellation(alloc, &metrics, true, .ask);
    // A command runs while the stopped call is still being cut off.
    try runtime.writeNotice(alloc, &metrics, inline_notice, true);
    try runtime.writeNotice(alloc, &metrics, warning, true);
    try runtime.writeNotice(alloc, &metrics, call_line, true);

    var appended: TranscriptRuntime = .{ .layout = layout, .owned_top_row = 1 };
    defer appended.deinit(alloc);
    var appended_metrics = Metrics{};
    try appended.writeTranscript(alloc, &appended_metrics, "KEPT_PART\n", true);
    try appended.writeTurnCancellation(alloc, &appended_metrics, true, .ask);
    _ = try appended.appendSemanticNotice(alloc, inline_notice);
    _ = try appended.appendSemanticNotice(alloc, warning);
    _ = try appended.appendSemanticNotice(alloc, call_line);
    var inline_appended = try appended.prepareTranscriptSource(alloc, null);
    defer inline_appended.deinit(alloc);
    var inline_moved = try runtime.prepareTranscriptSource(alloc, null);
    defer inline_moved.deinit(alloc);
    try std.testing.expectEqualStrings(inline_appended.bytes, inline_moved.bytes);

    const entries = runtime.notebook.entries.items;
    try std.testing.expectEqual(@as(usize, 5), entries.len);
    try std.testing.expectEqualStrings("STOPPED_CALL_LINE", entries[1].semantic_notice.body);
    try std.testing.expectEqual(RawEntryClass.turn_cancellation, entries[2].raw_bytes.class);
    try std.testing.expectEqualStrings("INLINE_NOTICE", entries[3].semantic_notice.body);
    try std.testing.expectEqualStrings("SKILLS_WARNING", entries[4].semantic_notice.body);

    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, 80, 20, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    const call_at = std.mem.find(u8, full, "STOPPED_CALL_LINE") orelse return error.TestExpectedCallLine;
    const cancelled_at = std.mem.find(u8, full, "Cancelled") orelse return error.TestExpectedCancelledLine;
    const warning_at = std.mem.find(u8, full, "SKILLS_WARNING") orelse return error.TestExpectedWarning;
    try std.testing.expect(call_at < cancelled_at and cancelled_at < warning_at);

    // A turn's text after its end, as a next turn's, is where a stopped
    // turn's line no longer goes: it shows where it came.
    try runtime.writeTranscript(alloc, &metrics, "NEXT_TURN\n", true);
    try runtime.writeNotice(alloc, &metrics, call_line, true);
    try std.testing.expectEqualStrings("STOPPED_CALL_LINE", runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].semantic_notice.body);
}

const RecordedWriteToolDetailFixture = struct {
    entry_id: u32,
    tool_name: []const u8,
    arguments_json: []const u8,
    result: []const u8,
    result_handle: []const u8,
    turn_id: u64,
    call_id: []const u8,
    command_output_entry_id: u32,
};

fn appendRecordedWriteToolDetailFixture(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    fixture: RecordedWriteToolDetailFixture,
) !void {
    var detail: ToolDetailRecord = .{
        .entry_id = fixture.entry_id,
        .tool_name = try alloc.dupe(u8, fixture.tool_name),
    };
    errdefer detail.deinit(alloc);
    detail.arguments_json = try alloc.dupe(u8, fixture.arguments_json);
    detail.result = try alloc.dupe(u8, fixture.result);
    detail.result_handle = try alloc.dupe(u8, fixture.result_handle);
    detail.outcome = .completed;
    const lifecycle_call_id = try alloc.dupe(u8, fixture.call_id);
    detail.lifecycle_id = .{
        .turn_id = fixture.turn_id,
        .call_id = lifecycle_call_id,
    };
    detail.command_output_entry_id = fixture.command_output_entry_id;
    try runtime.notebook.tool_details.append(alloc, detail);
}

fn expectRecordedWriteToolDetailFixture(
    runtime: *const TranscriptRuntime,
    fixture: RecordedWriteToolDetailFixture,
) !void {
    const detail = runtime.toolDetailForEntry(fixture.entry_id);
    try std.testing.expect(detail != null);
    try std.testing.expectEqualStrings(fixture.tool_name, detail.?.tool_name);
    try std.testing.expectEqualStrings(fixture.arguments_json, detail.?.arguments_json.?);
    try std.testing.expectEqualStrings(fixture.result, detail.?.result.?);
    try std.testing.expectEqualStrings(fixture.result_handle, detail.?.result_handle.?);
    try std.testing.expectEqual(types.ToolOutcomeKind.completed, detail.?.outcome.?);
    try std.testing.expectEqual(fixture.turn_id, detail.?.lifecycle_id.?.turn_id);
    try std.testing.expectEqualStrings(fixture.call_id, detail.?.lifecycle_id.?.call_id);
    try std.testing.expectEqual(fixture.command_output_entry_id, detail.?.command_output_entry_id.?);
}

fn appendOwnedToolDetail(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    entry_id: u32,
    tool_name: []const u8,
) !void {
    var detail: ToolDetailRecord = .{
        .entry_id = entry_id,
        .tool_name = try alloc.dupe(u8, tool_name),
    };
    errdefer detail.deinit(alloc);
    try runtime.notebook.tool_details.append(alloc, detail);
}

test "historical tool detail insertion preserves entry id order" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    for ([_]u32{ 30, 10, 20 }) |entry_id| {
        try runtime.attachHistoricalToolDetail(
            alloc,
            entry_id,
            .{
                .id = "call",
                .name = "read_file",
                .arguments_json = "{}",
            },
            .read,
            .{
                .tool_call_id = @constCast("call"),
                .tool_name = @constCast("read_file"),
                .status = .success,
                .output = @constCast("result"),
                .output_bytes = 6,
                .stored_output_bytes = 6,
            },
        );
    }

    try std.testing.expectEqual(@as(usize, 3), runtime.notebook.tool_details.items.len);
    try std.testing.expectEqual(@as(u32, 10), runtime.notebook.tool_details.items[0].entry_id);
    try std.testing.expectEqual(@as(u32, 20), runtime.notebook.tool_details.items[1].entry_id);
    try std.testing.expectEqual(@as(u32, 30), runtime.notebook.tool_details.items[2].entry_id);
    try std.testing.expect(runtime.toolDetailForEntry(9) == null);
    try std.testing.expectEqual(@as(u32, 10), runtime.toolDetailForEntry(10).?.entry_id);
    try std.testing.expectEqual(@as(u32, 20), runtime.toolDetailForEntry(20).?.entry_id);
    try std.testing.expectEqual(@as(u32, 30), runtime.toolDetailForEntry(30).?.entry_id);
    try std.testing.expect(runtime.toolDetailForEntry(31) == null);

    try runtime.attachHistoricalToolDetail(
        alloc,
        20,
        .{
            .id = "updated-call",
            .name = "glob_files",
            .arguments_json = "{\"path\":\"src\"}",
        },
        .list,
        .{
            .tool_call_id = @constCast("updated-call"),
            .tool_name = @constCast("glob_files"),
            .status = .success,
            .output = @constCast("updated result"),
            .output_bytes = 14,
            .stored_output_bytes = 14,
        },
    );
    try std.testing.expectEqual(@as(usize, 3), runtime.notebook.tool_details.items.len);
    const updated = runtime.toolDetailForEntry(20).?;
    try std.testing.expectEqualStrings("glob_files", updated.tool_name);
    try std.testing.expectEqualStrings("{\"path\":\"src\"}", updated.arguments_json.?);
    try std.testing.expectEqualStrings("updated result", updated.result.?);
}

test "tool detail pruning preserves retained payload order and capacity" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    try appendOwnedToolDetail(&runtime, alloc, 1, "first");
    try appendOwnedToolDetail(&runtime, alloc, 2, "second");
    try appendOwnedToolDetail(&runtime, alloc, 3, "third");
    try appendOwnedToolDetail(&runtime, alloc, 4, "fourth");
    try appendOwnedToolDetail(&runtime, alloc, 5, "fifth");
    const initial_capacity = runtime.notebook.tool_details.capacity;

    var retained_entry_ids: transcript_store.EntryIdSet = .empty;
    defer retained_entry_ids.deinit(alloc);
    try retained_entry_ids.put(alloc, 2, {});
    try retained_entry_ids.put(alloc, 4, {});

    runtime.pruneToolDetailsForRetainedEntries(alloc, &retained_entry_ids);

    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.tool_details.items.len);
    try std.testing.expectEqual(initial_capacity, runtime.notebook.tool_details.capacity);
    try std.testing.expectEqual(@as(u32, 2), runtime.notebook.tool_details.items[0].entry_id);
    try std.testing.expectEqualStrings("second", runtime.notebook.tool_details.items[0].tool_name);
    try std.testing.expectEqual(@as(u32, 4), runtime.notebook.tool_details.items[1].entry_id);
    try std.testing.expectEqualStrings("fourth", runtime.notebook.tool_details.items[1].tool_name);
}

test "tool detail pruning stays bounded at fifty thousand records" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const detail_count = 50_000;
    try runtime.notebook.tool_details.ensureTotalCapacity(alloc, detail_count);

    var retained_entry_ids: transcript_store.EntryIdSet = .empty;
    defer retained_entry_ids.deinit(alloc);
    try retained_entry_ids.ensureTotalCapacity(alloc, detail_count / 2);

    for (0..detail_count) |index| {
        const entry_id: u32 = @intCast(index + 1);
        try appendOwnedToolDetail(&runtime, alloc, entry_id, "read_file");
        if (index % 2 == 0) {
            retained_entry_ids.putAssumeCapacity(entry_id, {});
        }
    }

    const lookup_started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    for (0..detail_count) |index| {
        const entry_id: u32 = @intCast(index + 1);
        try std.testing.expect(runtime.toolDetailForEntry(entry_id) != null);
    }
    try std.testing.expect(runtime.toolDetailForEntry(
        @as(u32, @intCast(detail_count + 1)),
    ) == null);
    const lookup_elapsed_ms = lookup_started.durationTo(
        std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake),
    ).raw.toMilliseconds();
    try std.testing.expect(lookup_elapsed_ms < 1_000);

    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    runtime.pruneToolDetailsForRetainedEntries(alloc, &retained_entry_ids);
    const elapsed_ms = started.durationTo(
        std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake),
    ).raw.toMilliseconds();

    try std.testing.expect(elapsed_ms < 1_000);
    try std.testing.expectEqual(detail_count / 2, runtime.notebook.tool_details.items.len);
    for (runtime.notebook.tool_details.items, 0..) |detail, index| {
        try std.testing.expectEqual(@as(u32, @intCast(index * 2 + 1)), detail.entry_id);
        try std.testing.expectEqualStrings("read_file", detail.tool_name);
    }
}

test "context notices stay canonical and ordered across compact and full projections" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 24, 20) };
    defer runtime.deinit(alloc);
    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "context",
        .tone = .warning,
        .body = "context-first",
        .visibility = .full_only,
    });
    try std.testing.expectEqualStrings("", runtime.notebook.transcript.items);
    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "system",
        .tone = .information,
        .body = "ordinary-system",
    });
    const compact_before_open = try alloc.dupe(u8, runtime.notebook.transcript.items);
    defer alloc.free(compact_before_open);
    try std.testing.expect(std.mem.find(u8, compact_before_open, "context-first") == null);
    try std.testing.expect(std.mem.find(u8, compact_before_open, "ordinary-system") != null);

    try std.testing.expect(runtime.setTranscriptPresentationDepth(.full));
    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "context",
        .tone = .warning,
        .body = "context-second",
        .visibility = .full_only,
    });
    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "system",
        .tone = .@"error",
        .body = "ordinary-error",
    });
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "context-first") == null);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "context-second") == null);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "ordinary-system") != null);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "ordinary-error") != null);
    const compact_while_open = try alloc.dupe(u8, runtime.notebook.transcript.items);
    defer alloc.free(compact_while_open);

    try std.testing.expectEqual(@as(usize, 4), runtime.notebook.entries.items.len);
    try std.testing.expect(runtime.notebook.entries.items[0] == .semantic_notice);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, runtime.notebook.entries.items[0].semantic_notice.visibility);
    try std.testing.expectEqualStrings("context-first", runtime.notebook.entries.items[0].semantic_notice.body);
    try std.testing.expect(runtime.notebook.entries.items[1] == .semantic_notice);
    try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, runtime.notebook.entries.items[1].semantic_notice.visibility);
    try std.testing.expectEqualStrings("ordinary-system", runtime.notebook.entries.items[1].semantic_notice.body);
    try std.testing.expect(runtime.notebook.entries.items[2] == .semantic_notice);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, runtime.notebook.entries.items[2].semantic_notice.visibility);
    try std.testing.expectEqualStrings("context-second", runtime.notebook.entries.items[2].semantic_notice.body);
    try std.testing.expect(runtime.notebook.entries.items[3] == .semantic_notice);
    try std.testing.expectEqual(types.NoticeTone.@"error", runtime.notebook.entries.items[3].semantic_notice.tone);

    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, runtime.layout.cols, 64, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    const first_pos = std.mem.find(u8, full, "context-first") orelse
        return error.MissingFirstContextNotice;
    const system_pos = std.mem.find(u8, full, "ordinary-system") orelse
        return error.MissingOrdinarySystemNotice;
    const second_pos = std.mem.find(u8, full, "context-second") orelse
        return error.MissingSecondContextNotice;
    const error_pos = std.mem.find(u8, full, "ordinary-error") orelse
        return error.MissingOrdinaryErrorNotice;
    try std.testing.expect(first_pos < system_pos);
    try std.testing.expect(system_pos < second_pos);
    try std.testing.expect(second_pos < error_pos);

    try std.testing.expect(runtime.setTranscriptPresentationDepth(.inline_mode));
    try std.testing.expect(!runtime.fullTranscriptActive());
    try std.testing.expectEqualStrings(compact_while_open, runtime.notebook.transcript.items);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "context-first") == null);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "context-second") == null);
}

fn checkContextNoticeAllocationFailures(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(40, 12, 8) };
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "visible-before\n",
        .subagent_status,
    );
    runtime.render_requests.clearReason(.transcript);
    runtime.transcript_band_dirty = false;

    const next_entry_id_before = runtime.notebook.next_entry_id;
    const cursor_row_before = runtime.cursor_row;
    const cursor_col_before = runtime.cursor_col;
    _ = transcript_store.appendSemanticNoticeAtomic(
        &runtime,
        alloc,
        .{
            .topic = "context",
            .tone = .warning,
            .body = "hidden-context",
            .visibility = .full_only,
        },
    ) catch |err| {
        try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
        try std.testing.expectEqual(RawEntryClass.subagent_status, runtime.notebook.entries.items[0].raw_bytes.class);
        try std.testing.expectEqualStrings("visible-before\n", runtime.notebook.entries.items[0].raw_bytes.bytes);
        try std.testing.expectEqualStrings("visible-before\n", runtime.notebook.transcript.items);
        try std.testing.expectEqual(next_entry_id_before, runtime.notebook.next_entry_id);
        try std.testing.expectEqual(cursor_row_before, runtime.cursor_row);
        try std.testing.expectEqual(cursor_col_before, runtime.cursor_col);
        try std.testing.expect(!runtime.render_requests.hasReason(.transcript));
        try std.testing.expect(!runtime.transcript_band_dirty);
        return err;
    };

    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.entries.items.len);
    try std.testing.expect(runtime.notebook.entries.items[1] == .semantic_notice);
    try std.testing.expectEqualStrings("context", runtime.notebook.entries.items[1].semantic_notice.topic);
    try std.testing.expectEqualStrings("hidden-context", runtime.notebook.entries.items[1].semantic_notice.body);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, runtime.notebook.entries.items[1].semantic_notice.visibility);
    try std.testing.expectEqualStrings("visible-before\n", runtime.notebook.transcript.items);
    try std.testing.expect(runtime.render_requests.hasReason(.transcript));
    try std.testing.expect(runtime.transcript_band_dirty);
}

test "context notice admission is atomic across entry cache and retention allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkContextNoticeAllocationFailures,
        .{},
    );
}

test "repeated recorded mutations keep tool detail capacity bounded" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 12, 8) };
    defer runtime.deinit(alloc);

    const fixture: RecordedWriteToolDetailFixture = .{
        .entry_id = 1,
        .tool_name = "run_command",
        .arguments_json = "{\"command\":\"pwd\"}",
        .result = "workspace",
        .result_handle = "command-output.txt",
        .turn_id = 1,
        .call_id = "bounded-tool-detail",
        .command_output_entry_id = 1,
    };
    try appendRecordedWriteToolDetailFixture(&runtime, alloc, fixture);
    const initial_capacity = runtime.notebook.tool_details.capacity;
    var metrics = Metrics{};

    for (0..4) |_| {
        try runtime.writeTranscriptClassified(
            alloc,
            &metrics,
            "recorded\n",
            true,
            .subagent_status,
        );
    }

    try std.testing.expect(runtime.notebook.tool_details.capacity <= initial_capacity);
    try expectRecordedWriteToolDetailFixture(&runtime, fixture);
}

const RecordedCommandOutputAtomicFixture = struct {
    lifecycle_id: types.ToolLifecycleId,
    status_entry_id: u32,
};

fn setupRecordedCommandOutputAtomicFixture(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
) !RecordedCommandOutputAtomicFixture {
    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 71,
        .call_id = "atomic-command-output",
    };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = lifecycle_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf atomic\"}",
    } });
    const status_entry_id = runtime.toolActivityRecord(lifecycle_id).?.entry_id;
    runtime.full_transcript.depth = .full;
    runtime.full_transcript.scroll_rows = 3;
    runtime.full_transcript.follow_tail = false;
    runtime.full_transcript.anchor_entry_id = status_entry_id;
    runtime.full_transcript.anchor_pending = true;
    runtime.render_requests.clearReason(.transcript);
    runtime.transcript_band_dirty = false;
    return .{
        .lifecycle_id = lifecycle_id,
        .status_entry_id = status_entry_id,
    };
}

fn expectRecordedCommandOutputAnchor(
    runtime: *const TranscriptRuntime,
    entry_id: u32,
) !void {
    try std.testing.expect(runtime.full_transcript.depth.active());
    try std.testing.expectEqual(@as(u32, 3), runtime.full_transcript.scroll_rows);
    try std.testing.expect(!runtime.full_transcript.follow_tail);
    try std.testing.expectEqual(entry_id, runtime.full_transcript.anchor_entry_id.?);
    try std.testing.expect(runtime.full_transcript.anchor_pending);
}

test "visible recorded command output preserves a capped canonical anchor without pruning" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    const status_entry_id = try transcript_store.appendPinnedToolStatusAtomic(
        &runtime,
        alloc,
        "canonical command status prefix extends beyond the capped cache\nretained status tail\n",
    );
    var metrics: Metrics = .{};
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try std.testing.expect(committed_source.recorded_entries_authoritative);
    try std.testing.expect(committed_source.bytes.len > runtime.notebook.transcript.items.len);
    var committed_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer committed_prepared_source.deinit(alloc);
    var committed_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &committed_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer committed_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        committed_prepared.selection,
        preparedVisualOffsetForTest(&committed_prepared),
        committed_prepared.cursor.cursor_row,
        committed_prepared.cursor.cursor_col,
        1,
    );
    const committed_diagnostic = runtime.transcriptCommitDiagnostic();

    const styles = commandOutputAnsiTestStyles();

    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "visible\n",
        true,
    );

    try std.testing.expectEqualDeep(
        committed_diagnostic,
        runtime.transcriptCommitDiagnostic(),
    );
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(status_entry_id, runtime.notebook.entries.items[0].id());
    try std.testing.expect(runtime.notebook.entries.items[0].raw_bytes.lifecycle_pinned);
    try std.testing.expectEqual(RawEntryClass.command_output, runtime.notebook.entries.items[1].raw_bytes.class);
    try std.testing.expectEqualStrings(
        "\x1b[2m│ visible\x1b[0m",
        runtime.notebook.entries.items[1].raw_bytes.bytes,
    );
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 1), block.total_lines);
    try std.testing.expectEqual(@as(usize, 1), block.lines.items.len);
    try std.testing.expectEqual(@as(usize, 1), block.live_entry_ids.items.len);
    try std.testing.expectEqual(runtime.notebook.entries.items[1].id(), block.live_entry_ids.items[0]);
    var appended_source = try runtime.prepareTranscriptSource(alloc, null);
    defer appended_source.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(
        u8,
        appended_source.bytes,
        committed_source.bytes,
    ));
}

test "visible recorded command output survives consolidation" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);

    const fixture = try setupRecordedCommandOutputAtomicFixture(&runtime, alloc);
    var metrics: Metrics = .{};
    const styles = commandOutputAnsiTestStyles();

    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        fixture.lifecycle_id,
        .stdout,
        "visible\n",
        true,
    );
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items[0].lines.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items[0].live_entry_ids.items.len);
    const live_entry_id = runtime.notebook.command_output_blocks.items[0].live_entry_ids.items[0];
    runtime.full_transcript.anchor_entry_id = live_entry_id;

    try runtime.flushCommandOutputSummaryForLifecycle(
        alloc,
        &metrics,
        styles,
        fixture.lifecycle_id,
        true,
    );

    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 0), block.live_entry_ids.items.len);
    try std.testing.expectEqualSlices(u32, &.{live_entry_id}, block.source_entry_ids.items);
    try std.testing.expectEqual(live_entry_id, block.entry_id.?);
    try std.testing.expectEqual(
        live_entry_id,
        runtime.toolDetailForEntry(fixture.status_entry_id).?.command_output_entry_id.?,
    );
    try std.testing.expectEqual(live_entry_id, runtime.fullTranscriptAnchorEntryId().?);

    var consolidated_source = try runtime.prepareTranscriptSource(alloc, null);
    defer consolidated_source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, consolidated_source.bytes, "visible"));

    runtime.setCommandOutputRenderPolicy(styles);
    _ = try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc);
    var synchronized_source = try runtime.prepareTranscriptSource(alloc, null);
    defer synchronized_source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, synchronized_source.bytes, "visible"));

    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const projected = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, runtime.layout.cols, 32, 0, std.math.maxInt(usize), null);
    defer alloc.free(projected);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, projected, "visible"));
}

test "a window drop retargets a finished command to the first entry it still shows a line on" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const dropped = try runtime.appendRawTranscriptEntryClassified(alloc, "│ dropped\n", .command_output);
    const kept = try runtime.appendRawTranscriptEntryClassified(alloc, "│ kept\n", .command_output);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "│ later\n", .command_output);
    try runtime.notebook.command_output_blocks.append(alloc, .{ .entry_id = dropped, .total_lines = 2 });
    const block = &runtime.notebook.command_output_blocks.items[0];
    // Only the lines name the kept entries.
    try block.source_entry_ids.append(alloc, dropped);
    for ([_]u32{ dropped, kept }, 0..) |id, record| {
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = try alloc.dupe(u8, "line"),
            .record_ordinal = record,
            .entry_id = id,
        });
    }
    block.retained_text_bytes = 2 * "line".len;
    runtime.notebook.derived.settle();

    try std.testing.expect(try transcript_store.dropEntriesAtomic(&runtime, alloc, &.{dropped}));
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(kept, runtime.notebook.command_output_blocks.items[0].entry_id.?);
}

test "retention capped command output retargets a missing source anchor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const missing_entry_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "│ pruned\n",
        .command_output,
    );
    const retained_entry_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "│ retained\n",
        .command_output,
    );
    try runtime.notebook.command_output_blocks.append(alloc, .{ .total_lines = 2 });
    try runtime.notebook.command_output_blocks.items[0].live_entry_ids.append(alloc, missing_entry_id);
    try runtime.notebook.command_output_blocks.items[0].live_entry_ids.append(alloc, retained_entry_id);
    runtime.notebook.command_output_display.open_command_block = 0;
    runtime.full_transcript.depth = .full;
    runtime.full_transcript.anchor_entry_id = missing_entry_id;
    try removeRawEntriesForTest(&runtime, alloc, &.{missing_entry_id});

    var metrics: Metrics = .{};
    const styles = commandOutputAnsiTestStyles();
    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

    try std.testing.expectEqual(retained_entry_id, runtime.notebook.command_output_blocks.items[0].entry_id.?);
    try std.testing.expectEqual(retained_entry_id, runtime.fullTranscriptAnchorEntryId().?);
    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const measurement = try full_transcript_screen.measureProjectionForPageCacheInterruptible(
        alloc,
        &projection,
        null,
        runtime.layout.cols,
        null,
        null,
    );
    try std.testing.expect(measurement.total_rows > 0);
}

fn checkVisibleRecordedCommandOutputAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 12, 8),
    };
    defer runtime.deinit(alloc);
    const fixture = try setupRecordedCommandOutputAtomicFixture(&runtime, alloc);

    const transcript_before = try std.testing.allocator.dupe(u8, runtime.notebook.transcript.items);
    defer std.testing.allocator.free(transcript_before);
    const entry_count_before = runtime.notebook.entries.items.len;
    const next_entry_id_before = runtime.notebook.next_entry_id;
    const cursor_row_before = runtime.cursor_row;
    const cursor_col_before = runtime.cursor_col;
    const retained_before = transcript_store.retainedStructuredBytes(&runtime);
    const repaint_count_before = runtime.render_requests.pendingReasonCount();
    var metrics = Metrics{};
    const styles = commandOutputAnsiTestStyles();

    runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        fixture.lifecycle_id,
        .stdout,
        "visible\n",
        true,
    ) catch |err| {
        try std.testing.expectEqual(entry_count_before, runtime.notebook.entries.items.len);
        try std.testing.expectEqual(next_entry_id_before, runtime.notebook.next_entry_id);
        try std.testing.expectEqual(@as(usize, 0), runtime.notebook.command_output_blocks.items.len);
        try std.testing.expect(runtime.notebook.command_output_display.open_command_block == null);
        try std.testing.expectEqualDeep(command_output_runtime.CommandOutputRenderPolicy{}, runtime.command_output_render);
        try std.testing.expectEqualStrings(transcript_before, runtime.notebook.transcript.items);
        try std.testing.expectEqual(cursor_row_before, runtime.cursor_row);
        try std.testing.expectEqual(cursor_col_before, runtime.cursor_col);
        try std.testing.expectEqual(retained_before, transcript_store.retainedStructuredBytes(&runtime));
        try std.testing.expect(runtime.toolDetailForEntry(fixture.status_entry_id).?.command_output_entry_id == null);
        try expectRecordedCommandOutputAnchor(&runtime, fixture.status_entry_id);
        try std.testing.expectEqual(repaint_count_before, runtime.render_requests.pendingReasonCount());
        try std.testing.expect(!runtime.render_requests.hasReason(.transcript));
        try std.testing.expect(!runtime.transcript_band_dirty);
        return err;
    };

    try std.testing.expectEqual(entry_count_before + 1, runtime.notebook.entries.items.len);
    try std.testing.expectEqual(next_entry_id_before +% 1, runtime.notebook.next_entry_id);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expect(command_output_runtime.sameLifecycleId(block.lifecycle_id, fixture.lifecycle_id));
    try std.testing.expectEqual(@as(usize, 1), block.lines.items.len);
    try std.testing.expectEqual(command_output_content.Stream.stdout, block.lines.items[0].stream);
    try std.testing.expectEqualStrings("visible", block.lines.items[0].text);
    try std.testing.expectEqual(@as(usize, 1), block.live_entry_ids.items.len);
    try std.testing.expectEqual(runtime.notebook.entries.items[entry_count_before].id(), block.live_entry_ids.items[0]);
    try std.testing.expectEqual(RawEntryClass.command_output, runtime.notebook.entries.items[entry_count_before].raw_bytes.class);
    try std.testing.expectEqualStrings("\x1b[2m│ visible\x1b[0m", runtime.notebook.entries.items[entry_count_before].raw_bytes.bytes);
    try std.testing.expectEqualDeep(styles, runtime.command_output_render.styles);
    try std.testing.expectEqual(@as(?usize, 0), runtime.notebook.command_output_display.open_command_block);
    try std.testing.expect(runtime.toolDetailForEntry(fixture.status_entry_id).?.command_output_entry_id == null);
    try expectRecordedCommandOutputAnchor(&runtime, fixture.status_entry_id);
    try std.testing.expectEqual(@as(usize, 1), runtime.render_requests.pendingReasonCount());
    try std.testing.expect(runtime.render_requests.hasReason(.transcript));
    try std.testing.expect(runtime.transcript_band_dirty);
}

fn checkVisibleRecordedCommandOutputAllocationFailures(alloc: Allocator) !void {
    return checkVisibleRecordedCommandOutputAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "visible recorded command output admission is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkVisibleRecordedCommandOutputAllocationFailures,
        .{},
    );
}

fn expectCommandOutputBlocksEqual(
    expected: []const command_output_runtime.CommandOutputBlock,
    actual: []const command_output_runtime.CommandOutputBlock,
) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try std.testing.expectEqual(want.entry_id, got.entry_id);
        try std.testing.expectEqualDeep(want.lifecycle_id, got.lifecycle_id);
        try std.testing.expectEqual(want.total_lines, got.total_lines);
        try std.testing.expectEqual(want.retained_text_bytes, got.retained_text_bytes);
        for (want.decoders, got.decoders) |want_decoder, got_decoder| {
            try std.testing.expectEqual(want_decoder.utf8_pending_len, got_decoder.utf8_pending_len);
            try std.testing.expectEqualSlices(
                u8,
                want_decoder.utf8_pending[0..want_decoder.utf8_pending_len],
                got_decoder.utf8_pending[0..got_decoder.utf8_pending_len],
            );
            try std.testing.expectEqual(want_decoder.pending_cr, got_decoder.pending_cr);
            try std.testing.expectEqual(want_decoder.escape_state, got_decoder.escape_state);
            try std.testing.expectEqual(want_decoder.escape_len, got_decoder.escape_len);
            try std.testing.expectEqualSlices(
                u8,
                want_decoder.escape_bytes[0..want_decoder.escape_len],
                got_decoder.escape_bytes[0..got_decoder.escape_len],
            );
            try std.testing.expectEqual(want_decoder.escape_overflow, got_decoder.escape_overflow);
        }
        try std.testing.expectEqualDeep(want.open_line_indices, got.open_line_indices);
        try std.testing.expectEqualDeep(want.overflow_open_records, got.overflow_open_records);
        try std.testing.expectEqualDeep(want.overflow_record_visible, got.overflow_record_visible);
        try std.testing.expectEqual(want.retention_overflow, got.retention_overflow);
        try std.testing.expectEqual(want.tail_trimmed, got.tail_trimmed);
        try std.testing.expectEqual(want.overflow_line_index, got.overflow_line_index);
        try std.testing.expectEqual(want.entries_stale, got.entries_stale);
        try std.testing.expectEqual(want.override_relevance, got.override_relevance);
        try std.testing.expectEqual(want.entry_id_order, got.entry_id_order);
        try std.testing.expectEqualSlices(u32, want.live_entry_ids.items, got.live_entry_ids.items);
        try std.testing.expectEqualSlices(u32, want.source_entry_ids.items, got.source_entry_ids.items);
        try std.testing.expectEqual(want.lines.items.len, got.lines.items.len);
        for (want.lines.items, got.lines.items) |want_line, got_line| {
            try std.testing.expectEqual(want_line.stream, got_line.stream);
            try std.testing.expectEqualStrings(want_line.text, got_line.text);
            try std.testing.expectEqual(want_line.record_ordinal, got_line.record_ordinal);
            try std.testing.expectEqual(want_line.entry_id, got_line.entry_id);
            try std.testing.expectEqual(want_line.terminated, got_line.terminated);
            try std.testing.expectEqual(want_line.visible, got_line.visible);
        }
    }
}

fn checkRecordedAppendInPlaceAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 12, 8) };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    const styles = commandOutputAnsiTestStyles();
    const lifecycle = lifecycleId(1, "in-place-append");
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = lifecycle,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf atomic\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        lifecycle,
        .stdout,
        "first\nsecond\n",
        true,
    );
    runtime.notebook.command_output_display = .{ .open_block = 0, .open_command_block = 0 };
    runtime.notebook.replaceable_last_line = true;
    runtime.notebook.replaceable_start = 3;

    var source = try prepareRetentionSourceForTest(&runtime, alloc);
    defer source.deinit(alloc);
    const flow_bytes = try alloc.dupe(u8, source.bytes);
    var flow_handed = false;
    errdefer if (!flow_handed) alloc.free(flow_bytes);
    var identity = try source_preparation.RetentionIdentity.capture(&runtime, alloc, &source);
    var identity_handed = false;
    errdefer if (!identity_handed) identity.deinit(alloc);
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .normal_buffer_recovery_pending = false,
        .flow = flow_bytes,
        .retention_identity = identity,
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = if (source.transcript_visual_row_offsets.len > 0)
            source.transcript_visual_row_offsets[source.transcript_visual_row_offsets.len - 1]
        else
            0,
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = 8, .partial_skip_rows = 0, .line_count = 1 },
        .cursor_row = 1,
        .cursor_col = 1,
        .occupied_last_row = 1,
        .occupied_last_row_blank = false,
        .layout_id = 0,
    } };
    flow_handed = true;
    identity_handed = true;
    runtime.notebook.derived.floors.note(0);

    const floors_before = runtime.notebook.derived.currentFloors();
    const display_before = runtime.notebook.command_output_display;
    const next_entry_id_before = runtime.notebook.next_entry_id;
    const replaceable_last_before = runtime.notebook.replaceable_last_line;
    const replaceable_start_before = runtime.notebook.replaceable_start;
    var snapshot = try transcript_store.cloneDetachedPresentationState(&runtime, std.testing.allocator);
    defer snapshot.deinit(std.testing.allocator);
    const transcript_before = try std.testing.allocator.dupe(u8, runtime.notebook.transcript.items);
    defer std.testing.allocator.free(transcript_before);
    const rendered_before = try renderEntriesToBytes(std.testing.allocator, runtime.notebook.entries.items, 80);
    defer std.testing.allocator.free(rendered_before);
    const flow_ptr_before = runtime.transcript_commit_state.stable.flow.ptr;
    const flow_before = try std.testing.allocator.dupe(u8, runtime.transcript_commit_state.stable.flow);
    defer std.testing.allocator.free(flow_before);
    const frozen = runtime.borrowedFrozenPrefix();
    const frozen_before = .{ frozen.hits, frozen.misses, frozen.captures };
    const cloned_before = transcript_store.entries_cloned_for_test;

    _ = transcript_store.writeRecordedTranscriptClassifiedAtomic(
        &runtime,
        alloc,
        &metrics,
        "new recorded row\n",
        .unknown_raw,
    ) catch |err| {
        try std.testing.expectEqual(cloned_before, transcript_store.entries_cloned_for_test);
        try std.testing.expectEqualDeep(snapshot.notebook.entries.items, runtime.notebook.entries.items);
        try expectCommandOutputBlocksEqual(snapshot.notebook.command_output_blocks.items, runtime.notebook.command_output_blocks.items);
        try std.testing.expectEqualDeep(snapshot.notebook.tool_details.items, runtime.notebook.tool_details.items);
        try std.testing.expectEqual(floors_before, runtime.notebook.derived.currentFloors());
        try std.testing.expectEqual(display_before, runtime.notebook.command_output_display);
        try std.testing.expectEqual(next_entry_id_before, runtime.notebook.next_entry_id);
        try std.testing.expectEqual(replaceable_last_before, runtime.notebook.replaceable_last_line);
        try std.testing.expectEqual(replaceable_start_before, runtime.notebook.replaceable_start);
        try std.testing.expectEqualStrings(transcript_before, runtime.notebook.transcript.items);
        const rendered_after = try renderEntriesToBytes(std.testing.allocator, runtime.notebook.entries.items, 80);
        defer std.testing.allocator.free(rendered_after);
        try std.testing.expectEqualStrings(rendered_before, rendered_after);
        const frozen_after = .{ frozen.hits, frozen.misses, frozen.captures };
        try std.testing.expectEqual(frozen_before, frozen_after);
        try std.testing.expect(runtime.transcript_commit_state == .stable);
        try std.testing.expectEqual(flow_ptr_before, runtime.transcript_commit_state.stable.flow.ptr);
        try std.testing.expectEqualStrings(flow_before, runtime.transcript_commit_state.stable.flow);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => err,
        };
    };
    try std.testing.expectEqual(cloned_before, transcript_store.entries_cloned_for_test);
    try std.testing.expectEqual(next_entry_id_before + 1, runtime.notebook.next_entry_id);
    try std.testing.expectEqual(next_entry_id_before, runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].raw_bytes.id);
    try std.testing.expect(runtime.transcript_commit_state == .stable);
    try std.testing.expectEqual(flow_ptr_before, runtime.transcript_commit_state.stable.flow.ptr);
}

fn checkRecordedAppendInPlaceAllocationFailures(alloc: Allocator) !void {
    return checkRecordedAppendInPlaceAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "recorded append in place is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkRecordedAppendInPlaceAllocationFailures,
        .{},
    );
}

test "block index keeps surviving duplicate keys visible" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 12, 8) };
    defer runtime.deinit(alloc);
    const lifecycle = lifecycleId(1, "duplicate-command");
    for (0..2) |index| {
        var block = command_output_runtime.CommandOutputBlock{ .entry_id = @intCast(index + 7) };
        block.lifecycle_id = .{
            .turn_id = lifecycle.turn_id,
            .step_id = lifecycle.step_id,
            .call_id = try alloc.dupe(u8, lifecycle.call_id),
        };
        try runtime.notebook.command_output_blocks.append(alloc, block);
    }
    _ = try command_output_runtime.ensureBlockIndex(&runtime, alloc);
    try std.testing.expect(runtime.notebook.command_output_index.duplicate_lifecycles);
    try std.testing.expectEqual(@as(?usize, 1), command_output_runtime.commandOutputBlockIndexForLifecycle(&runtime, lifecycle));
    command_output_runtime.removeCommandOutputBlock(&runtime, alloc, 1);
    try std.testing.expectEqual(@as(?usize, 0), command_output_runtime.commandOutputBlockIndexForLifecycle(&runtime, lifecycle));

    var entries_runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 12, 8) };
    defer entries_runtime.deinit(alloc);
    for (0..2) |_| {
        try entries_runtime.notebook.command_output_blocks.append(alloc, .{ .entry_id = 42 });
    }
    _ = try command_output_runtime.ensureBlockIndex(&entries_runtime, alloc);
    try std.testing.expect(entries_runtime.notebook.command_output_index.duplicate_entries);
    command_output_runtime.removeCommandOutputBlock(&entries_runtime, alloc, 0);
}

test "recorded append at zero columns keeps committed source through the shadow path" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(0, 12, 8) };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "existing row\n", .unknown_raw);
    var source = try prepareRetentionSourceForTest(&runtime, alloc);
    defer source.deinit(alloc);
    const flow = try alloc.dupe(u8, source.bytes);
    var flow_handed = false;
    errdefer if (!flow_handed) alloc.free(flow);
    var identity = try source_preparation.RetentionIdentity.capture(&runtime, alloc, &source);
    var identity_handed = false;
    errdefer if (!identity_handed) identity.deinit(alloc);
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .normal_buffer_recovery_pending = false,
        .flow = flow,
        .retention_identity = identity,
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = 0,
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = 8, .partial_skip_rows = 0, .line_count = 1 },
        .cursor_row = 1,
        .cursor_col = 1,
        .occupied_last_row = 1,
        .occupied_last_row_blank = false,
        .layout_id = 0,
    } };
    flow_handed = true;
    identity_handed = true;
    const cloned_before = transcript_store.entries_cloned_for_test;
    _ = try transcript_store.writeRecordedTranscriptClassifiedAtomic(&runtime, alloc, &metrics, "new row\n", .unknown_raw);
    try std.testing.expectEqual(cloned_before + 1, transcript_store.entries_cloned_for_test);
    try std.testing.expectEqualStrings("existing row\nnew row\n", runtime.notebook.transcript.items);
    var after = try prepareRetentionSourceForTest(&runtime, alloc);
    defer after.deinit(alloc);
    try std.testing.expectEqualStrings(runtime.notebook.transcript.items, after.bytes);
    try std.testing.expect(runtime.transcript_commit_state == .stable);
    try std.testing.expectEqualStrings(flow, runtime.transcript_commit_state.stable.flow);
}

fn checkRecordedCommandOutputConsolidationAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 12, 8),
    };
    defer runtime.deinit(alloc);
    const fixture = try setupRecordedCommandOutputAtomicFixture(&runtime, alloc);
    var metrics = Metrics{};
    const styles = commandOutputAnsiTestStyles();

    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        fixture.lifecycle_id,
        .stdout,
        "one\n",
        true,
    );
    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        fixture.lifecycle_id,
        .stderr,
        "two\n",
        true,
    );

    _ = try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc);

    const first_live_entry_id = runtime.notebook.command_output_blocks.items[0].live_entry_ids.items[0];
    runtime.full_transcript.anchor_entry_id = first_live_entry_id;
    runtime.render_requests.clearReason(.transcript);
    runtime.transcript_band_dirty = false;
    const rendered_before = try renderEntriesToBytes(std.testing.allocator, runtime.notebook.entries.items, 80);
    defer std.testing.allocator.free(rendered_before);
    const transcript_before = try std.testing.allocator.dupe(u8, runtime.notebook.transcript.items);
    defer std.testing.allocator.free(transcript_before);
    const entry_count_before = runtime.notebook.entries.items.len;
    const next_entry_id_before = runtime.notebook.next_entry_id;
    const cursor_row_before = runtime.cursor_row;
    const cursor_col_before = runtime.cursor_col;
    const retained_before = transcript_store.retainedStructuredBytes(&runtime);
    const repaint_count_before = runtime.render_requests.pendingReasonCount();
    const clones_before = transcript_store.entries_cloned_for_test;

    runtime.flushCommandOutputSummaryForLifecycle(
        alloc,
        &metrics,
        styles,
        fixture.lifecycle_id,
        true,
    ) catch |err| {
        const rendered_after_failure = try renderEntriesToBytes(
            std.testing.allocator,
            runtime.notebook.entries.items,
            80,
        );
        defer std.testing.allocator.free(rendered_after_failure);
        try std.testing.expectEqualStrings(rendered_before, rendered_after_failure);
        try std.testing.expectEqualStrings(transcript_before, runtime.notebook.transcript.items);
        try std.testing.expectEqual(entry_count_before, runtime.notebook.entries.items.len);
        try std.testing.expectEqual(next_entry_id_before, runtime.notebook.next_entry_id);
        try std.testing.expectEqual(cursor_row_before, runtime.cursor_row);
        try std.testing.expectEqual(cursor_col_before, runtime.cursor_col);
        try std.testing.expectEqual(retained_before, transcript_store.retainedStructuredBytes(&runtime));
        try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
        const block = runtime.notebook.command_output_blocks.items[0];
        try std.testing.expect(block.entry_id == null);
        try std.testing.expectEqual(@as(usize, 2), block.live_entry_ids.items.len);
        try std.testing.expectEqual(@as(usize, 0), block.source_entry_ids.items.len);
        try std.testing.expectEqual(@as(?usize, 0), runtime.notebook.command_output_display.open_command_block);
        try std.testing.expect(runtime.toolDetailForEntry(fixture.status_entry_id).?.command_output_entry_id == null);
        try expectRecordedCommandOutputAnchor(&runtime, first_live_entry_id);
        try std.testing.expectEqual(repaint_count_before, runtime.render_requests.pendingReasonCount());
        try std.testing.expect(!runtime.render_requests.hasReason(.transcript));
        try std.testing.expect(!runtime.transcript_band_dirty);
        return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => err,
        };
    };

    try std.testing.expectEqual(clones_before, transcript_store.entries_cloned_for_test);
    const rendered_after = try renderEntriesToBytes(std.testing.allocator, runtime.notebook.entries.items, 80);
    defer std.testing.allocator.free(rendered_after);
    try std.testing.expectEqualStrings(rendered_before, rendered_after);
    try std.testing.expectEqual(entry_count_before, runtime.notebook.entries.items.len);
    try std.testing.expectEqual(next_entry_id_before, runtime.notebook.next_entry_id);
    try std.testing.expectEqual(retained_before, transcript_store.retainedStructuredBytes(&runtime));
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expect(block.entry_id != null);
    try std.testing.expectEqual(@as(usize, 0), block.live_entry_ids.items.len);
    try std.testing.expectEqual(@as(usize, 2), block.source_entry_ids.items.len);
    try std.testing.expectEqualStrings("one", block.lines.items[0].text);
    try std.testing.expectEqualStrings("two", block.lines.items[1].text);
    try std.testing.expect(runtime.notebook.command_output_display.open_command_block == null);
    try std.testing.expectEqual(block.entry_id, runtime.toolDetailForEntry(fixture.status_entry_id).?.command_output_entry_id);
    try expectRecordedCommandOutputAnchor(&runtime, first_live_entry_id);
    try std.testing.expectEqual(@as(usize, 1), runtime.render_requests.pendingReasonCount());
    try std.testing.expect(runtime.render_requests.hasReason(.transcript));
    try std.testing.expect(runtime.transcript_band_dirty);
}

fn checkRecordedCommandOutputConsolidationAllocationFailures(alloc: Allocator) !void {
    return checkRecordedCommandOutputConsolidationAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "recorded command output consolidation is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkRecordedCommandOutputConsolidationAllocationFailures,
        .{},
    );
}

test "command output flush falls back for stale blocks, duplicate details, and missing anchors" {
    const alloc = std.testing.allocator;
    const Scenario = enum { stale_block, duplicate_detail, missing_anchor };
    const scenarios = [_]Scenario{ .stale_block, .duplicate_detail, .missing_anchor };
    for (scenarios) |scenario| {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(80, 12, 8),
        };
        defer runtime.deinit(alloc);
        const fixture = try setupRecordedCommandOutputAtomicFixture(&runtime, alloc);
        var metrics = Metrics{};
        const styles = commandOutputAnsiTestStyles();
        try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, fixture.lifecycle_id, .stdout, "one\n", true);
        try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, fixture.lifecycle_id, .stderr, "two\n", true);
        _ = try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc);
        switch (scenario) {
            .stale_block => {
                try command_output_runtime.appendFinishedCommandBlockForTest(alloc, &runtime, 9, 1);
                runtime.notebook.command_output_blocks.items[1].entries_stale = true;
            },
            .duplicate_detail => {
                try runtime.notebook.tool_details.append(alloc, .{
                    .entry_id = fixture.status_entry_id,
                    .tool_name = try alloc.dupe(u8, "shell"),
                    .captured_command = true,
                    .lifecycle_id = .{
                        .turn_id = fixture.lifecycle_id.turn_id,
                        .call_id = try alloc.dupe(u8, fixture.lifecycle_id.call_id),
                    },
                    .command_output_entry_id = null,
                });
            },
            .missing_anchor => {
                try runtime.notebook.command_output_blocks.items[0].source_entry_ids.append(alloc, 9999);
                runtime.full_transcript.anchor_entry_id = 9999;
            },
        }
        const clones_before = transcript_store.entries_cloned_for_test;
        try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, fixture.lifecycle_id, true);
        try std.testing.expect(transcript_store.entries_cloned_for_test > clones_before);
        if (scenario == .missing_anchor) {
            try std.testing.expect(runtime.full_transcript.anchor_entry_id != null);
            try std.testing.expect(runtime.full_transcript.anchor_entry_id.? != 9999);
        }
    }
}

test "recorded command output consolidation preserves a capped canonical anchor without recovery fallback" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    var metrics: Metrics = .{};
    try runtime.writeTranscript(
        alloc,
        &metrics,
        "canonical command output prefix extends beyond the capped cache\nretained command output prefix tail\n",
        true,
    );
    const fixture = try setupRecordedCommandOutputAtomicFixture(&runtime, alloc);
    const styles = commandOutputAnsiTestStyles();
    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        fixture.lifecycle_id,
        .stdout,
        "one\n",
        true,
    );
    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        fixture.lifecycle_id,
        .stderr,
        "two\n",
        true,
    );

    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try std.testing.expect(committed_source.recorded_entries_authoritative);
    try std.testing.expect(committed_source.bytes.len > runtime.notebook.transcript.items.len);
    var committed_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer committed_prepared_source.deinit(alloc);
    var committed_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &committed_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer committed_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        committed_prepared.selection,
        preparedVisualOffsetForTest(&committed_prepared),
        committed_prepared.cursor.cursor_row,
        committed_prepared.cursor.cursor_col,
        1,
    );
    const committed_diagnostic = runtime.transcriptCommitDiagnostic();
    const retained_before = transcript_store.retainedStructuredBytes(&runtime);

    try runtime.flushCommandOutputSummaryForLifecycle(
        alloc,
        &metrics,
        styles,
        fixture.lifecycle_id,
        true,
    );

    try std.testing.expectEqualDeep(
        committed_diagnostic,
        runtime.transcriptCommitDiagnostic(),
    );
    try std.testing.expectEqual(
        retained_before,
        transcript_store.retainedStructuredBytes(&runtime),
    );
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.command_output_blocks.items[0].lines.items.len);
    var consolidated_source = try runtime.prepareTranscriptSource(alloc, null);
    defer consolidated_source.deinit(alloc);
    try std.testing.expectEqualStrings(committed_source.bytes, consolidated_source.bytes);
    switch (runtime.transcript_commit_state) {
        .stable => |anchor| try std.testing.expect(!anchor.normal_buffer_recovery_pending),
        .invalid, .recovering => return error.TestExpectedStableTranscript,
    }
}

test "recorded command output completion does not allocate without a matching block" {
    const alloc = testing_allocator.no_resize;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 12, 8) };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    const styles = commandOutputAnsiTestStyles();

    try runtime.writeTranscript(alloc, &metrics, "existing\n", true);
    var no_open_failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    try runtime.flushCommandOutputSummaryForLifecycle(
        no_open_failing.allocator(),
        &metrics,
        styles,
        null,
        true,
    );
    try std.testing.expectEqualDeep(styles, runtime.command_output_render.styles);
    try std.testing.expect(runtime.notebook.command_output_display.open_command_block == null);

    const open_id = types.ToolLifecycleId{ .turn_id = 81, .call_id = "open-command" };
    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        open_id,
        .stdout,
        "open\n",
        true,
    );
    const entry_count_before = runtime.notebook.entries.items.len;
    const next_entry_id_before = runtime.notebook.next_entry_id;
    const display_before = runtime.notebook.command_output_display;
    const mismatch_id = types.ToolLifecycleId{ .turn_id = 82, .call_id = "other-command" };
    var mismatch_failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    try runtime.flushCommandOutputSummaryForLifecycle(
        mismatch_failing.allocator(),
        &metrics,
        styles,
        mismatch_id,
        true,
    );

    try std.testing.expectEqualDeep(styles, runtime.command_output_render.styles);
    try std.testing.expectEqual(entry_count_before, runtime.notebook.entries.items.len);
    try std.testing.expectEqual(next_entry_id_before, runtime.notebook.next_entry_id);
    try std.testing.expectEqual(display_before.open_command_block, runtime.notebook.command_output_display.open_command_block);
}

test "writeTranscriptBytes does NOT append an entry" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    const alloc = std.testing.allocator;

    var runtime = TranscriptRuntime{ .stdout_file = sink, .layout = .{ .rows = 10, .cols = 80, .content_bottom = 7, .divider_top_row = 8, .input_row = 9 } };
    defer runtime.deinit(alloc);

    var metrics = Metrics{};
    try runtime.initViewport(&metrics, 5);
    try runtime.writeTranscriptBytes(alloc, &metrics, "structured writer bytes\n", true);

    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.entries.items.len);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "structured writer bytes") != null);
}

test "appendReplaceableTranscriptLineSilent mirrors a raw_bytes entry" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    _ = try transcript_store.appendReplaceableTranscriptLineSilent(&runtime, alloc, "Thinking...\n");
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expect(runtime.notebook.entries.items[0] == .raw_bytes);
    try std.testing.expectEqualStrings("Thinking...\n", runtime.notebook.entries.items[0].raw_bytes.bytes);
    try std.testing.expect(runtime.notebook.replaceable_last_line);
}

test "classified replaceable append stores raw entry class" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const entry_id = try transcript_store.appendReplaceableTranscriptLineSilentClassified(&runtime, alloc, "Thinking...\n", .subagent_status);

    try std.testing.expectEqual(RawEntryClass.subagent_status, rawEntryClassForTest(&runtime, entry_id).?);
}

test "updateRawBytesEntry swaps bytes when entry is trailing" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const entry_id = try transcript_store.appendReplaceableTranscriptLineSilent(&runtime, alloc, "modal v1\n");
    try std.testing.expect(entry_id != 0);
    try std.testing.expectEqualStrings("modal v1\n", runtime.notebook.entries.items[0].raw_bytes.bytes);

    const ok = try runtime.updateRawBytesEntry(alloc, entry_id, "modal v2\n");
    try std.testing.expect(ok);
    try std.testing.expectEqualStrings("modal v2\n", runtime.notebook.entries.items[0].raw_bytes.bytes);
    try std.testing.expectEqualStrings("modal v2\n", runtime.notebook.transcript.items);
    try std.testing.expect(runtime.notebook.replaceable_last_line);
    try std.testing.expectEqual(runtime.notebook.transcript.items.len - "modal v2\n".len, runtime.notebook.replaceable_start);
}

test "updateRawBytesEntry swaps bytes when entry is in middle" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const id_a = try transcript_store.appendReplaceableTranscriptLineSilent(&runtime, alloc, "block A\n");
    const dup_b = try alloc.dupe(u8, "block B\n");
    _ = try transcript_store.appendRawBytesEntry(&runtime, alloc, dup_b);
    try runtime.notebook.transcript.appendSlice(alloc, "block B\n");

    const ok = try runtime.updateRawBytesEntry(alloc, id_a, "block A updated\n");
    try std.testing.expect(ok);
    try std.testing.expectEqualStrings("block A updated\n", runtime.notebook.entries.items[0].raw_bytes.bytes);
    try std.testing.expect(runtime.notebook.entries.items[1] == .raw_bytes);
    try std.testing.expectEqualStrings("block B\n", runtime.notebook.entries.items[1].raw_bytes.bytes);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "block A updated\n") != null);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "block B\n") != null);
    try std.testing.expect(!runtime.notebook.replaceable_last_line);
}

test "updateRawBytesEntry returns false for unknown id" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    _ = try transcript_store.appendReplaceableTranscriptLineSilent(&runtime, alloc, "existing\n");
    const ok = try runtime.updateRawBytesEntry(alloc, 9999, "nope\n");
    try std.testing.expect(!ok);
    try std.testing.expectEqualStrings("existing\n", runtime.notebook.entries.items[0].raw_bytes.bytes);
}

test "updateRawBytesEntry returns false for non-raw_bytes entry" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const text = try alloc.dupe(u8, "hello user");
    const user_id = try transcript_store.appendUserTurnOwnedForTest(&runtime, alloc, .{ .text = text, .images = &.{} });
    const ok = try runtime.updateRawBytesEntry(alloc, user_id, "hijack\n");
    try std.testing.expect(!ok);
}

test "updateRawBytesEntry updates modal entry in place after intervening append" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const modal_id = try transcript_store.appendReplaceableTranscriptLineSilent(&runtime, alloc, "modal v1\n");
    const stream_dup = try alloc.dupe(u8, "stream chunk\n");
    _ = try transcript_store.appendRawBytesEntry(&runtime, alloc, stream_dup);
    try runtime.notebook.transcript.appendSlice(alloc, "stream chunk\n");

    const ok = try runtime.updateRawBytesEntry(alloc, modal_id, "modal v2\n");
    try std.testing.expect(ok);
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.entries.items.len);
    try std.testing.expectEqualStrings("modal v2\n", runtime.notebook.entries.items[0].raw_bytes.bytes);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "modal v2\n") != null);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "stream chunk\n") != null);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "modal v1") == null);
}

test "tool status raw entry updates after command output appends" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
    } };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};

    const status_id = try runtime.appendRawTranscriptEntryClassified(alloc, "Running npm test\n", .unknown_raw);
    try runtime.writeCommandOutputChunk(alloc, &metrics, .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
    }, .stdout, "ok\n", true);

    const updated = try runtime.updateRawBytesEntry(alloc, status_id, "Ran npm test\n");
    try std.testing.expect(updated);
    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Ran npm test") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "│ ok") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Running npm test") == null);

    runtime.full_transcript.depth = .full;
    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, runtime.layout.cols, 64, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    try std.testing.expect(std.mem.find(u8, full, "    ok") != null);
    try std.testing.expect(std.mem.find(u8, full, "Running npm test") == null);
}

test "advanceCursor row advance matches visualRowsForLine - 1 for wrap-exact content" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{
            .rows = 40,
            .cols = 3,
            .content_bottom = 37,
            .divider_top_row = 38,
            .input_row = 39,
        },
    };
    defer runtime.deinit(std.testing.allocator);

    const text = "abcdef";
    try std.testing.expectEqual(@as(u16, 2), visualRowsForLine(text, 3));

    runtime.cursor_row = 1;
    runtime.cursor_col = 1;
    _ = runtime.advanceCursor(text);
    try std.testing.expectEqual(@as(u16, 2), runtime.cursor_row);
}

test "advanceCursor row advance matches visualRowsForLine - 1 across hard newlines" {
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{
            .rows = 40,
            .cols = 3,
            .content_bottom = 37,
            .divider_top_row = 38,
            .input_row = 39,
        },
    };
    defer runtime.deinit(std.testing.allocator);

    const text = "abcdef\nghijkl";
    try std.testing.expectEqual(@as(u16, 4), visualRowsForLine(text, 3));

    runtime.cursor_row = 1;
    runtime.cursor_col = 1;
    _ = runtime.advanceCursor(text);
    try std.testing.expectEqual(@as(u16, 4), runtime.cursor_row);
}

test "writeTranscriptBytes mid-row continuation defers scroll after first paint" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{
            .rows = 40,
            .cols = 80,
            .content_bottom = 35,
            .divider_top_row = 36,
            .input_row = 37,
        },
    };
    defer runtime.deinit(alloc);
    runtime.cursor_row = 35;
    runtime.cursor_col = 40;
    runtime.viewport_top_row = 35;
    runtime.has_painted_transcript = true;

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    var i: usize = 0;
    while (i < 1000) : (i += 1) try bytes.append(alloc, 'X');

    var metrics: Metrics = .{};
    try runtime.writeTranscriptBytes(alloc, &metrics, bytes.items, true);

    try std.testing.expectEqual(@as(u16, 35), runtime.viewport_top_row);
    try std.testing.expectEqual(@as(u16, 35), runtime.cursor_row);
}

test "appendReplaceableTranscriptLine does not emit scroll (buffer-only)" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var runtime = TranscriptRuntime{
        .stdout_file = sink,
        .layout = .{
            .rows = 40,
            .cols = 10,
            .content_bottom = 35,
            .divider_top_row = 36,
            .input_row = 37,
        },
    };
    defer runtime.deinit(alloc);
    runtime.cursor_row = 35;
    runtime.cursor_col = 1;
    runtime.viewport_top_row = 35;

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    try bytes.appendSlice(alloc, "XXXXXXXXXX");
    var ln: u16 = 0;
    while (ln < 9) : (ln += 1) {
        try bytes.append(alloc, '\n');
        try bytes.appendSlice(alloc, "XXXXXXXXXX");
    }

    var metrics: Metrics = .{};
    _ = try transcript_store.appendReplaceableTranscriptLine(&runtime, alloc, &metrics, bytes.items);

    try std.testing.expectEqual(@as(u16, 35), runtime.viewport_top_row);
    try std.testing.expectEqual(@as(u16, 40), runtime.cursor_row);
}

test "streamed chunk-split produces same viewport as single emission" {
    const alloc = std.testing.allocator;

    var sink1 = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink1.close(io_mod.getIo());
    var sink2 = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink2.close(io_mod.getIo());

    const layout: Layout = .{
        .rows = 40,
        .cols = 80,
        .content_bottom = 35,
        .divider_top_row = 36,
        .input_row = 37,
    };

    var single = TranscriptRuntime{ .stdout_file = sink1, .layout = layout };
    defer single.deinit(alloc);
    single.cursor_row = 35;
    single.cursor_col = 1;
    single.viewport_top_row = 35;

    var split = TranscriptRuntime{ .stdout_file = sink2, .layout = layout };
    defer split.deinit(alloc);
    split.cursor_row = 35;
    split.cursor_col = 1;
    split.viewport_top_row = 35;

    var full: std.ArrayList(u8) = .empty;
    defer full.deinit(alloc);
    var i: usize = 0;
    while (i < 2000) : (i += 1) try full.append(alloc, 'X');

    var half: std.ArrayList(u8) = .empty;
    defer half.deinit(alloc);
    i = 0;
    while (i < 1000) : (i += 1) try half.append(alloc, 'X');

    var m1: Metrics = .{};
    var m2: Metrics = .{};
    try single.writeTranscriptBytes(alloc, &m1, full.items, true);
    try split.writeTranscriptBytes(alloc, &m2, half.items, true);
    try split.writeTranscriptBytes(alloc, &m2, half.items, true);

    try std.testing.expectEqual(single.viewport_top_row, split.viewport_top_row);
    try std.testing.expectEqual(single.cursor_row, split.cursor_row);
    try std.testing.expectEqual(single.cursor_col, split.cursor_col);
}

fn lifecycleTestRuntime() TranscriptRuntime {
    return .{ .layout = transcriptTestLayout(80, 24, 20) };
}

fn lifecycleId(turn_id: u64, call_id: []const u8) types.ToolLifecycleId {
    return .{ .turn_id = turn_id, .call_id = call_id };
}

fn startLifecycle(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    turn_id: u64,
    call_id: []const u8,
) !u32 {
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = lifecycleId(turn_id, call_id),
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    return runtime.toolActivityRecord(lifecycleId(turn_id, call_id)).?.entry_id;
}

test "current compact projection groups tool rows without mutating entries" {
    const alloc = std.testing.allocator;
    defer user_message_card.applyTheme(shared_theme.builtin(false), null, true);
    user_message_card.applyTheme(shared_theme.builtin(false), null, true);
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    const read_id = lifecycleId(1, "read");
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = read_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = read_id,
        .outcome = .{ .kind = .completed, .summary = "Read file" },
    } });

    const edit_id = lifecycleId(1, "edit");
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = edit_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "edit_file",
        .activity_kind = .edit,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = edit_id,
        .outcome = .{ .kind = .failed, .summary = "Edit failed" },
    } });

    const entry_count = runtime.notebook.entries.items.len;
    var compact = try runtime.prepareTranscriptSource(alloc, null);
    defer compact.deinit(alloc);
    // The failed edit marks the header with ✗ · 1 failed (UI-4.8), and its row
    // stays in the failure style without mutating entries.
    try std.testing.expect(std.mem.find(
        u8,
        compact.bytes,
        shared_theme.fx_dark.user_card_marker_style ++ "●\x1b[0m " ++ shared_theme.fx_dark.statusline_style ++ "Read a file " ++
            shared_theme.fx_dark.dim_style ++ "✗\x1b[0m" ++ shared_theme.fx_dark.statusline_style ++ " · 1 failed\x1b[0m\n" ++
            shared_theme.fx_dark.statusline_style ++ "├ Read file\x1b[0m\n" ++
            shared_theme.fx_dark.statusline_style ++ "└ " ++ shared_theme.fx_dark.dim_style ++ "Edit failed\x1b[0m" ++ shared_theme.fx_dark.statusline_style ++ "\x1b[0m",
    ) != null);
    try std.testing.expectEqual(entry_count, runtime.notebook.entries.items.len);
}

test "current compact projection finalizes tool groups from turn finished fallbacks" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        call_id: []const u8,
        provisional: bool,
        turn_outcome: types.TurnPresentationOutcome,
        detail_outcome: types.ToolOutcomeKind,
        fallback_disposition: ?transcript_blocks.ToolFallbackDisposition,
        summary_text: []const u8,
    }{
        .{ .call_id = "unreported", .provisional = false, .turn_outcome = .completed, .detail_outcome = .completed, .fallback_disposition = .completion_unreported, .summary_text = "Tool completion was not reported" },
        .{ .call_id = "not-executed", .provisional = true, .turn_outcome = .completed, .detail_outcome = .completed, .fallback_disposition = .not_executed, .summary_text = "Tool was not executed" },
        .{ .call_id = "interrupted", .provisional = false, .turn_outcome = .interrupted, .detail_outcome = .cancelled, .fallback_disposition = null, .summary_text = "Tool cancelled" },
        .{ .call_id = "failed", .provisional = false, .turn_outcome = .failed, .detail_outcome = .failed, .fallback_disposition = null, .summary_text = "Tool failed" },
    };

    for (cases) |case| {
        var runtime = lifecycleTestRuntime();
        defer runtime.deinit(alloc);

        const id = lifecycleId(1, case.call_id);
        if (case.provisional) {
            _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
                .id = id,
                .tool_name = "read_file",
                .activity_kind = .read,
            } });
        } else {
            _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = id,
                .reconciles_provisional_call_id = null,
                .tool_name = "read_file",
                .activity_kind = .read,
            } });
        }
        const entry_id = runtime.toolActivityRecord(id).?.entry_id;

        _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
            .turn_id = 1,
            .outcome = case.turn_outcome,
        } });

        var rendered = try runtime.prepareTranscriptSource(alloc, null);
        defer rendered.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, rendered.bytes, case.summary_text) != null);
        try std.testing.expect(std.mem.find(u8, rendered.bytes, "running") == null);
        try std.testing.expectEqual(
            case.detail_outcome,
            runtime.toolDetailForEntry(entry_id).?.outcome.?,
        );
        try std.testing.expectEqual(
            case.fallback_disposition,
            runtime.toolDetailForEntry(entry_id).?.fallback_disposition,
        );
    }
}

fn checkCompactParallelFallbackAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    const ids = [_]types.ToolLifecycleId{
        lifecycleId(1, "provisional-a"),
        lifecycleId(1, "provisional-b"),
    };
    var entry_ids: [ids.len]u32 = undefined;
    for (ids, 0..) |id, index| {
        _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
            .id = id,
            .tool_name = "read_file",
            .activity_kind = .read,
        } });
        entry_ids[index] = runtime.toolActivityRecord(id).?.entry_id;
    }

    var source_before = try runtime.prepareTranscriptSource(std.testing.allocator, null);
    defer source_before.deinit(std.testing.allocator);
    _ = runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = 1,
        .outcome = .completed,
    } }) catch |err| {
        var source_after = try runtime.prepareTranscriptSource(std.testing.allocator, null);
        defer source_after.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(source_before.bytes, source_after.bytes);
        for (ids) |id| {
            try std.testing.expect(runtime.toolActivityRecord(id).?.phase == .provisional);
        }
        return err;
    };

    var rendered = try runtime.prepareTranscriptSource(alloc, null);
    defer rendered.deinit(alloc);
    try std.testing.expect(std.mem.find(
        u8,
        rendered.bytes,
        "2 tool calls · 2 read · 2 not executed",
    ) != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "running") == null);
    for (entry_ids) |entry_id| {
        try std.testing.expectEqual(
            types.ToolOutcomeKind.completed,
            runtime.toolDetailForEntry(entry_id).?.outcome.?,
        );
        try std.testing.expectEqual(
            transcript_blocks.ToolFallbackDisposition.not_executed,
            runtime.toolDetailForEntry(entry_id).?.fallback_disposition.?,
        );
    }
}

fn checkCompactParallelFallbackAllocationFailures(alloc: Allocator) !void {
    return checkCompactParallelFallbackAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "compact parallel fallbacks are atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkCompactParallelFallbackAllocationFailures,
        .{},
    );
}

fn prepareTurnFinishedAnchor(runtime: *TranscriptRuntime, alloc: Allocator) !void {
    try runtime.enableShadowVt(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "pre 0\npre 1\npre 2\npre 3\npre 4\npre 5\n",
        .subagent_status,
    );
    _ = try startLifecycle(runtime, alloc, 1, "unfinished");
    try installStableAnchorForTest(
        runtime,
        alloc,
        runtime.notebook.transcript.items,
        testSelection(0),
        0,
        4,
        1,
        1,
    );
}

test "preserving lifecycle policy keeps anchor for turn finished fallback rewrite" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try prepareTurnFinishedAnchor(&runtime, alloc);

    _ = try runtime.applyToolLifecyclePreservingNormalBufferAnchor(alloc, .{
        .turn_finished = .{
            .turn_id = 1,
            .outcome = .interrupted,
        },
    });

    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
}

test "preserving batch lifecycle rewrite keeps a capped canonical anchor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    const long_tail = try makeLongPastePrompt(alloc, 40);
    defer alloc.free(long_tail);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        long_tail,
        .subagent_status,
    );
    const first_entry_id = try startLifecycle(&runtime, alloc, 1, "first");
    const second_entry_id = try startLifecycle(&runtime, alloc, 1, "second");

    var metrics: Metrics = .{};
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try std.testing.expect(committed_source.recorded_entries_authoritative);
    try std.testing.expect(committed_source.bytes.len > runtime.notebook.transcript.items.len);
    var committed_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer committed_prepared_source.deinit(alloc);
    var committed_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &committed_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer committed_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        committed_prepared.selection,
        preparedVisualOffsetForTest(&committed_prepared),
        committed_prepared.cursor.cursor_row,
        committed_prepared.cursor.cursor_col,
        1,
    );
    const committed_diagnostic = runtime.transcriptCommitDiagnostic();

    _ = try runtime.applyToolLifecyclePreservingNormalBufferAnchor(alloc, .{
        .turn_finished = .{
            .turn_id = 1,
            .outcome = .interrupted,
        },
    });

    try std.testing.expectEqualDeep(
        committed_diagnostic,
        runtime.transcriptCommitDiagnostic(),
    );
    try std.testing.expect(std.mem.find(
        u8,
        transcript_store.toolStatusEntryLabel(&runtime, first_entry_id).?,
        "Tool cancelled",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        transcript_store.toolStatusEntryLabel(&runtime, second_entry_id).?,
        "Tool cancelled",
    ) != null);
}

test "turn finished anchor preservation falls back for strict mode or geometry blocker" {
    const alloc = std.testing.allocator;

    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(40, 8, 4),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try prepareTurnFinishedAnchor(&runtime, alloc);
        runtime.notebook.max_transcript_bytes = 1;

        _ = try runtime.applyToolLifecycle(alloc, .{
            .turn_finished = .{ .turn_id = 1, .outcome = .interrupted },
        });

        try std.testing.expectEqual(
            transcript_runtime.TranscriptCommitDiagnosticState.invalid,
            runtime.transcriptCommitDiagnostic().state,
        );
    }

    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(40, 8, 4),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try prepareTurnFinishedAnchor(&runtime, alloc);
        runtime.layout.cols = 39;

        _ = try runtime.applyToolLifecyclePreservingNormalBufferAnchor(alloc, .{
            .turn_finished = .{ .turn_id = 1, .outcome = .interrupted },
        });

        try std.testing.expectEqual(
            transcript_runtime.TranscriptCommitDiagnosticState.invalid,
            runtime.transcriptCommitDiagnostic().state,
        );
    }
}

test "untrimmed pinned status replacement preserves anchor through scroll transition" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "pre 0\npre 1\npre 2\npre 3\npre 4\npre 5\n",
        .subagent_status,
    );
    const entry_id = try transcript_store.appendPinnedToolStatusAtomic(
        &runtime,
        alloc,
        "pending\n",
    );
    try installStableAnchorForTest(
        &runtime,
        alloc,
        runtime.notebook.transcript.items,
        testSelection(0),
        0,
        4,
        1,
        1,
    );

    try std.testing.expect(try transcript_store.replacePinnedToolStatusAtomic(
        &runtime,
        alloc,
        entry_id,
        "running\n",
    ));
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    try setPreparedVisualOffsetForTest(&prepared, 2);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(!facts.source_compatible);
    try std.testing.expect(facts.recovery_rebase);
    try std.testing.expectEqual(@as(u16, 2), facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.semantic_progress_rows);
    try std.testing.expectEqual(@as(u16, 2), facts.planned_rows);

    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    try std.testing.expectEqual(@as(u16, 2), scroll_plan.terminal_scroll_rows);
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    try std.testing.expect(transition.document_append.isEmpty());
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
            .document_append_committed = false,
            .committed_cursor_row = transition.cursor_row,
            .committed_cursor_col = transition.cursor_col,
            .shadow_state = .committed,
            .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
    try std.testing.expect(runtime.notebook.transcript_cache_origin_untrimmed);

    var next_source = try runtime.prepareTranscriptSource(alloc, null);
    defer next_source.deinit(alloc);
    try std.testing.expect(
        runtime.stableTranscriptProjectionForFlow(next_source.bytes) != null,
    );
}

test "command terminal replacement preserves committed scrollback anchor" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "pre 0\npre 1\npre 2\npre 3\npre 4\npre 5\n",
        .subagent_status,
    );
    const id = lifecycleId(1, "cancelled-command");
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"sleep 30\"}",
    } });
    try installStableAnchorForTest(
        &runtime,
        alloc,
        runtime.notebook.transcript.items,
        testSelection(0),
        0,
        4,
        1,
        1,
    );

    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .cancelled, .summary = "Command cancelled" },
        .result_memory = .{ .command_process_presentation = .{ .exit_code = 130 } },
    } });

    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
    const entry_id = runtime.toolActivityRecord(id).?.entry_id;
    try std.testing.expect(std.mem.find(
        u8,
        transcript_store.toolStatusEntryLabel(&runtime, entry_id).?,
        "Command cancelled",
    ) != null);
    try std.testing.expect(runtime.toolDetailForEntry(entry_id).?.command_output_entry_id != null);
}

test "pinned status admission preserves an authoritative committed anchor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 8, 4),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    const long_tail = try makeLongPastePrompt(alloc, 40);
    defer alloc.free(long_tail);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        long_tail,
        .subagent_status,
    );
    const first_status_id = try transcript_store.appendPinnedToolStatusAtomic(
        &runtime,
        alloc,
        "pending\n",
    );
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try std.testing.expect(committed_source.recorded_entries_authoritative);
    try std.testing.expect(committed_source.bytes.len > runtime.notebook.transcript.items.len);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        testSelection(0),
        0,
        4,
        1,
        1,
    );
    const committed_before = runtime.transcriptCommitDiagnostic();

    try std.testing.expect(try transcript_store.replacePinnedToolStatusAtomic(
        &runtime,
        alloc,
        first_status_id,
        "running\n",
    ));
    try std.testing.expectEqualDeep(
        committed_before,
        runtime.transcriptCommitDiagnostic(),
    );

    _ = try transcript_store.appendPinnedToolStatusAtomic(
        &runtime,
        alloc,
        "pending\n",
    );

    try std.testing.expectEqualDeep(
        committed_before,
        runtime.transcriptCommitDiagnostic(),
    );
    var appended_source = try runtime.prepareTranscriptSource(alloc, null);
    defer appended_source.deinit(alloc);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, appended_source.bytes, "LONG_PASTE_LAST_MARKER"),
    );
    try std.testing.expect(std.mem.find(u8, transcript_store.toolStatusEntryLabel(&runtime, first_status_id).?, "running") != null);
    try std.testing.expectEqual(@as(usize, 2), runtime.lifecyclePinCount());
}

test "pinned status replacement preserves authoritative cache changes and rebases geometry" {
    const alloc = std.testing.allocator;

    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(40, 8, 4),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try runtime.enableShadowVt(alloc);
        const entry_id = try transcript_store.appendPinnedToolStatusAtomic(
            &runtime,
            alloc,
            "old\n",
        );
        runtime.notebook.max_transcript_bytes = runtime.notebook.transcript.items.len;
        try installStableAnchorForTest(
            &runtime,
            alloc,
            runtime.notebook.transcript.items,
            testSelection(0),
            0,
            4,
            1,
            1,
        );
        const committed_before = runtime.transcriptCommitDiagnostic();

        try std.testing.expect(try transcript_store.replacePinnedToolStatusAtomic(
            &runtime,
            alloc,
            entry_id,
            "replacement that crosses the visible cache cap\n",
        ));
        try std.testing.expectEqualDeep(
            committed_before,
            runtime.transcriptCommitDiagnostic(),
        );
    }

    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(40, 8, 4),
            .owned_top_row = 1,
            .notebook = .{ .max_transcript_bytes = 5 },
        };
        defer runtime.deinit(alloc);
        try runtime.enableShadowVt(alloc);
        const entry_id = try transcript_store.appendPinnedToolStatusAtomic(
            &runtime,
            alloc,
            "old\npinned\nstatus",
        );
        try std.testing.expect(runtime.notebook.transcript.items.len <= runtime.notebook.max_transcript_bytes);
        var committed_source = try runtime.prepareTranscriptSource(alloc, null);
        defer committed_source.deinit(alloc);
        try std.testing.expect(committed_source.recorded_entries_authoritative);
        try std.testing.expect(committed_source.bytes.len > runtime.notebook.transcript.items.len);
        try installStableAnchorForTest(
            &runtime,
            alloc,
            committed_source.bytes,
            testSelection(0),
            0,
            4,
            1,
            1,
        );
        const committed_before = runtime.transcriptCommitDiagnostic();

        try std.testing.expect(try transcript_store.replacePinnedToolStatusAtomic(
            &runtime,
            alloc,
            entry_id,
            "ok",
        ));
        try std.testing.expectEqualDeep(
            committed_before,
            runtime.transcriptCommitDiagnostic(),
        );
    }

    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(40, 8, 4),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try runtime.enableShadowVt(alloc);
        const entry_id = try transcript_store.appendPinnedToolStatusAtomic(
            &runtime,
            alloc,
            "pending\n",
        );
        try installStableAnchorForTest(
            &runtime,
            alloc,
            runtime.notebook.transcript.items,
            testSelection(0),
            0,
            4,
            1,
            1,
        );

        runtime.layout.cols = 20;
        try std.testing.expect(try transcript_store.replacePinnedToolStatusAtomic(
            &runtime,
            alloc,
            entry_id,
            "running\n",
        ));
        try std.testing.expectEqual(
            transcript_runtime.TranscriptCommitDiagnosticState.invalid,
            runtime.transcriptCommitDiagnostic().state,
        );
    }
}

test "visual epoch retains full history across repeated clears and compact rebuilds" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "old welcome\n", .welcome);
    const old_id = try runtime.appendRawTranscriptEntryClassified(alloc, "retained answer\n", .subagent_status);
    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "history",
        .tone = .information,
        .body = "retained notice",
    });
    const retained_bytes = runtime.notebook.entries.items[1].raw_bytes.bytes.ptr;

    for (0..3) |_| {
        try runtime.resetVisualEpoch(alloc, "current welcome\n");
        try std.testing.expectEqual(@as(usize, 3), runtime.notebook.entries.items.len);
        try std.testing.expectEqual(old_id, runtime.notebook.entries.items[1].id());
        try std.testing.expectEqual(retained_bytes, runtime.notebook.entries.items[1].raw_bytes.bytes.ptr);
        try std.testing.expect(runtime.notebook.entries.items[1].raw_bytes.inline_hidden);
        try std.testing.expect(runtime.notebook.entries.items[2].semantic_notice.inline_hidden);
        try std.testing.expectEqualStrings("current welcome\n", runtime.notebook.transcript.items);

        var compact = try runtime.prepareTranscriptSource(alloc, null);
        defer compact.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, compact.bytes, "retained") == null);

        var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
        defer projection.deinit(alloc);
        const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, runtime.layout.cols, 64, 0, std.math.maxInt(usize), null);
        defer alloc.free(full);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, full, "retained answer"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, full, "retained notice"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, full, "current welcome"));
        try std.testing.expect(std.mem.find(u8, full, "old welcome") == null);
    }

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "new answer\n", .subagent_status);
    var compact = try runtime.prepareTranscriptSource(alloc, null);
    defer compact.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "new answer") != null);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "retained") == null);

    runtime.clearTranscript(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.transcript.items.len);
}

test "visual epoch preserves monotonic entry IDs across repeated clears" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |has_original_welcome| {
        var runtime = lifecycleTestRuntime();
        defer runtime.deinit(alloc);
        if (has_original_welcome) {
            _ = try runtime.appendRawTranscriptEntryClassified(alloc, "original welcome\n", .welcome);
            runtime.notebook.entries.items[0].raw_bytes.created_at_ms = 1234;
        }
        var ordinary_ids: [300]u32 = undefined;
        for (&ordinary_ids) |*id| {
            id.* = try runtime.appendRawTranscriptEntryClassified(alloc, "retained answer\n", .subagent_status);
        }
        const welcome_index: usize = if (has_original_welcome) 0 else ordinary_ids.len;
        const welcome_id = if (has_original_welcome) runtime.notebook.entries.items[0].id() else runtime.notebook.next_entry_id;
        var welcome_created_at: ?i64 = if (has_original_welcome) 1234 else null;
        const expected_next_id = runtime.notebook.next_entry_id + @as(u32, if (has_original_welcome) 0 else 1);

        for (0..3) |_| {
            try runtime.resetVisualEpoch(alloc, "current welcome\n");
            try std.testing.expectEqual(@as(usize, ordinary_ids.len + 1), runtime.notebook.entries.items.len);
            try std.testing.expectEqual(expected_next_id, runtime.notebook.next_entry_id);
            const welcome_entry = runtime.notebook.entries.items[welcome_index].raw_bytes;
            try std.testing.expectEqual(welcome_id, welcome_entry.id);
            try std.testing.expectEqualStrings("current welcome\n", welcome_entry.bytes);
            if (welcome_created_at) |created_at| {
                try std.testing.expectEqual(created_at, welcome_entry.created_at_ms);
            } else {
                welcome_created_at = welcome_entry.created_at_ms;
            }
            var welcome_count: usize = 0;
            var ordinary_index: usize = 0;
            for (runtime.notebook.entries.items, 0..) |entry, index| {
                if (index > 0) try std.testing.expect(runtime.notebook.entries.items[index - 1].id() < entry.id());
                if (entry == .raw_bytes and entry.raw_bytes.class == .welcome) {
                    welcome_count += 1;
                } else {
                    try std.testing.expectEqual(ordinary_ids[ordinary_index], entry.id());
                    try std.testing.expect(entry.raw_bytes.inline_hidden);
                    ordinary_index += 1;
                }
            }
            try std.testing.expectEqual(@as(usize, 1), welcome_count);
            try std.testing.expectEqual(ordinary_ids.len, ordinary_index);
            try std.testing.expectEqualStrings("current welcome\n", runtime.notebook.transcript.items);
        }
    }
}

fn checkVisualEpochAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "original welcome\n", .welcome);
    const old_id = try runtime.appendRawTranscriptEntryClassified(alloc, "borrowed answer\n", .subagent_status);
    const pinned_id = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "running\n");
    const old_entries = runtime.notebook.entries.items.ptr;
    const old_payload = runtime.notebook.entries.items[1].raw_bytes.bytes.ptr;
    const old_next_id = runtime.notebook.next_entry_id;
    const before = try std.testing.allocator.dupe(u8, runtime.notebook.transcript.items);
    defer std.testing.allocator.free(before);

    runtime.resetVisualEpoch(alloc, "replacement welcome\n") catch |err| {
        try std.testing.expectEqual(old_entries, runtime.notebook.entries.items.ptr);
        try std.testing.expectEqual(@as(usize, 3), runtime.notebook.entries.items.len);
        try std.testing.expectEqual(old_next_id, runtime.notebook.next_entry_id);
        try std.testing.expectEqualStrings(before, runtime.notebook.transcript.items);
        try std.testing.expectEqual(old_payload, runtime.notebook.entries.items[1].raw_bytes.bytes.ptr);
        try std.testing.expect(!runtime.notebook.entries.items[1].raw_bytes.inline_hidden);
        try std.testing.expectEqualStrings("borrowed answer\n", runtime.notebook.entries.items[1].raw_bytes.bytes);
        try std.testing.expect(isLifecyclePinnedForTest(&runtime, pinned_id));
        return err;
    };
    try std.testing.expectEqual(old_id, runtime.notebook.entries.items[1].id());
    try std.testing.expectEqual(old_payload, runtime.notebook.entries.items[1].raw_bytes.bytes.ptr);
    try std.testing.expect(runtime.notebook.entries.items[1].raw_bytes.inline_hidden);
    try std.testing.expect(isLifecyclePinnedForTest(&runtime, pinned_id));
}

fn checkVisualEpochAllocationFailures(alloc: Allocator) !void {
    return checkVisualEpochAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "visual epoch starts a visible assistant tail without resurrecting cleared text" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "welcome\n", .welcome);
    const before_id = try runtime.streamAssistantChunk(alloc, &metrics, "before clear");
    try runtime.resetVisualEpoch(alloc, "welcome\n");
    const after_id = try runtime.streamAssistantChunk(alloc, &metrics, "after clear");
    try std.testing.expect(before_id != after_id);
    try std.testing.expectEqualStrings("before clear", transcript_store.lookupAssistantSegments(&runtime, before_id).?.text.items);
    var compact = try runtime.prepareTranscriptSource(alloc, null);
    defer compact.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "before clear") == null);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "after clear") != null);
}

test "visual epoch reset is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkVisualEpochAllocationFailures,
        .{},
    );
}

test "visual epoch hides ordinary entries and preserves live tool identities through settlement" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "original welcome\n", .welcome);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "old transcript\n", .subagent_status);
    const entry_id = try startLifecycle(&runtime, alloc, 7, "call-7");

    try runtime.resetVisualEpoch(alloc, "welcome\n");

    try std.testing.expect(std.mem.startsWith(u8, runtime.notebook.transcript.items, "welcome\n"));
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "old transcript") == null);
    try std.testing.expectEqual(entry_id, runtime.toolActivityRecord(lifecycleId(7, "call-7")).?.entry_id);
    try std.testing.expect(isLifecyclePinnedForTest(&runtime, entry_id));

    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{
        .id = lifecycleId(7, "call-7"),
        .text = "still running",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = lifecycleId(7, "call-7"),
        .outcome = .{ .kind = .completed, .summary = "finished" },
    } });
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "finished") != null);
    try std.testing.expectEqual(@as(usize, 3), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(entry_id, runtime.notebook.entries.items[2].id());
    try std.testing.expect(!runtime.notebook.entries.items[2].raw_bytes.inline_hidden);

    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = 7,
        .outcome = .completed,
    } });
    try runtime.finishLifecycleBatch(alloc);
    try std.testing.expect(!isLifecyclePinnedForTest(&runtime, entry_id));
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "finished") != null);
    try runtime.resetVisualEpoch(alloc, "welcome again\n");
    try std.testing.expectEqual(@as(usize, 3), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(entry_id, runtime.notebook.entries.items[2].id());
    try std.testing.expect(runtime.notebook.entries.items[2].raw_bytes.inline_hidden);
    try std.testing.expectEqualStrings("welcome again\n", runtime.notebook.transcript.items);

    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, runtime.layout.cols, 64, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    try std.testing.expect(std.mem.find(u8, full, "old transcript") != null);
    try std.testing.expect(std.mem.find(u8, full, "finished") != null);
}

test "visual epoch retains command output blocks and detail associations" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var runtime = commandOutputTestRuntime(sink);
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    const styles = commandOutputTestStyles();
    const id = lifecycleId(1, "retained-command");
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"true\"}}",
    } });
    const entry_id = runtime.toolActivityRecord(id).?.entry_id;
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, id, .stdout, "retained command result\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, id, true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran true" },
        .result = "retained command result\n",
        .result_memory = .{ .command_process_presentation = .{ .exit_code = 0 } },
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = 1,
        .outcome = .completed,
    } });
    try runtime.finishLifecycleBatch(alloc);
    const output_id = runtime.toolDetailForEntry(entry_id).?.command_output_entry_id.?;
    const block_count = runtime.notebook.command_output_blocks.items.len;
    try std.testing.expect(block_count > 0);
    const blocks_ptr = runtime.notebook.command_output_blocks.items.ptr;

    for (0..2) |_| {
        try runtime.resetVisualEpoch(alloc, "welcome\n");
        try std.testing.expectEqual(block_count, runtime.notebook.command_output_blocks.items.len);
        try std.testing.expectEqual(blocks_ptr, runtime.notebook.command_output_blocks.items.ptr);
        try std.testing.expectEqual(output_id, runtime.toolDetailForEntry(entry_id).?.command_output_entry_id.?);
        try std.testing.expect(transcriptContainsEntry(&runtime, output_id));
        try std.testing.expectEqualStrings("welcome\n", runtime.notebook.transcript.items);
        var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
        defer projection.deinit(alloc);
        const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, runtime.layout.cols, 64, 0, std.math.maxInt(usize), null);
        defer alloc.free(full);
        // The row renders styled; assert on the command text inside it.
        try std.testing.expect(std.mem.find(u8, full, "true") != null);
        try std.testing.expect(std.mem.find(u8, full, "retained command result") != null);
    }
    runtime.clearTranscript(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.tool_details.items.len);
}

test "transcript lifecycle identity updates are idempotent and atomic" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    for ([_]?[]const u8{ null, "read_file", "read_file" }) |tool_name| {
        _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
            .id = lifecycleId(1, "call"),
            .presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 11 },
            .tool_name = tool_name,
            .activity_kind = .read,
        } });
    }
    const provisional_id = lifecycleId(1, "call");
    const entry_id = runtime.toolActivityRecord(provisional_id).?.entry_id;
    try std.testing.expectEqualStrings(
        "read_file",
        runtime.toolActivityRecord(provisional_id).?.tool_name.?,
    );
    // Force record-map growth so stale pointers fail deterministically.
    inline for ([_][]const u8{ "alias", "target", "fill-1", "fill-2", "fill-3" }) |call_id| {
        _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
            .id = lifecycleId(1, call_id),
            .tool_name = "read_file",
            .activity_kind = .read,
        } });
    }
    const authoritative_id = lifecycleId(1, "authoritative-" ++ text_utils.repeat("x", 800));
    const record_capacity_before = runtime.notebook.lifecycle_state.records.capacity();
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = authoritative_id,
        .presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 12 },
        .reconciles_provisional_call_id = "call",
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try std.testing.expect(runtime.notebook.lifecycle_state.records.capacity() > record_capacity_before);
    try std.testing.expect(runtime.toolActivityRecord(provisional_id) == null);
    try std.testing.expectEqual(
        entry_id,
        runtime.toolActivityRecord(authoritative_id).?.entry_id,
    );
    try std.testing.expectEqual(
        types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 11 },
        runtime.toolDetailForEntry(entry_id).?.presentation_group_id.?,
    );
    const alias_before = runtime.toolActivityRecord(lifecycleId(1, "alias")).?.entry_id;
    const target_before = runtime.toolActivityRecord(lifecycleId(1, "target")).?.entry_id;
    try std.testing.expectError(
        error.LifecycleReconciliationCollision,
        runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = lifecycleId(1, "target"),
            .reconciles_provisional_call_id = "alias",
            .tool_name = "glob_files",
            .activity_kind = .list,
        } }),
    );
    try std.testing.expectEqual(alias_before, runtime.toolActivityRecord(lifecycleId(1, "alias")).?.entry_id);
    try std.testing.expectEqual(target_before, runtime.toolActivityRecord(lifecycleId(1, "target")).?.entry_id);
    const records_before = runtime.toolActivityRecordCount();
    try std.testing.expectError(
        error.UnknownToolLifecycleIdentity,
        runtime.applyToolLifecycle(alloc, .{ .progress = .{
            .id = lifecycleId(1, "missing"),
            .text = "progress",
        } }),
    );
    try std.testing.expectError(
        error.UnknownToolLifecycleIdentity,
        runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = lifecycleId(1, "missing"),
            .outcome = .{ .kind = .failed, .summary = "failed" },
        } }),
    );
    try std.testing.expectEqual(records_before, runtime.toolActivityRecordCount());
    runtime.clearTranscript(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.toolActivityRecordCount());
    try std.testing.expectEqual(@as(usize, 0), runtime.lifecyclePinCount());
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.entries.items.len);
}

test "same-turn repeated call id across steps reconciles distinct rows and preserves same-step collision check" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    const step1 = types.ToolLifecycleId{ .turn_id = 1, .step_id = 1, .call_id = "same" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = step1,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = step1,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = step1,
        .outcome = .{ .kind = .completed, .summary = "Read p0 step 1" },
        .result = "RESULT_1",
    } });
    const entry1 = runtime.toolActivityRecord(step1).?.entry_id;

    // Step 2 repeats canonical id "same" with a distinct provisional alias ("fx_stream_1").
    const step2_alias = types.ToolLifecycleId{ .turn_id = 1, .step_id = 2, .call_id = "fx_stream_1" };
    const step2 = types.ToolLifecycleId{ .turn_id = 1, .step_id = 2, .call_id = "same" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = step2_alias,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    const entry2 = runtime.toolActivityRecord(step2_alias).?.entry_id;
    try std.testing.expect(entry2 != entry1);
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = step2,
        .reconciles_provisional_call_id = "fx_stream_1",
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try std.testing.expect(runtime.toolActivityRecord(step2_alias) == null);
    try std.testing.expectEqual(entry2, runtime.toolActivityRecord(step2).?.entry_id);
    try std.testing.expectEqual(entry1, runtime.toolActivityRecord(step1).?.entry_id);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = step2,
        .outcome = .{ .kind = .completed, .summary = "Read p0 step 2" },
        .result = "RESULT_2",
    } });

    // Step 3 repeats canonical id "same" without a provisional alias ("whole" shape).
    const step3 = types.ToolLifecycleId{ .turn_id = 1, .step_id = 3, .call_id = "same" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = step3,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    const entry3 = runtime.toolActivityRecord(step3).?.entry_id;
    try std.testing.expect(entry3 != entry1 and entry3 != entry2);
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = step3,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = step3,
        .outcome = .{ .kind = .completed, .summary = "Read p0 step 3" },
        .result = "RESULT_3",
    } });

    // Every step keeps its own transcript row and result without overwriting earlier steps.
    try std.testing.expectEqualStrings("RESULT_1", runtime.toolDetailForEntry(entry1).?.result.?);
    try std.testing.expectEqualStrings("RESULT_2", runtime.toolDetailForEntry(entry2).?.result.?);
    try std.testing.expectEqualStrings("RESULT_3", runtime.toolDetailForEntry(entry3).?.result.?);

    // Genuine same-step reconciliation collision is still rejected.
    const step4_alias = types.ToolLifecycleId{ .turn_id = 1, .step_id = 4, .call_id = "alias" };
    const step4_target = types.ToolLifecycleId{ .turn_id = 1, .step_id = 4, .call_id = "target" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = step4_alias,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = step4_target,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try std.testing.expectError(
        error.LifecycleReconciliationCollision,
        runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = step4_target,
            .reconciles_provisional_call_id = "alias",
            .tool_name = "read_file",
            .activity_kind = .read,
        } }),
    );

    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 1, .outcome = .completed } });
    try runtime.finishLifecycleBatch(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.toolActivityRecordCount());
    try std.testing.expectEqual(@as(usize, 0), runtime.lifecyclePinCount());
}

test "same-turn repeated shell call keeps command output blocks separate across steps" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    var metrics = types.Metrics{};

    const styles = commandOutputTestStyles();
    const step1 = types.ToolLifecycleId{ .turn_id = 1, .step_id = 1, .call_id = "same" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = step1,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"printf step1\"}}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, step1, .stdout, "step-1-output\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, step1, true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = step1,
        .outcome = .{ .kind = .completed, .summary = "Ran printf step1" },
        .result = "step-1-output\n",
    } });
    const entry1 = runtime.toolActivityRecord(step1).?.entry_id;

    const step2_alias = types.ToolLifecycleId{ .turn_id = 1, .step_id = 2, .call_id = "fx_stream_1" };
    const step2 = types.ToolLifecycleId{ .turn_id = 1, .step_id = 2, .call_id = "same" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = step2_alias,
        .tool_name = "shell",
        .activity_kind = .command,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = step2,
        .reconciles_provisional_call_id = "fx_stream_1",
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"printf step2\"}}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, step2, .stdout, "step-2-output\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, step2, true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = step2,
        .outcome = .{ .kind = .completed, .summary = "Ran printf step2" },
        .result = "step-2-output\n",
    } });
    const entry2 = runtime.toolActivityRecord(step2).?.entry_id;

    try std.testing.expect(entry1 != entry2);
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(u64, 1), runtime.notebook.command_output_blocks.items[0].lifecycle_id.?.step_id);
    try std.testing.expectEqual(@as(u64, 2), runtime.notebook.command_output_blocks.items[1].lifecycle_id.?.step_id);
    try std.testing.expectEqualStrings("step-1-output", runtime.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqualStrings("step-2-output", runtime.notebook.command_output_blocks.items[1].lines.items[0].text);
    const detail1 = runtime.toolDetailForEntry(entry1).?;
    const detail2 = runtime.toolDetailForEntry(entry2).?;
    try std.testing.expect(detail1.command_output_entry_id != null);
    try std.testing.expect(detail2.command_output_entry_id != null);
    try std.testing.expect(detail1.command_output_entry_id.? != detail2.command_output_entry_id.?);
    try std.testing.expectEqualStrings("step-1-output\n", detail1.result.?);
    try std.testing.expectEqualStrings("step-2-output\n", detail2.result.?);
}

test "authoritative lifecycle can place a provisional row after the latest transcript entry" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    const id = lifecycleId(1, "command");
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = "run_command",
        .activity_kind = .command,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{
        .id = id,
        .text = "Preparing command",
    } });
    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "permissions",
        .tone = .success,
        .body = "Auto agent approved this request: Running command.",
        .visibility = .full_only,
    });

    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf approved\"}",
        .place_after_current_transcript = true,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{
        .id = id,
        .text = "Running printf approved",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf approved" },
    } });

    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "Auto agent approved") == null);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "Ran printf approved") != null);

    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, runtime.layout.cols, 64, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    // Tool rows style the command verb; compare against plain text.
    const plain = try plainTextForTest(alloc, full);
    defer alloc.free(plain);
    const notice_index = std.mem.find(u8, plain, "Auto agent approved").?;
    const completed_index = std.mem.find(u8, plain, "Ran printf approved").?;
    try std.testing.expect(notice_index < completed_index);
}

test "model call full-only notice sits after prose and before early pending local tool rows" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(100, 24, 20),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};

    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Checking the folder.\n");
    const call_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "run_1" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = call_id,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf alpha\"}",
    } });
    try runtime.writeNotice(alloc, &metrics, .{
        .topic = "model call",
        .tone = .neutral,
        .body = "gpt-5 · 0.0 s · in 120 · out 18 · gen_test_1",
        .visibility = .full_only,
    }, true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = call_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf alpha\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = call_id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf alpha" },
    } });

    const entries = runtime.notebook.entries.items;
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expect(entries[0] == .assistant_turn);
    try std.testing.expect(entries[1] == .semantic_notice);
    try std.testing.expectEqual(RawEntryClass.tool_status, entries[2].raw_bytes.class);

    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, runtime.layout.cols, 40, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    const plain = try plainTextForTest(alloc, full);
    defer alloc.free(plain);
    const prose_index = std.mem.find(u8, plain, "Checking the folder.").?;
    const call_index = std.mem.find(u8, plain, "gen_test_1").?;
    const tool_index = std.mem.find(u8, plain, "Ran printf alpha").?;
    try std.testing.expect(prose_index < call_index);
    try std.testing.expect(call_index < tool_index);
    // The model call line attaches directly below the prose with no blank line.
    try std.testing.expect(std.mem.find(u8, plain[prose_index..call_index], "\n\n") == null);
}

test "early provisional tool started before streamed prose stays above that prose on authoritative start" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(100, 24, 20),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};

    const first_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "command_1" };
    const second_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "command_2" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = first_id,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = null,
    } });
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "DIRECT_NO_NOTICE_STREAM_TEXT\n");
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = second_id,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo second\"}",
    } });
    try runtime.writeNotice(alloc, &metrics, .{
        .topic = "model call",
        .tone = .neutral,
        .body = "gpt-5 · 0.0 s · in 50 · out 5 · gen_test_2",
        .visibility = .full_only,
    }, true);

    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = first_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = first_id,
        .outcome = .{ .kind = .completed, .summary = "Ran pwd" },
    } });

    // Once drawn before prose, command_1 stays above that prose (UI-4.13).
    const entries = runtime.notebook.entries.items;
    try std.testing.expectEqual(@as(usize, 4), entries.len);
    try std.testing.expectEqual(RawEntryClass.tool_status, entries[0].raw_bytes.class);
    try std.testing.expect(std.mem.find(u8, entries[0].raw_bytes.bytes, "Ran pwd") != null);
    try std.testing.expect(entries[1] == .assistant_turn);
    try std.testing.expect(entries[2] == .semantic_notice);
    try std.testing.expectEqual(RawEntryClass.tool_status, entries[3].raw_bytes.class);
}

fn plainTextForTest(alloc: std.mem.Allocator, styled: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < styled.len) {
        const next = display_width.ansiSequenceEnd(styled, i);
        if (next != i) {
            i = next;
            continue;
        }
        try out.append(alloc, styled[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

test "coalesced approval lifecycle reposition preserves an authoritative committed anchor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    const long_tail = try makeLongPastePrompt(alloc, 40);
    defer alloc.free(long_tail);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        long_tail,
        .subagent_status,
    );

    var metrics = Metrics{};
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try std.testing.expect(committed_source.recorded_entries_authoritative);
    try std.testing.expect(committed_source.bytes.len > runtime.notebook.transcript.items.len);
    var committed_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer committed_prepared_source.deinit(alloc);
    var committed_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &committed_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer committed_prepared.deinit(alloc);
    const committed_offset = preparedVisualOffsetForTest(&committed_prepared);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        committed_prepared.selection,
        committed_offset,
        committed_prepared.cursor.cursor_row,
        committed_prepared.cursor.cursor_col,
        1,
    );
    const committed_diagnostic = runtime.transcriptCommitDiagnostic();

    const id = lifecycleId(91, "coalesced-command");
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = "run_command",
        .activity_kind = .command,
    } });
    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "permissions",
        .tone = .success,
        .body = "Auto agent approved this request: Running command.",
        .visibility = .full_only,
    });
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"seq 1 1\"}",
        .place_after_current_transcript = true,
    } });
    // Core names the call right after it starts; until then it has no row.
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = "● Running seq 1 1" } });

    try std.testing.expectEqualDeep(
        committed_diagnostic,
        runtime.transcriptCommitDiagnostic(),
    );
    var repositioned_source = try runtime.prepareTranscriptSource(alloc, null);
    defer repositioned_source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, repositioned_source.bytes, "Auto agent approved") == null);
    try std.testing.expect(std.mem.find(
        u8,
        repositioned_source.bytes,
        "Running",
    ) != null);
    var projection = try buildFullTranscriptProjectionForTest(&runtime, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, runtime.layout.cols, 64, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    const notice_index = std.mem.find(u8, full, "Auto agent approved") orelse
        return error.TestExpectedEqual;
    const full_status_index = std.mem.find(u8, full, "Running") orelse
        return error.TestExpectedEqual;
    try std.testing.expect(notice_index < full_status_index);

    var repositioned_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer repositioned_prepared_source.deinit(alloc);
    var repositioned_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &repositioned_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer repositioned_prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&repositioned_prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expect(facts.semantic_rows > 0);
    try std.testing.expectEqual(committed_offset, facts.source_visual_offset);
}

test "transcript lifecycle preserves caller resolved activity metadata" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    const id = lifecycleId(1, "custom-browser");
    const started_kind = (try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "custom_probe_tool",
        .activity_kind = .open,
    } })) orelse return error.TestExpectedEqual;

    try std.testing.expectEqual(types.ToolActivityKind.open, started_kind);
    try std.testing.expectEqual(types.ToolActivityKind.open, runtime.toolActivityRecord(id).?.activity_kind);
    try std.testing.expectEqual(types.ToolActivityKind.open, runtime.focusedToolActivityKind().?);
    try std.testing.expect(runtime.worker_status_state().projection() == null);
}

test "transcript lifecycle terminal and finalization transitions stay batch safe" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    const cases = [_]struct {
        call_id: []const u8,
        kind: types.ToolOutcomeKind,
        summary: []const u8,
        marker_style: []const u8,
        marker: []const u8,
    }{
        .{ .call_id = "completed", .kind = .completed, .summary = "completed", .marker_style = ui_render.system_notice_text_style, .marker = "●" },
        .{ .call_id = "denied", .kind = .denied, .summary = "denied", .marker_style = ui_render.red_style, .marker = "⊘" },
        .{ .call_id = "cancelled", .kind = .cancelled, .summary = "cancelled", .marker_style = ui_render.warning_style, .marker = "▪" },
        .{ .call_id = "failed", .kind = .failed, .summary = "failed", .marker_style = ui_render.red_style, .marker = "●" },
    };
    for (cases) |case| {
        const id = lifecycleId(1, case.call_id);
        const entry_id = try startLifecycle(&runtime, alloc, 1, case.call_id);
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = case.kind, .summary = case.summary },
        } });
        var expected: [128]u8 = undefined;
        const expected_line = if (case.kind == .cancelled)
            try std.mem.print(
                &expected,
                "{s}{s}{s} {s}{s}{s} · What can fx do differently?\n",
                .{
                    case.marker_style,
                    case.marker,
                    ui_render.reset_style,
                    ui_render.hint_style,
                    case.summary,
                    ui_render.reset_style,
                },
            )
        else
            try std.mem.print(
                &expected,
                "{s}{s}{s} {s}\n",
                .{ case.marker_style, case.marker, ui_render.reset_style, case.summary },
            );
        try expectRawEntryBytes(&runtime, entry_id, expected_line);
    }
    try std.testing.expect(runtime.worker_status_state().projection() == null);

    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = lifecycleId(2, "old"),
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    const old_entry_id = runtime.toolActivityRecord(lifecycleId(2, "old")).?.entry_id;
    _ = try startLifecycle(&runtime, alloc, 3, "new");

    for ([_]types.ToolLifecycleEvent{
        .{ .turn_finished = .{ .turn_id = 2, .outcome = .completed } },
        .{ .turn_finished = .{ .turn_id = 2, .outcome = .interrupted } },
        .{ .turn_finished = .{ .turn_id = 1, .outcome = .failed } },
    }) |event| _ = try runtime.applyToolLifecycle(alloc, event);
    try expectRawEntryBytes(&runtime, old_entry_id, "● Tool was not executed\n");

    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = lifecycleId(2, "old"),
        .outcome = .{ .kind = .completed, .summary = "● Late completion" },
    } });
    var late_completion_expected: [128]u8 = undefined;
    try expectRawEntryBytes(&runtime, old_entry_id, try std.mem.print(
        &late_completion_expected,
        "{s}●{s} Late completion\n",
        .{ ui_render.system_notice_text_style, ui_render.reset_style },
    ));
    try std.testing.expectEqual(
        null,
        runtime.toolDetailForEntry(old_entry_id).?.fallback_disposition,
    );
    try std.testing.expect(isLifecyclePinnedForTest(&runtime, old_entry_id));

    try runtime.finishLifecycleBatch(alloc);
    try std.testing.expectEqual(@as(u64, 2), runtime.finalizedToolTurnWatermark());
    try std.testing.expect(runtime.toolActivityRecord(lifecycleId(2, "old")) == null);
    try std.testing.expect(runtime.toolActivityRecord(lifecycleId(3, "new")) != null);
    try std.testing.expect(!isLifecyclePinnedForTest(&runtime, old_entry_id));

    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = lifecycleId(2, "late-start"),
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try std.testing.expect(runtime.toolActivityRecord(lifecycleId(2, "late-start")) == null);
}

test "completed tool status projection keeps lifecycle styling without activity state" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    var metrics: Metrics = .{};

    try runtime.writeCompletedToolStatus(
        alloc,
        &metrics,
        .completed,
        "● Ran pwd\x1b[0m \x1b[38;5;245mpwd\x1b[0m",
        true,
    );

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(RawEntryClass.tool_status, runtime.notebook.entries.items[0].raw_bytes.class);
    try expectRawEntryBytes(
        &runtime,
        runtime.notebook.entries.items[0].raw_bytes.id,
        shared_theme.fx_dark.system_notice_text_style ++ "●\x1b[0m Ran pwd\x1b[0m \x1b[38;5;245mpwd\x1b[0m\n",
    );
    try std.testing.expect(runtime.worker_status_state().projection() == null);
    try std.testing.expectEqual(@as(usize, 0), runtime.toolActivityRecordCount());
}

test "transcript lifecycle terminal markers preserve ANSI summaries and normalize markerless failures" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    const styled_entry_id = try startLifecycle(&runtime, alloc, 1, "styled");
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = lifecycleId(1, "styled"),
        .outcome = .{
            .kind = .completed,
            .summary = "● Ran command\x1b[0m",
        },
    } });
    var styled_expected: [128]u8 = undefined;
    try expectRawEntryBytes(&runtime, styled_entry_id, try std.mem.print(
        &styled_expected,
        "{s}●{s} Ran command\x1b[0m\n",
        .{ ui_render.system_notice_text_style, ui_render.reset_style },
    ));

    const styled_cancelled_entry_id = try startLifecycle(&runtime, alloc, 1, "styled-cancelled");
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = lifecycleId(1, "styled-cancelled"),
        .outcome = .{
            .kind = .cancelled,
            .summary = "● Cancelled\x1b[0m \x1b[38;5;245msleep 30\x1b[0m",
        },
    } });
    var styled_cancelled_expected: [256]u8 = undefined;
    try expectRawEntryBytes(&runtime, styled_cancelled_entry_id, try std.mem.print(
        &styled_cancelled_expected,
        "{s}▪{s}{s} Cancelled\x1b[0m \x1b[38;5;245msleep 30\x1b[0m{s}" ++
            " · What can fx do differently?\n",
        .{
            ui_render.warning_style,
            ui_render.reset_style,
            ui_render.hint_style,
            ui_render.reset_style,
        },
    ));

    const malformed_entry_id = try startLifecycle(&runtime, alloc, 1, "malformed");
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = lifecycleId(1, "malformed"),
        .outcome = .{
            .kind = .failed,
            .summary = "write_file failed: invalid JSON arguments",
        },
    } });
    var malformed_expected: [128]u8 = undefined;
    try expectRawEntryBytes(&runtime, malformed_entry_id, try std.mem.print(
        &malformed_expected,
        "{s}●{s} write_file failed: invalid JSON arguments\n",
        .{ ui_render.red_style, ui_render.reset_style },
    ));

    const cancelled_entry_id = try startLifecycle(&runtime, alloc, 2, "cancelled");
    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = 2,
        .outcome = .interrupted,
    } });
    var cancelled_expected: [128]u8 = undefined;
    try expectRawEntryBytes(&runtime, cancelled_entry_id, try std.mem.print(
        &cancelled_expected,
        "{s}▪{s} {s}Tool cancelled{s} · What can fx do differently?\n",
        .{
            ui_render.warning_style,
            ui_render.reset_style,
            ui_render.hint_style,
            ui_render.reset_style,
        },
    ));

    const failed_entry_id = try startLifecycle(&runtime, alloc, 3, "failed");
    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = 3,
        .outcome = .failed,
    } });
    var failed_expected: [128]u8 = undefined;
    try expectRawEntryBytes(&runtime, failed_entry_id, try std.mem.print(
        &failed_expected,
        "{s}●{s} Tool failed\n",
        .{ ui_render.red_style, ui_render.reset_style },
    ));
}

test "active tool cancellation is presented immediately without closing lifecycle state" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    const ids = [_]types.ToolLifecycleId{
        lifecycleId(1, "read"),
        lifecycleId(1, "command"),
    };
    for (ids) |id| {
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = if (std.mem.eql(u8, id.call_id, "read")) "read_file" else "run_command",
            .activity_kind = if (std.mem.eql(u8, id.call_id, "read")) .read else .command,
        } });
    }

    try std.testing.expect(try runtime.presentActiveToolCancellation(alloc));
    try std.testing.expectEqual(@as(usize, 2), runtime.activeToolActivityCount());

    // Both rows show the cancel at once, and the one cancel asks once.
    var rendered = try runtime.prepareTranscriptSource(alloc, null);
    defer rendered.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "├ Cancelled") != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "└ Cancelled") != null);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, rendered.bytes, "What can fx do differently?"),
    );
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "System:") == null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "Cancelling") == null);

    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = ids[1],
        .outcome = .{ .kind = .cancelled, .summary = "Cancelled sleep 30" },
    } });
    try std.testing.expectEqual(@as(usize, 1), runtime.activeToolActivityCount());
}

test "one cancel over three running commands asks what fx can do differently once" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |terminals_before_finish| {
        var runtime = lifecycleTestRuntime();
        defer runtime.deinit(alloc);

        const ids = [_]types.ToolLifecycleId{
            lifecycleId(1, "first"),
            lifecycleId(1, "second"),
            lifecycleId(1, "third"),
        };
        const commands = [_][]const u8{ "sleep 71", "sleep 72", "sleep 73" };
        for (ids, commands) |id, command| {
            const arguments = try alloc.print("{{\"request\":{{\"action\":\"run\",\"command\":\"{s}\"}}}}", .{command});
            defer alloc.free(arguments);
            const cancelled_summary = try alloc.print("Cancelled {s}", .{command});
            defer alloc.free(cancelled_summary);
            _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = id,
                .reconciles_provisional_call_id = null,
                .tool_name = "shell",
                .activity_kind = .command,
                .arguments_json = arguments,
                .cancelled_summary = cancelled_summary,
            } });
        }
        try std.testing.expect(try runtime.presentActiveToolCancellation(alloc));
        if (terminals_before_finish) {
            for (ids) |id| {
                _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
                    .id = id,
                    .outcome = .{ .kind = .cancelled, .summary = "Cancelled" },
                } });
            }
        }
        _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
            .turn_id = 1,
            .outcome = .interrupted,
        } });

        // Each command keeps its own cancelled row, and the one cancel
        // shows one notice.
        var rendered = try runtime.prepareTranscriptSource(alloc, null);
        defer rendered.deinit(alloc);
        const plain = try plainTextForTest(alloc, rendered.bytes);
        defer alloc.free(plain);
        try std.testing.expectEqualStrings(
            "● 3 tool calls · 3 commands · 3 cancelled\n" ++
                "├ Cancelled sleep 71\n" ++
                "├ Cancelled sleep 72\n" ++
                "└ Cancelled sleep 73\n" ++
                "\n" ++
                "▪ Cancelled · What can fx do differently?",
            std.mem.trim(u8, plain, "\n"),
        );
    }
}

test "a row the cancel key showed cancelled names its call and never changes" {
    const alloc = std.testing.allocator;
    const Late = enum { cancelled, completed, failed, none };
    for ([_]Late{ .cancelled, .completed, .failed, .none }) |late| {
        for ([_]bool{ false, true }) |finish_before_terminal| {
            var runtime = lifecycleTestRuntime();
            defer runtime.deinit(alloc);

            const id = lifecycleId(1, "hold");
            _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = id,
                .reconciles_provisional_call_id = null,
                .tool_name = "shell",
                .activity_kind = .command,
                .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"./hold.sh\"}}",
                .cancelled_summary = "Cancelled ./hold.sh",
            } });
            try std.testing.expect(try runtime.presentActiveToolCancellation(alloc));
            const entry_id = runtime.toolActivityRecord(id).?.entry_id;
            const shown = try alloc.dupe(u8, rawEntryBytesForTest(&runtime, entry_id));
            defer alloc.free(shown);
            try std.testing.expect(std.mem.find(u8, shown, "Cancelled ./hold.sh") != null);
            const entry_count = runtime.notebook.entries.items.len;

            if (finish_before_terminal) {
                _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = id.turn_id, .outcome = .interrupted } });
            }
            switch (late) {
                .cancelled => _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
                    .id = id,
                    .outcome = .{ .kind = .cancelled, .summary = "Cancelled ./hold.sh" },
                    .result_memory = .{
                        .command_process_presentation = .{ .exit_code = 143 },
                        .output_handle = "hold-output",
                        .notice = "LATE_NOTICE",
                        .subagent_started = true,
                        .opened_record = .{ .kind = .run, .target = "./other.sh" },
                    },
                    .check_found_command_ended = true,
                } }),
                .completed => _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
                    .id = id,
                    .outcome = .{ .kind = .completed, .summary = "Ran ./hold.sh" },
                    .result = "exit_code=0\n",
                    .result_memory = .{ .command_process_presentation = .{ .exit_code = 0 }, .notice = "LATE_NOTICE" },
                    .check_found_command_ended = true,
                } }),
                .failed => _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
                    .id = id,
                    .outcome = .{ .kind = .failed, .summary = "./hold.sh failed" },
                } }),
                .none => {},
            }
            if (!finish_before_terminal) {
                _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = id.turn_id, .outcome = .interrupted } });
            }

            errdefer std.debug.print("late={s} finish_first={}\n", .{ @tagName(late), finish_before_terminal });
            try std.testing.expectEqualStrings(shown, rawEntryBytesForTest(&runtime, entry_id));
            try std.testing.expectEqual(entry_count, runtime.notebook.entries.items.len);
            const detail = runtime.toolDetailForEntry(entry_id).?;
            try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, detail.outcome.?);
            try std.testing.expectEqual(@as(usize, 0), runtime.activeToolActivityCount());
            // Ctrl+O still opens the output the call's own end stored.
            if (late == .cancelled) try std.testing.expectEqualStrings("hold-output", detail.result_handle.?);
            if (late == .completed) try std.testing.expect(detail.result == null);
            // Nothing else of the late end reaches what the row shows.
            try std.testing.expect(detail.notice == null);
            try std.testing.expect(!detail.subagent_started);
            try std.testing.expect(detail.opened_record == null);
            try std.testing.expect(!detail.check_found_command_ended);
            var rendered = try runtime.prepareTranscriptSource(alloc, null);
            defer rendered.deinit(alloc);
            try std.testing.expect(std.mem.find(u8, rendered.bytes, "LATE_NOTICE") == null);
        }
    }
}

test "an interrupted turn's end names a running call with its own cancelled words" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    const named = lifecycleId(1, "named");
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = named,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .cancelled_summary = "Cancelled ./hold.sh",
    } });
    const unnamed_entry_id = try startLifecycle(&runtime, alloc, 1, "unnamed");
    // A saved session's cancel shows "Cancelling…" first, and the turn can
    // end before the cancel key's final row replaces it.
    try std.testing.expect(try runtime.presentActiveToolCancelling(alloc));
    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 1, .outcome = .interrupted } });

    const named_row = rawEntryBytesForTest(&runtime, runtime.toolActivityRecord(named).?.entry_id);
    try std.testing.expect(std.mem.find(u8, named_row, "Cancelled ./hold.sh") != null);
    try std.testing.expect(std.mem.find(u8, rawEntryBytesForTest(&runtime, unnamed_entry_id), "Tool cancelled") != null);
}

test "a nameless late streamed start on a cancelled row is traced as ignored" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "ui-trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "ui_activity");

    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    const id = lifecycleId(1, "streamed");
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = "read_file",
        .activity_kind = .read,
        .cancelled_summary = "Cancelled notes.md",
    } });
    try std.testing.expect(try runtime.presentActiveToolCancellation(alloc));
    const entry_id = runtime.toolActivityRecord(id).?.entry_id;
    const shown = try alloc.dupe(u8, rawEntryBytesForTest(&runtime, entry_id));
    defer alloc.free(shown);

    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = null,
        .activity_kind = .read,
    } });
    try std.testing.expectEqualStrings(shown, rawEntryBytesForTest(&runtime, entry_id));
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    errdefer std.debug.print("trace:\n{s}\n", .{trace});
    try std.testing.expect(std.mem.find(u8, trace, "late lifecycle event ignored turn_id=1 kind=provisional") != null);
}

test "a command's status shows after its row's own line, dim and cut to the width, and an empty one, a new line of the row's own, and the call's end each take it away" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    const call = lifecycleId(1, "shell-1");
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = call,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"make release\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{ .id = call, .text = "● Running make release" } });
    const entry_id = runtime.toolActivityRecord(call).?.entry_id;
    const own = try alloc.dupe(u8, rawEntryBytesForTest(&runtime, entry_id));
    defer alloc.free(own);
    const own_line = std.mem.trimEnd(u8, own, "\n");
    const with = struct {
        fn status(a: Allocator, line: []const u8, text: []const u8) ![]u8 {
            return std.mem.concat(a, u8, &.{ line, ui_render.dim_style, " \u{00b7} ", text, ui_render.reset_style, "\n" });
        }
    };

    _ = try runtime.applyToolLifecycle(alloc, .{ .command_status = .{ .id = call, .text = "linking 3/7" } });
    const first = try with.status(alloc, own_line, "linking 3/7");
    defer alloc.free(first);
    try std.testing.expectEqualStrings(first, rawEntryBytesForTest(&runtime, entry_id));
    // The newest wins, after the row's own line, not after the last status.
    _ = try runtime.applyToolLifecycle(alloc, .{ .command_status = .{ .id = call, .text = "linking 4/7" } });
    const newer = try with.status(alloc, own_line, "linking 4/7");
    defer alloc.free(newer);
    try std.testing.expectEqualStrings(newer, rawEntryBytesForTest(&runtime, entry_id));
    // A long one is cut so the line fits the transcript's width.
    _ = try runtime.applyToolLifecycle(alloc, .{ .command_status = .{ .id = call, .text = text_utils.repeat("x", 200) } });
    const cut = rawEntryBytesForTest(&runtime, entry_id);
    try std.testing.expect(std.mem.endsWith(u8, cut, "\u{2026}\x1b[0m\n"));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(std.mem.trimEnd(u8, cut, "\n")) <= runtime.transcriptWrapCols());
    // Empty shows the row's own line alone again.
    _ = try runtime.applyToolLifecycle(alloc, .{ .command_status = .{ .id = call, .text = "" } });
    try std.testing.expectEqualStrings(own, rawEntryBytesForTest(&runtime, entry_id));

    // A new line of the row's own replaces the status, and the next one shows after it.
    _ = try runtime.applyToolLifecycle(alloc, .{ .command_status = .{ .id = call, .text = "linking 5/7" } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{ .id = call, .text = "● Running make release again" } });
    const again = try alloc.dupe(u8, rawEntryBytesForTest(&runtime, entry_id));
    defer alloc.free(again);
    try std.testing.expect(std.mem.find(u8, again, "linking") == null);
    _ = try runtime.applyToolLifecycle(alloc, .{ .command_status = .{ .id = call, .text = "linking 6/7" } });
    const after_again = try with.status(alloc, std.mem.trimEnd(u8, again, "\n"), "linking 6/7");
    defer alloc.free(after_again);
    try std.testing.expectEqualStrings(after_again, rawEntryBytesForTest(&runtime, entry_id));

    // The call's end shows its end, and a late status changes nothing.
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = call,
        .outcome = .{ .kind = .completed, .summary = "Ran make release" },
        .result = "built",
    } });
    const ended = try alloc.dupe(u8, rawEntryBytesForTest(&runtime, entry_id));
    defer alloc.free(ended);
    try std.testing.expect(std.mem.find(u8, ended, "linking") == null);
    _ = try runtime.applyToolLifecycle(alloc, .{ .command_status = .{ .id = call, .text = "late" } });
    try std.testing.expectEqualStrings(ended, rawEntryBytesForTest(&runtime, entry_id));
    // A status for a call with no row shows nothing and fails nothing.
    _ = try runtime.applyToolLifecycle(alloc, .{ .command_status = .{ .id = lifecycleId(1, "no-such-call"), .text = "lost" } });
}

test "a call's start takes a command's status away from its streamed row, and the next status shows after the start's line" {
    const alloc = std.testing.allocator;
    // The start names the streamed call itself, or the streamed call it
    // takes over under a new id.
    for ([_]?[]const u8{ null, "streamed" }) |reconciles| {
        var runtime = lifecycleTestRuntime();
        defer runtime.deinit(alloc);
        const streamed = lifecycleId(1, "streamed");
        const call = if (reconciles == null) streamed else lifecycleId(1, "shell-1");
        _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
            .id = streamed,
            .tool_name = "shell",
            .activity_kind = .command,
        } });
        _ = try runtime.applyToolLifecycle(alloc, .{ .command_status = .{ .id = streamed, .text = "early" } });
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = call,
            .reconciles_provisional_call_id = reconciles,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"action\":\"run\",\"command\":\"make release\"}",
        } });
        const entry_id = runtime.toolActivityRecord(call).?.entry_id;
        const started = try alloc.dupe(u8, rawEntryBytesForTest(&runtime, entry_id));
        defer alloc.free(started);
        errdefer std.debug.print("reconciles={?s} started={s}\n", .{ reconciles, started });
        try std.testing.expect(std.mem.find(u8, started, "early") == null);

        _ = try runtime.applyToolLifecycle(alloc, .{ .command_status = .{ .id = call, .text = "linking 3/7" } });
        const expected = try std.mem.concat(alloc, u8, &.{ std.mem.trimEnd(u8, started, "\n"), ui_render.dim_style, " \u{00b7} linking 3/7", ui_render.reset_style, "\n" });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, rawEntryBytesForTest(&runtime, entry_id));
    }
}

test "late starts and progress leave a row the cancel key showed cancelled as it is" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |streaming_at_cancel| {
        var runtime = lifecycleTestRuntime();
        defer runtime.deinit(alloc);

        const streamed = lifecycleId(1, "streamed");
        const started = lifecycleId(1, "call");
        if (streaming_at_cancel) {
            _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
                .id = streamed,
                .tool_name = "read_file",
                .activity_kind = .read,
                .cancelled_summary = "Cancelled notes.md",
            } });
        } else {
            _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = started,
                .reconciles_provisional_call_id = null,
                .tool_name = "read_file",
                .activity_kind = .read,
                .arguments_json = "{\"path\":\"notes.md\"}",
                .cancelled_summary = "Cancelled notes.md",
            } });
        }
        try std.testing.expect(try runtime.presentActiveToolCancellation(alloc));
        const entry_id = runtime.toolActivityRecord(if (streaming_at_cancel) streamed else started).?.entry_id;
        const shown = try alloc.dupe(u8, rawEntryBytesForTest(&runtime, entry_id));
        defer alloc.free(shown);
        try std.testing.expect(std.mem.find(u8, shown, "Cancelled notes.md") != null);
        const shown_tool = try alloc.dupe(u8, runtime.toolDetailForEntry(entry_id).?.tool_name);
        defer alloc.free(shown_tool);
        const entry_count = runtime.notebook.entries.items.len;

        if (streaming_at_cancel) {
            _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
                .id = streamed,
                .tool_name = "grep_files",
                .activity_kind = .list,
                .arguments_json = "{\"pattern\":\"LATE\"}",
                .cancelled_summary = "Cancelled LATE",
            } });
            try std.testing.expectEqualStrings(shown, rawEntryBytesForTest(&runtime, entry_id));
        }
        // The real start, renamed from the streamed one when there was one.
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = started,
            .reconciles_provisional_call_id = if (streaming_at_cancel) streamed.call_id else null,
            .tool_name = "grep_files",
            .activity_kind = .list,
            .arguments_json = "{\"pattern\":\"LATE\"}",
            .mcp_tool = .{ .server = "late_server", .tool = "late_tool" },
            .cancelled_summary = "Cancelled LATE",
        } });
        try std.testing.expectEqualStrings(shown, rawEntryBytesForTest(&runtime, entry_id));
        _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{ .id = started, .text = "● Searching LATE" } });
        try std.testing.expectEqualStrings(shown, rawEntryBytesForTest(&runtime, entry_id));

        // The call's own end still finds the row, and keeps it too.
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = started,
            .outcome = .{ .kind = .completed, .summary = "Searched LATE" },
        } });
        _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 1, .outcome = .interrupted } });

        errdefer std.debug.print("streaming_at_cancel={}\n", .{streaming_at_cancel});
        try std.testing.expectEqualStrings(shown, rawEntryBytesForTest(&runtime, entry_id));
        try std.testing.expectEqual(entry_count, runtime.notebook.entries.items.len);
        try std.testing.expectEqual(@as(usize, 0), runtime.activeToolActivityCount());
        const detail = runtime.toolDetailForEntry(entry_id).?;
        try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, detail.outcome.?);
        try std.testing.expectEqualStrings(shown_tool, detail.tool_name);
        try std.testing.expectEqual(types.ToolActivityKind.read, detail.activity_kind.?);
        try std.testing.expect(detail.mcp_server == null);
        try std.testing.expectEqualStrings("Cancelled notes.md", detail.cancelled_summary.?);
    }
}

test "a late start and the names it brings leave a row that shows its end as it is" {
    const alloc = std.testing.allocator;
    const late = struct {
        const arguments = "{\"command\":\"sleep 30\"}";
        fn start(call_id: []const u8) @FieldType(types.ToolLifecycleEvent, "authoritative_started") {
            return .{
                .id = lifecycleId(1, call_id),
                .reconciles_provisional_call_id = null,
                .tool_name = "run_command",
                .activity_kind = .command,
                .arguments_json = arguments,
                .mcp_tool = .{ .server = "late_server", .tool = "late_tool" },
                .cancelled_summary = "Cancelled late",
            };
        }
    };

    // The control: a running row takes the command's name.
    {
        var runtime = lifecycleTestRuntime();
        defer runtime.deinit(alloc);
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = late.start("live") });
        runtime.nameStartedCommand(alloc, .{}, "/tmp", null, late.start("live"));
        const detail = runtime.toolDetailForEntry(runtime.toolActivityRecord(lifecycleId(1, "live")).?.entry_id).?;
        try std.testing.expect(detail.command_display != null);
    }

    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    for ([_][]const u8{ "ended", "cancelled" }) |call_id| {
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = lifecycleId(1, call_id),
            .reconciles_provisional_call_id = null,
            .tool_name = "run_command",
            .activity_kind = .command,
            .arguments_json = late.arguments,
        } });
    }
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = lifecycleId(1, "ended"),
        .outcome = .{ .kind = .completed, .summary = "Ran sleep 30" },
    } });
    try std.testing.expect(try runtime.presentActiveToolCancellation(alloc));
    var before = try runtime.prepareTranscriptSource(alloc, null);
    defer before.deinit(alloc);
    const before_bytes = try alloc.dupe(u8, before.bytes);
    defer alloc.free(before_bytes);

    for ([_][]const u8{ "ended", "cancelled" }) |call_id| {
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = late.start(call_id) });
        runtime.nameStartedCommand(alloc, .{}, "/tmp", null, late.start(call_id));
        errdefer std.debug.print("row={s}\n", .{call_id});
        const detail = runtime.toolDetailForEntry(runtime.toolActivityRecord(lifecycleId(1, call_id)).?.entry_id).?;
        try std.testing.expect(detail.command_display == null);
        try std.testing.expect(detail.command_action_label == null);
        try std.testing.expect(detail.mcp_server == null);
        try std.testing.expect(detail.cancelled_summary == null);
    }
    var after = try runtime.prepareTranscriptSource(alloc, null);
    defer after.deinit(alloc);
    try std.testing.expectEqualStrings(before_bytes, after.bytes);
}

test "a late start that renames a nameless cancelled row keeps the name the row shows" {
    const alloc = std.testing.allocator;
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    const streamed = lifecycleId(1, "streamed");
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = streamed,
        .tool_name = null,
        .activity_kind = .read,
    } });
    try std.testing.expect(try runtime.presentActiveToolCancellation(alloc));
    const started = lifecycleId(1, "call");
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = started,
        .reconciles_provisional_call_id = streamed.call_id,
        .tool_name = "grep_files",
        .activity_kind = .read,
    } });
    const record = runtime.toolActivityRecord(started).?;
    const detail = runtime.toolDetailForEntry(record.entry_id).?;
    try std.testing.expectEqualStrings(detail.tool_name, record.tool_name.?);
}

fn rawEntryBytesForTest(runtime: *const TranscriptRuntime, entry_id: u32) []const u8 {
    for (runtime.notebook.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) return entry.raw_bytes.bytes;
    }
    unreachable;
}

test "post-cancel sibling settlement keeps the cancelled row and closes the sibling once" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |sibling_reports_terminal| {
        var runtime = lifecycleTestRuntime();
        defer runtime.deinit(alloc);

        const first = lifecycleId(1, "first");
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = first,
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
        } });
        try std.testing.expect(try runtime.presentActiveToolCancellation(alloc));
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = first,
            .outcome = .{ .kind = .completed, .summary = "Read first" },
        } });

        const sibling = lifecycleId(1, "sibling");
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = sibling,
            .reconciles_provisional_call_id = null,
            .tool_name = "grep_files",
            .activity_kind = .read,
        } });
        if (sibling_reports_terminal) {
            _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
                .id = sibling,
                .outcome = .{ .kind = .cancelled, .summary = "Search cancelled" },
            } });
        }
        _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
            .turn_id = first.turn_id,
            .outcome = .interrupted,
        } });

        // The first row keeps the cancelled end it showed; the sibling,
        // started after the cancel, shows its own cancelled end. The one
        // cancel asks once.
        var rendered = try runtime.prepareTranscriptSource(alloc, null);
        defer rendered.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, rendered.bytes, "├ Cancelled") != null);
        try std.testing.expect(std.mem.find(u8, rendered.bytes, if (sibling_reports_terminal) "└ Search cancelled" else "└ Tool cancelled") != null);
        try std.testing.expectEqual(
            @as(usize, 1),
            std.mem.count(u8, rendered.bytes, "What can fx do differently?"),
        );
        // The notice reads as the turn's own, not as the sibling's words.
        const plain = try plainTextForTest(alloc, rendered.bytes);
        defer alloc.free(plain);
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, plain, "\n"), "\n\n▪ Cancelled · What can fx do differently?"));
        try std.testing.expectEqual(
            @as(usize, 0),
            std.mem.count(u8, rendered.bytes, "Read first"),
        );
        try std.testing.expect(runtime.notebook.entries.last().?.raw_bytes.class != RawEntryClass.turn_cancellation);
    }
}

test "late zero-output command settlement adds no entry under its cancelled row" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |finish_before_terminal| {
        var runtime = lifecycleTestRuntime();
        defer runtime.deinit(alloc);

        const id = lifecycleId(1, "zero-output-command");
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"true\"}}",
        } });
        try std.testing.expect(try runtime.presentActiveToolCancellation(alloc));
        if (finish_before_terminal) {
            _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
                .turn_id = id.turn_id,
                .outcome = .interrupted,
            } });
        }
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .completed, .summary = "Ran true" },
            .result = "exit_code=0\n",
            .result_memory = .{
                .command_process_presentation = .{ .exit_code = 0 },
            },
        } });
        if (!finish_before_terminal) {
            _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
                .turn_id = id.turn_id,
                .outcome = .interrupted,
            } });
        }

        var rendered = try runtime.prepareTranscriptSource(alloc, null);
        defer rendered.deinit(alloc);
        try std.testing.expectEqual(
            @as(usize, 1),
            std.mem.count(u8, rendered.bytes, "What can fx do differently?"),
        );
        try std.testing.expectEqual(
            @as(usize, 0),
            std.mem.count(u8, rendered.bytes, "Ran "),
        );
        const detail = runtime.toolDetailForEntry(runtime.toolActivityRecord(id).?.entry_id).?;
        try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, detail.outcome.?);
        try std.testing.expect(detail.command_process_presentation == null);
        try std.testing.expect(detail.command_output_entry_id == null);
        for (runtime.notebook.entries.items, 0..) |entry, entry_index| {
            for (runtime.notebook.entries.items[entry_index + 1 ..]) |other| {
                try std.testing.expect(entry.id() != other.id());
            }
        }
    }
}

fn checkLateZeroOutputCommandCancellationAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    const id = lifecycleId(1, "allocation-command");
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"true\"}}",
    } });
    try std.testing.expect(try runtime.presentActiveToolCancellation(alloc));
    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = id.turn_id,
        .outcome = .interrupted,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran true" },
        .result = "exit_code=0\n",
        .result_memory = .{
            .command_process_presentation = .{ .exit_code = 0 },
        },
    } });

    const detail = runtime.toolDetailForEntry(runtime.toolActivityRecord(id).?.entry_id).?;
    try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, detail.outcome.?);
    try std.testing.expect(detail.command_output_entry_id == null);
    var rendered = try runtime.prepareTranscriptSource(alloc, null);
    defer rendered.deinit(alloc);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, rendered.bytes, "What can fx do differently?"),
    );
}

fn checkLateZeroOutputCommandCancellationAllocationFailures(alloc: Allocator) !void {
    return checkLateZeroOutputCommandCancellationAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "late zero-output command cancellation remains atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkLateZeroOutputCommandCancellationAllocationFailures,
        .{},
    );
}

fn expectRawEntryBytes(
    runtime: *const TranscriptRuntime,
    entry_id: u32,
    expected: []const u8,
) !void {
    for (runtime.notebook.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) {
            try std.testing.expectEqualStrings(expected, entry.raw_bytes.bytes);
            return;
        }
    }
    return error.TestExpectedEqual;
}

fn transcriptContainsEntry(runtime: *const TranscriptRuntime, entry_id: u32) bool {
    for (runtime.notebook.entries.items) |entry| {
        if (entry.id() == entry_id) return true;
    }
    return false;
}

fn checkLifecycleRepositionAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "ALLOCATION TRANSCRIPT 01\n" ++
            "ALLOCATION TRANSCRIPT 02\n" ++
            "ALLOCATION TRANSCRIPT 03\n" ++
            "ALLOCATION TRANSCRIPT 04\n" ++
            "ALLOCATION TRANSCRIPT 05\n" ++
            "ALLOCATION TRANSCRIPT 06\n",
        .subagent_status,
    );
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        testSelection(0),
        0,
        4,
        1,
        1,
    );

    const id = lifecycleId(93, "allocation-command");
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = "run_command",
        .activity_kind = .command,
    } });
    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "permissions",
        .tone = .success,
        .body = "Auto agent approved this request: Running command.",
        .visibility = .full_only,
    });

    var source_before = try runtime.prepareTranscriptSource(std.testing.allocator, null);
    defer source_before.deinit(std.testing.allocator);
    const diagnostic_before = runtime.transcriptCommitDiagnostic();
    _ = runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"seq 1 1\"}",
        .place_after_current_transcript = true,
    } }) catch |err| {
        var source_after = try runtime.prepareTranscriptSource(std.testing.allocator, null);
        defer source_after.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(source_before.bytes, source_after.bytes);
        try std.testing.expectEqualDeep(
            diagnostic_before,
            runtime.transcriptCommitDiagnostic(),
        );
        try std.testing.expect(runtime.toolActivityRecord(id).?.phase == .provisional);
        return err;
    };

    try std.testing.expect(runtime.toolActivityRecord(id).?.phase == .authoritative);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.transcriptCommitDiagnostic().state,
    );
}

fn checkLifecycleRepositionAllocationFailures(alloc: Allocator) !void {
    return checkLifecycleRepositionAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "coalesced approval lifecycle reposition is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkLifecycleRepositionAllocationFailures,
        .{},
    );
}

test "lifecycle pin cleanup preserves a capped canonical anchor without pruning" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(48, 12, 8),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 64 },
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    const long_tail = try makeLongPastePrompt(alloc, 40);
    defer alloc.free(long_tail);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        long_tail,
        .subagent_status,
    );
    const id = lifecycleId(94, "cleanup-command");
    _ = try startLifecycle(&runtime, alloc, id.turn_id, id.call_id);
    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = id.turn_id,
        .outcome = .completed,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Cleanup complete" },
    } });

    var metrics = Metrics{};
    var committed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer committed_source.deinit(alloc);
    try std.testing.expect(committed_source.recorded_entries_authoritative);
    try std.testing.expect(committed_source.bytes.len > runtime.notebook.transcript.items.len);
    var committed_prepared_source = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer committed_prepared_source.deinit(alloc);
    var committed_prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &committed_prepared_source,
        .{ .top = runtime.owned_top_row, .bottom = runtime.layout.content_bottom },
    );
    defer committed_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_source.bytes,
        committed_prepared.selection,
        preparedVisualOffsetForTest(&committed_prepared),
        committed_prepared.cursor.cursor_row,
        committed_prepared.cursor.cursor_col,
        1,
    );
    const committed_diagnostic = runtime.transcriptCommitDiagnostic();

    try runtime.finishLifecycleBatch(alloc);

    try std.testing.expectEqualDeep(
        committed_diagnostic,
        runtime.transcriptCommitDiagnostic(),
    );
    try std.testing.expectEqual(@as(usize, 0), runtime.lifecyclePinCount());
    try std.testing.expectEqual(@as(usize, 0), runtime.toolActivityRecordCount());
    var cleaned_source = try runtime.prepareTranscriptSource(alloc, null);
    defer cleaned_source.deinit(alloc);
    try std.testing.expectEqualStrings(committed_source.bytes, cleaned_source.bytes);
}

fn checkLifecycleAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    const existing = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "existing transcript state\n",
        .subagent_status,
    );
    const entry_id = startLifecycle(&runtime, alloc, 1, "transaction") catch |err| {
        try std.testing.expectEqual(@as(usize, 0), runtime.toolActivityRecordCount());
        try std.testing.expectEqual(@as(usize, 0), runtime.lifecyclePinCount());
        try expectRawEntryBytes(&runtime, existing, "existing transcript state\n");
        return err;
    };
    _ = runtime.applyToolLifecycle(alloc, .{ .progress = .{
        .id = lifecycleId(1, "transaction"),
        .text = "● Reading updated",
    } }) catch |err| {
        try std.testing.expect(isLifecyclePinnedForTest(&runtime, entry_id));
        try std.testing.expect(std.mem.find(
            u8,
            transcript_store.toolStatusEntryLabel(&runtime, entry_id).?,
            "updated",
        ) == null);
        return err;
    };
    _ = runtime.applyToolLifecycle(alloc, .{
        .turn_finished = .{ .turn_id = 1, .outcome = .completed },
    }) catch |err| {
        try expectRawEntryBytes(&runtime, entry_id, "● Reading updated\n");
        try std.testing.expect(isLifecyclePinnedForTest(&runtime, entry_id));
        return err;
    };
    runtime.finishLifecycleBatch(alloc) catch |err| {
        try std.testing.expect(runtime.toolActivityRecord(lifecycleId(1, "transaction")) != null);
        try std.testing.expect(isLifecyclePinnedForTest(&runtime, entry_id));
        return err;
    };
    try std.testing.expect(runtime.toolActivityRecord(lifecycleId(1, "transaction")) == null);
    try std.testing.expect(!isLifecyclePinnedForTest(&runtime, entry_id));
}

fn checkLifecycleAllocationFailures(alloc: Allocator) !void {
    return checkLifecycleAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "transcript lifecycle transactions are atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkLifecycleAllocationFailures,
        .{},
    );
}

fn checkLateTerminalFallbackAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    const id = lifecycleId(1, "late-terminal");

    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    const entry_id = runtime.toolActivityRecord(id).?.entry_id;
    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = 1,
        .outcome = .completed,
    } });

    _ = runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Late completion" },
        .result = "late result",
    } }) catch |err| {
        try expectRawEntryBytes(&runtime, entry_id, "● Tool was not executed\n");
        const detail = runtime.toolDetailForEntry(entry_id).?;
        try std.testing.expect(detail.result == null);
        try std.testing.expectEqual(
            transcript_blocks.ToolFallbackDisposition.not_executed,
            detail.fallback_disposition.?,
        );
        var compact = try runtime.prepareTranscriptSource(std.testing.allocator, null);
        defer compact.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.find(u8, compact.bytes, "Tool was not executed") != null);
        return err;
    };

    var expected: [128]u8 = undefined;
    try expectRawEntryBytes(&runtime, entry_id, try std.mem.print(
        &expected,
        "{s}●{s} Late completion\n",
        .{ ui_render.system_notice_text_style, ui_render.reset_style },
    ));
    const detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqualStrings("late result", detail.result.?);
    try std.testing.expect(detail.fallback_disposition == null);
    var compact = try runtime.prepareTranscriptSource(std.testing.allocator, null);
    defer compact.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "Tool was not executed") == null);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "Late completion") != null);
}

fn checkLateTerminalFallbackAllocationFailures(alloc: Allocator) !void {
    return checkLateTerminalFallbackAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "late terminal fallback replacement is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkLateTerminalFallbackAllocationFailures,
        .{},
    );
}

fn checkProvisionalTerminalAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    const id = lifecycleId(1, "provisional-terminal");

    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    const entry_id = runtime.toolActivityRecord(id).?.entry_id;
    const entries_before = runtime.notebook.entries.items.len;
    const next_entry_id_before = runtime.notebook.next_entry_id;

    _ = runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Read provisional file" },
        .result = "provisional result",
    } }) catch |err| {
        try std.testing.expect(runtime.toolActivityRecord(id).?.phase == .provisional);
        try std.testing.expectEqual(entries_before, runtime.notebook.entries.items.len);
        try std.testing.expectEqual(next_entry_id_before, runtime.notebook.next_entry_id);
        const detail = runtime.toolDetailForEntry(entry_id).?;
        try std.testing.expectEqualStrings("read_file", detail.tool_name);
        try std.testing.expectEqual(types.ToolActivityKind.read, detail.activity_kind.?);
        try std.testing.expect(detail.result == null);
        try std.testing.expect(detail.outcome == null);
        const status = transcript_store.toolStatusEntryLabel(&runtime, entry_id).?;
        try std.testing.expect(std.mem.find(u8, status, "read_file") != null);
        try std.testing.expect(std.mem.find(u8, status, "Read provisional file") == null);
        return err;
    };

    try std.testing.expect(runtime.toolActivityRecord(id).?.phase == .terminal);
    try std.testing.expectEqual(entries_before, runtime.notebook.entries.items.len);
    try std.testing.expectEqual(next_entry_id_before, runtime.notebook.next_entry_id);
    const detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqualStrings("read_file", detail.tool_name);
    try std.testing.expectEqualStrings("provisional result", detail.result.?);
    try std.testing.expectEqual(types.ToolOutcomeKind.completed, detail.outcome.?);
}

fn checkProvisionalTerminalAllocationFailures(alloc: Allocator) !void {
    return checkProvisionalTerminalAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "provisional terminal admission is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkProvisionalTerminalAllocationFailures,
        .{},
    );
}

fn checkCommandProcessTerminalAllocationFailuresImpl(alloc: Allocator) !void {
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);
    const id = lifecycleId(1, "command-process-terminal");

    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"true\"}",
    } });
    const entry_id = runtime.toolActivityRecord(id).?.entry_id;
    const entries_before = runtime.notebook.entries.items.len;
    const blocks_before = runtime.notebook.command_output_blocks.items.len;
    const next_entry_id_before = runtime.notebook.next_entry_id;

    _ = runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran true" },
        .result_memory = .{ .command_process_presentation = .{ .exit_code = 0 } },
    } }) catch |err| {
        try std.testing.expect(runtime.toolActivityRecord(id).?.phase == .authoritative);
        try std.testing.expectEqual(entries_before, runtime.notebook.entries.items.len);
        try std.testing.expectEqual(blocks_before, runtime.notebook.command_output_blocks.items.len);
        try std.testing.expectEqual(next_entry_id_before, runtime.notebook.next_entry_id);
        const detail = runtime.toolDetailForEntry(entry_id).?;
        try std.testing.expect(detail.command_process_presentation == null);
        try std.testing.expect(detail.command_output_entry_id == null);
        const status = transcript_store.toolStatusEntryLabel(&runtime, entry_id).?;
        try std.testing.expect(std.mem.find(u8, status, "run_command") != null);
        try std.testing.expect(std.mem.find(u8, status, "\x1b[38;5;250mtrue\x1b[39m") == null);
        return err;
    };

    try std.testing.expect(runtime.toolActivityRecord(id).?.phase == .terminal);
    try std.testing.expectEqual(entries_before + 1, runtime.notebook.entries.items.len);
    try std.testing.expectEqual(blocks_before + 1, runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(next_entry_id_before + 1, runtime.notebook.next_entry_id);
    const detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqual(
        types.CommandProcessPresentation{ .exit_code = 0 },
        detail.command_process_presentation.?,
    );
    try std.testing.expectEqual(next_entry_id_before, detail.command_output_entry_id.?);
    try std.testing.expectEqual(next_entry_id_before, runtime.notebook.command_output_blocks.items[0].entry_id.?);
}

fn checkCommandProcessTerminalAllocationFailures(alloc: Allocator) !void {
    return checkCommandProcessTerminalAllocationFailuresImpl(alloc) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

test "command process terminal admission is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkCommandProcessTerminalAllocationFailures,
        .{},
    );
}

test "parallel lifecycle progress keeps bounded allocations and pins" {
    const backing = testing_allocator.no_resize;
    var counted = std.testing.FailingAllocator.init(backing, .{});
    const alloc = counted.allocator();
    var runtime = lifecycleTestRuntime();
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "unrelated output retained near the configured transcript cap\n",
        .subagent_status,
    );
    const first_entry_id = try startLifecycle(&runtime, alloc, 1, call_ids[0]);
    const second_entry_id = try startLifecycle(&runtime, alloc, 1, call_ids[1]);
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.tool_details.items.len);
    try std.testing.expect(runtime.toolDetailForEntry(first_entry_id) != null);
    try std.testing.expect(runtime.toolDetailForEntry(second_entry_id) != null);
    const capacity_after_start = runtime.notebook.tool_details.capacity;
    const progress_text = "● Reading progress " ++ text_utils.repeat("x", 256);
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{
        .id = lifecycleId(1, call_ids[0]),
        .text = progress_text,
    } });
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.tool_details.items.len);
    try std.testing.expectEqual(capacity_after_start, runtime.notebook.tool_details.capacity);

    var allocations_before_progress = counted.allocations;
    for (0..120) |index| {
        if (index == 20) allocations_before_progress = counted.allocations;
        _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{
            .id = lifecycleId(1, call_ids[index % call_ids.len]),
            .text = "● Reading progress",
        } });
        try std.testing.expectEqual(capacity_after_start, runtime.notebook.tool_details.capacity);
    }
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.tool_details.items.len);
    try std.testing.expect(runtime.toolDetailForEntry(first_entry_id) != null);
    try std.testing.expect(runtime.toolDetailForEntry(second_entry_id) != null);
    try std.testing.expect(counted.allocations - allocations_before_progress <= 600);
    try std.testing.expectEqual(@as(usize, 2), runtime.lifecyclePinCount());
}

const call_ids = [_][]const u8{ "first", "second" };

test "streaming assistant finality releases complete rows and holds only the partial tail" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 10, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    _ = try runtime.streamAssistantChunk(
        alloc,
        &metrics,
        "first finalized row\nsecond finalized row\npartial tail",
    );

    var partial_source = try runtime.prepareTranscriptSource(alloc, null);
    defer partial_source.deinit(alloc);
    const partial_start = std.mem.find(u8, partial_source.bytes, "  partial tail") orelse
        return error.TestExpectedPartialAssistantTail;
    try std.testing.expectEqual(
        @as(?usize, partial_start),
        runtime.notebook.transcript_release.finality_floor_at_or_after(
            partial_source.finality,
            runtime.finalizedToolTurnWatermark(),
            null,
            0,
        ),
    );

    _ = try runtime.streamAssistantChunk(alloc, &metrics, "\n");
    var completed_source = try runtime.prepareTranscriptSource(alloc, null);
    defer completed_source.deinit(alloc);
    try std.testing.expectEqual(
        @as(?usize, completed_source.bytes.len),
        runtime.notebook.transcript_release.finality_floor_at_or_after(
            completed_source.finality,
            runtime.finalizedToolTurnWatermark(),
            null,
            0,
        ),
    );
}

test "blank streaming assistant tail keeps finality inside the prepared source" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 10, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "stable history\n", .unknown_raw);
    var metrics: Metrics = .{};
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "   ");

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(
        @as(?usize, source.bytes.len),
        runtime.notebook.transcript_release.finality_floor_at_or_after(
            source.finality,
            runtime.finalizedToolTurnWatermark(),
            null,
            0,
        ),
    );
}

test "empty assistant tail leaves the complete prepared source final" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 10, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "stable history\n", .unknown_raw);
    _ = try transcript_store.appendAssistantTurnEntryForTest(&runtime, alloc);

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(
        @as(?usize, source.bytes.len),
        runtime.notebook.transcript_release.finality_floor_at_or_after(
            source.finality,
            runtime.finalizedToolTurnWatermark(),
            null,
            0,
        ),
    );
}

test "native history defers partial assistant paints but publishes hard lines" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 10, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        "history\n",
        testSelection(1),
        1,
        4,
        1,
        1,
    );
    var metrics: Metrics = .{};
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "partial");
    try std.testing.expect(!runtime.render_requests.hasReason(.transcript));

    _ = try runtime.streamAssistantChunk(alloc, &metrics, " line\n");
    try std.testing.expect(runtime.render_requests.hasReason(.transcript));
}

test "streaming assistant finality keeps soft wraps of a partial hard line mutable" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(12, 10, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    _ = try runtime.streamAssistantChunk(
        alloc,
        &metrics,
        "finalized row\npartial tail wraps across several visual rows",
    );

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    const partial_start = std.mem.find(u8, source.bytes, "  partial") orelse
        return error.TestExpectedWrappedPartialAssistantTail;
    try std.testing.expectEqual(
        @as(?usize, partial_start),
        runtime.notebook.transcript_release.finality_floor_at_or_after(
            source.finality,
            runtime.finalizedToolTurnWatermark(),
            null,
            0,
        ),
    );
}

test "finality floor holds unfenced tool turn across quiet ticks and settles after the fence" {
    try expectUnfencedToolGroup(true);
}

test "a tall live tool group with all results releases on the first paint and not again" {
    try expectUnfencedToolGroup(false);
}

fn expectUnfencedToolGroup(first_running: bool) !void {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(60, 10, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    for (0..6) |index| {
        var line: [32]u8 = undefined;
        const text = try std.mem.print(&line, "final context {d:0>2}\n", .{index});
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, text, .unknown_raw);
    }
    var base_source = try runtime.prepareTranscriptSource(alloc, null);
    defer base_source.deinit(alloc);
    var base_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &base_source);
    defer base_prepared.deinit(alloc);
    try commitPreparedForTest(&runtime, alloc, &base_source, &base_prepared);

    var turn_call_ids: [8][12]u8 = undefined;
    for (0..8) |index| {
        const call_id = try std.mem.print(&turn_call_ids[index], "t2-call-{d:0>2}", .{index});
        const id = types.ToolLifecycleId{ .turn_id = 2, .call_id = call_id };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .presentation_group_id = .{ .turn_id = 2, .anchor_step_id = 1 },
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
        } });
        if (first_running and index == 0) continue;
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .completed, .summary = "Read one file" },
        } });
    }
    try runtime.finishLifecycleBatch(alloc);
    try std.testing.expectEqual(@as(u64, 0), runtime.finalizedToolTurnWatermark());

    if (!first_running) runtime.tail_preview_max_rows = runtime.layout.content_bottom;
    var live_source = try runtime.prepareTranscriptSource(alloc, null);
    defer live_source.deinit(alloc);
    var live_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &live_source);
    defer live_prepared.deinit(alloc);
    try commitPreparedForTest(&runtime, alloc, &live_source, &live_prepared);

    const held = runtime.transcript_commit_state.stable;
    // An unclosed live tool group holds its finality floor so it never splits
    // into multiple headers mid-turn (UI-4.11).
    try std.testing.expect(held.visual_offset > held.history_visual_offset);

    // A quiet tick must neither replay finished rows nor release an active call.
    var quiet_source = try runtime.prepareTranscriptSource(alloc, null);
    defer quiet_source.deinit(alloc);
    var quiet_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &quiet_source);
    defer quiet_prepared.deinit(alloc);
    const quiet_facts = runtime.planTranscriptScrollForFrame(&quiet_prepared, false, false);
    try std.testing.expect(quiet_facts.source_compatible);
    if (!first_running) {
        try std.testing.expectEqual(@as(u32, 0), quiet_facts.semantic_rows);
        try std.testing.expect(quiet_facts.finality_hold);
        try commitPreparedForTest(&runtime, alloc, &quiet_source, &quiet_prepared);
        try std.testing.expectEqual(held.history_visual_offset, runtime.transcript_commit_state.stable.history_visual_offset);
        return;
    }
    try std.testing.expectEqual(@as(u32, 0), quiet_facts.semantic_rows);
    try std.testing.expect(quiet_facts.finality_hold);

    // A later mutation of the same group still releases nothing.
    const late_call = types.ToolLifecycleId{ .turn_id = 2, .call_id = "t2-late" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = late_call,
        .presentation_group_id = .{ .turn_id = 2, .anchor_step_id = 1 },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = late_call,
        .outcome = .{ .kind = .completed, .summary = "Read late file" },
    } });
    try runtime.finishLifecycleBatch(alloc);
    var mutated_source = try runtime.prepareTranscriptSource(alloc, null);
    defer mutated_source.deinit(alloc);
    var mutated_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &mutated_source);
    defer mutated_prepared.deinit(alloc);
    const mutated_facts = runtime.planTranscriptScrollForFrame(&mutated_prepared, false, false);
    try std.testing.expectEqual(@as(u32, 0), mutated_facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), mutated_facts.planned_rows);
    try commitPreparedForTest(&runtime, alloc, &mutated_source, &mutated_prepared);

    // The fence and the final mutation arrive in one batch: the first
    // post-fence frame is byte-incompatible and must hold (zero release),
    // re-anchoring on the final flow.
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = .{ .turn_id = 2, .call_id = "t2-call-00" },
        .outcome = .{ .kind = .completed, .summary = "Read one file" },
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = 2,
        .outcome = .completed,
    } });
    try runtime.finishLifecycleBatch(alloc);
    try std.testing.expectEqual(@as(u64, 2), runtime.finalizedToolTurnWatermark());

    // The debt settles on the first eligible frame after the fence: the
    // same frame when the fence publication changed no bytes, or the frame
    // after a byte-incompatible publication re-anchors (Phase A then B).
    var released: u32 = 0;
    for (0..2) |frame_index| {
        var frame_source = try runtime.prepareTranscriptSource(alloc, null);
        defer frame_source.deinit(alloc);
        var frame_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &frame_source);
        defer frame_prepared.deinit(alloc);
        const frame_facts = runtime.planTranscriptScrollForFrame(&frame_prepared, false, false);
        if (!frame_facts.source_compatible) {
            // Phase A: zero release while the anchor is stale.
            try std.testing.expectEqual(@as(u32, 0), frame_facts.semantic_rows);
            try std.testing.expectEqual(@as(u16, 0), frame_facts.planned_rows);
            try std.testing.expect(frame_facts.finality_hold);
            try std.testing.expectEqual(@as(usize, 0), frame_index);
        }
        released += frame_facts.semantic_rows;
        try commitPreparedForTest(&runtime, alloc, &frame_source, &frame_prepared);
    }
    try std.testing.expect(released > 0);
    const settled = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(settled.visual_offset, settled.history_visual_offset);
}

const debt_base_flow =
    "row-00\nrow-01\nrow-02\nrow-03\n" ++
    "row-04\nrow-05\nrow-06\nrow-07\n" ++
    "row-08\nrow-09\nrow-10\nrow-11\n";
const debt_mid_rows = "row-12\nrow-13\nrow-14\n";
const debt_grown_flow = debt_base_flow ++ debt_mid_rows ++ "row-15\n";
// Each rewrite changes the last row it has in common with the one before, so
// it is not a prefix growth, and leaves the rows a replay would write intact.
const debt_rewrite_1_flow = debt_base_flow ++ debt_mid_rows ++ "row-15 rewrite 1\n";
const debt_rewrite_2_flow = debt_base_flow ++ debt_mid_rows ++ "row-15 rewrite 2\nrow-16\n";
const debt_rewrite_3_flow = debt_base_flow ++ debt_mid_rows ++ "row-15 rewrite 3\nrow-16\nrow-17\n";
const debt_growth_flow = debt_rewrite_2_flow ++ "row-17\n";

const debt_history_for_test: u32 = 8;

/// Leaves a stable anchor whose history trails the viewport by four rows, the
/// way a recovery does: a frame whose terminal write fails leaves a receipt
/// that owes rows, and the next frame, over a rewritten source, drops that
/// debt and commits stable. The receipt keeps count of the rows it dropped,
/// so the anchor carries the catch-up flag.
fn leaveHistoryDebtForTest(runtime: *TranscriptRuntime, alloc: Allocator) !void {
    var base = try testSource(alloc, debt_base_flow, runtime.layout.cols);
    defer base.deinit(alloc);
    var base_prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &base);
    defer base_prepared.deinit(alloc);
    try commitPreparedForTest(runtime, alloc, &base, &base_prepared);

    var grown = try testSource(alloc, debt_grown_flow, runtime.layout.cols);
    defer grown.deinit(alloc);
    var grown_prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &grown);
    defer grown_prepared.deinit(alloc);
    try commitPreparedPartiallyForTest(runtime, alloc, &grown, &grown_prepared);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        runtime.transcriptCommitDiagnostic().state,
    );

    var rewritten = try testSource(alloc, debt_rewrite_1_flow, runtime.layout.cols);
    defer rewritten.deinit(alloc);
    var rewritten_prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &rewritten);
    defer rewritten_prepared.deinit(alloc);
    try commitPreparedForTest(runtime, alloc, &rewritten, &rewritten_prepared);
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(debt_history_for_test, anchor.history_visual_offset);
    try std.testing.expectEqual(debt_history_for_test + 4, anchor.visual_offset);
    try std.testing.expect(anchor.history_catchup_pending);
    try std.testing.expect(!anchor.normal_buffer_recovery_pending);
}

/// Clears the catch-up flag of the anchor `leaveHistoryDebtForTest` leaves, so
/// no frame is asked to replay the rows between its history and its viewport.
/// A recovery from an invalid origin still leaves an anchor like that, and a
/// frame over it must hold those rows instead of scrolling rows nothing writes.
fn unflagHistoryDebtForTest(runtime: *TranscriptRuntime) void {
    runtime.transcript_commit_state.stable.history_catchup_pending = false;
}

/// Commits one more rewritten frame over the debt. It cannot replay the owed
/// rows, so it holds them and flags the next frame to replay.
fn holdHistoryDebtForTest(runtime: *TranscriptRuntime, alloc: Allocator) !void {
    var source = try testSource(alloc, debt_rewrite_2_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &source);
    defer prepared.deinit(alloc);
    try commitPreparedForTest(runtime, alloc, &source, &prepared);
    const held = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(debt_history_for_test, held.history_visual_offset);
    try std.testing.expect(held.visual_offset > held.history_visual_offset);
    try std.testing.expect(held.history_catchup_pending);
}

const DebtFrameForTest = struct {
    semantic_rows: u32,
    terminal_scroll_rows: u16,
    appends: bool,
    history_visual_offset: u32,
};

/// Plans and seals one frame over `flow` without committing it.
fn sealDebtFrameForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    flow: []const u8,
    destructive: bool,
) !DebtFrameForTest {
    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(runtime, prepared.selection);
    if (destructive) {
        try plan.invalidation.append(.{
            .reason = .external_clear,
            .top = runtime.owned_top_row,
            .bottom = runtime.layout.content_bottom,
        });
    }
    var transition = try resolveAndSealTranscriptTransitionForTest(
        runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    return .{
        .semantic_rows = facts.semantic_rows,
        .terminal_scroll_rows = scroll_plan.terminal_scroll_rows,
        .appends = !transition.document_append.isEmpty(),
        .history_visual_offset = transition.history_visual_offset,
    };
}

fn expectDebtFrameHeld(frame: DebtFrameForTest) !void {
    // Rows above the viewport sit on no screen, so a frame without a replay
    // for them must not scroll them: the terminal would push blank rows into
    // native scrollback and history would claim rows nothing wrote.
    try std.testing.expectEqual(@as(u32, 0), frame.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), frame.terminal_scroll_rows);
    try std.testing.expect(!frame.appends);
    try std.testing.expectEqual(debt_history_for_test, frame.history_visual_offset);
}

fn expectDebtFrameReplayed(frame: DebtFrameForTest) !void {
    try std.testing.expect(frame.semantic_rows > 0);
    try std.testing.expect(frame.terminal_scroll_rows > 0);
    try std.testing.expect(frame.appends);
    try std.testing.expect(frame.history_visual_offset > debt_history_for_test);
}

test "stable frame after a source rewrite scrolls no rows its anchor cannot replay" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveHistoryDebtForTest(&runtime, alloc);
    unflagHistoryDebtForTest(&runtime);

    const frame = try sealDebtFrameForTest(&runtime, alloc, debt_rewrite_2_flow, false);
    try expectDebtFrameHeld(frame);
}

test "stable frame under an external clear scrolls no rows its anchor cannot replay" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveHistoryDebtForTest(&runtime, alloc);
    unflagHistoryDebtForTest(&runtime);

    const frame = try sealDebtFrameForTest(&runtime, alloc, debt_rewrite_2_flow, true);
    try expectDebtFrameHeld(frame);
}

test "stable frame after a source rewrite replays the owed rows once a frame held them" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveHistoryDebtForTest(&runtime, alloc);
    unflagHistoryDebtForTest(&runtime);
    try holdHistoryDebtForTest(&runtime, alloc);

    const frame = try sealDebtFrameForTest(&runtime, alloc, debt_rewrite_3_flow, false);
    try expectDebtFrameReplayed(frame);
}

test "stable frame under an external clear replays the owed rows once a frame held them" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveHistoryDebtForTest(&runtime, alloc);
    unflagHistoryDebtForTest(&runtime);
    try holdHistoryDebtForTest(&runtime, alloc);

    // The plan cannot see the invalidation, so the replay must not wait on it.
    const frame = try sealDebtFrameForTest(&runtime, alloc, debt_rewrite_3_flow, true);
    try expectDebtFrameReplayed(frame);
}

test "stable frame after a source rewrite replays the rows a recovered frame left owed" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveHistoryDebtForTest(&runtime, alloc);

    // The flag the dropped rows set needs no held frame first.
    const frame = try sealDebtFrameForTest(&runtime, alloc, debt_rewrite_2_flow, false);
    try expectDebtFrameReplayed(frame);
}

test "compatible stable frame without a replay range grants no owed rows" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveHistoryDebtForTest(&runtime, alloc);
    unflagHistoryDebtForTest(&runtime);
    try holdHistoryDebtForTest(&runtime, alloc);
    // The committed layout no longer matches the anchor, so neither a history
    // replay nor an append on the retained screen can write the owed rows.
    runtime.committed_frame_layout.layout_id +%= 1;

    const frame = try sealDebtFrameForTest(&runtime, alloc, debt_growth_flow, false);
    try expectDebtFrameHeld(frame);
}

test "history debt a stable frame could not write is replayed by the next frame" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveHistoryDebtForTest(&runtime, alloc);
    unflagHistoryDebtForTest(&runtime);
    try holdHistoryDebtForTest(&runtime, alloc);

    const frame = try sealDebtFrameForTest(&runtime, alloc, debt_growth_flow, false);
    try expectDebtFrameReplayed(frame);
}

test "recovery rebase frame beyond painted screen rows holds history until next frame replays it" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
    var metrics: Metrics = .{};
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "row-00\nrow-01\nrow-02\n");
    var tail_events = [_]assistant_presentation.Event{.{ .text = @constCast("provisional tail") }};
    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &tail_events));
    var initial = try runtime.prepareTranscriptSource(alloc, null);
    defer initial.deinit(alloc);
    var initial_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &initial);
    defer initial_prepared.deinit(alloc);
    try commitPreparedForTest(&runtime, alloc, &initial, &initial_prepared);
    const initial_anchor = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(@as(u32, 0), initial_anchor.history_visual_offset);
    try std.testing.expectEqual(@as(u32, 0), initial_anchor.visual_offset);
    try std.testing.expectEqual(@as(u32, 4), initial_anchor.total_visual_rows);

    runtime.clearAssistantTail(alloc);
    _ = try runtime.streamAssistantChunk(
        alloc,
        &metrics,
        "row-03\nrow-04\nrow-05\nrow-06\nrow-07\nrow-08\nrow-09\nrow-10\nrow-11\n",
    );
    var grown = try runtime.prepareTranscriptSource(alloc, null);
    defer grown.deinit(alloc);
    var grown_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &grown);
    defer grown_prepared.deinit(alloc);
    const held_facts = runtime.planTranscriptScrollForFrame(&grown_prepared, false, false);
    const held_scroll = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        held_facts.planned_rows,
    );
    var held_plan = testPaintPlan(&runtime, grown_prepared.selection);
    var held_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &grown,
        &grown_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(held_plan),
        &held_plan,
        held_scroll,
    );
    defer held_transition.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 0), held_facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), held_scroll.terminal_scroll_rows);
    try std.testing.expect(held_transition.document_append.isEmpty());
    try std.testing.expectEqual(@as(u32, 0), held_transition.history_visual_offset);

    try commitPreparedForTest(&runtime, alloc, &grown, &grown_prepared);
    const held = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(@as(u32, 0), held.history_visual_offset);
    try std.testing.expect(held.history_catchup_pending);

    _ = try runtime.streamAssistantChunk(alloc, &metrics, "row-12\n");
    var next_src = try runtime.prepareTranscriptSource(alloc, null);
    defer next_src.deinit(alloc);
    var next_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &next_src);
    defer next_prepared.deinit(alloc);
    const next_facts = runtime.planTranscriptScrollForFrame(&next_prepared, false, false);
    const next_scroll = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        next_facts.planned_rows,
    );
    var next_plan = testPaintPlan(&runtime, next_prepared.selection);
    var next_transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &next_src,
        &next_prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(next_plan),
        &next_plan,
        next_scroll,
    );
    defer next_transition.deinit(alloc);
    try std.testing.expect(next_facts.semantic_rows > 0);
    try std.testing.expect(next_scroll.terminal_scroll_rows > 0);
    try std.testing.expect(!next_transition.document_append.isEmpty());
    try std.testing.expect(next_transition.history_visual_offset > 0);
}

test "catch-up release materializes history before staging a larger finality hold" {
    const alloc = std.testing.allocator;
    const committed_flow =
        "row-00\nrow-01\nrow-02\nrow-03\n" ++
        "row-04\nrow-05\nrow-06\nrow-07\n";
    const target_flow = committed_flow ++
        "row-08\nrow-09\nrow-10\nrow-11\nrow-12\nrow-13\n";
    const finality_floor = "row-00\nrow-01\nrow-02\n".len;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var committed_source = try testSource(alloc, committed_flow, runtime.layout.cols);
    defer committed_source.deinit(alloc);
    var committed_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &committed_source,
    );
    defer committed_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_flow,
        committed_prepared.selection,
        preparedVisualOffsetForTest(&committed_prepared),
        committed_prepared.cursor.cursor_row,
        committed_prepared.cursor.cursor_col,
        1,
    );
    switch (runtime.transcript_commit_state) {
        .stable => |*anchor| {
            anchor.history_visual_offset = 0;
            anchor.history_catchup_pending = true;
        },
        .invalid, .recovering => return error.TestExpectedStableTranscript,
    }

    var source = try testSource(alloc, target_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    source.finality.mutation_pin_start = finality_floor;
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expectEqual(@as(u32, 3), facts.semantic_rows);
    try std.testing.expect(facts.semantic_rows > 0);
    try std.testing.expect(
        facts.target_visual_offset - facts.source_visual_offset > facts.semantic_rows,
    );
    try std.testing.expect(facts.finality_hold);

    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    try std.testing.expectEqualStrings(
        "row-00\r\nrow-01\r\nrow-02\r\n",
        transition.document_append.bytes,
    );
    switch (transition.document_append.clear) {
        .rows => |rows| try std.testing.expectEqual(@as(u16, 3), rows),
        .remainder => return error.TestExpectedHistoryReplay,
    }
}

const recovered_base_flow =
    "row-00\nrow-01\nrow-02\nrow-03\n" ++
    "row-04\nrow-05\nrow-06\nrow-07\n" ++
    "row-08\nrow-09\nrow-10\nrow-11\n";
const recovered_mid_rows = "row-12\nrow-13\nrow-14\n";
const recovered_grown_flow = recovered_base_flow ++ recovered_mid_rows ++ "row-15\n";
// The rewrite changes the last row the receipt's flow ends with, so it is
// not a prefix growth, and leaves every row a replay would write intact.
const recovered_rewrite_flow = recovered_base_flow ++ recovered_mid_rows ++ "row-15 rewrite\n";
const recovered_growth_flow = recovered_rewrite_flow ++ "row-16\n";

/// Leaves the runtime recovering: a frame whose terminal write fails commits
/// a receipt that owes the four rows it wanted to scroll.
fn leaveRecoveringReceiptForTest(runtime: *TranscriptRuntime, alloc: Allocator) !void {
    var base = try testSource(alloc, recovered_base_flow, runtime.layout.cols);
    defer base.deinit(alloc);
    var base_prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &base);
    defer base_prepared.deinit(alloc);
    try commitPreparedForTest(runtime, alloc, &base, &base_prepared);

    var grown = try testSource(alloc, recovered_grown_flow, runtime.layout.cols);
    defer grown.deinit(alloc);
    var grown_prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &grown);
    defer grown_prepared.deinit(alloc);
    try commitPreparedPartiallyForTest(runtime, alloc, &grown, &grown_prepared);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        runtime.transcriptCommitDiagnostic().state,
    );
}

fn commitRecoveredFrameForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    flow: []const u8,
) !void {
    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &source);
    defer prepared.deinit(alloc);
    try commitPreparedForTest(runtime, alloc, &source, &prepared);
}

test "recovered frame that leaves history behind the viewport flags the debt" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveRecoveringReceiptForTest(&runtime, alloc);

    // The frame's source no longer extends the receipt's flow, so its plan
    // drops the receipt's four rows (the store's own rewrite path is covered
    // by the tests below) and it commits stable with them still above the
    // viewport.
    try commitRecoveredFrameForTest(&runtime, alloc, recovered_rewrite_flow);
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(@as(u32, 8), anchor.history_visual_offset);
    try std.testing.expectEqual(@as(u32, 12), anchor.visual_offset);
    try std.testing.expect(anchor.history_catchup_pending);
}

test "a rewrite over a recovery whose scrollback reached its view owes the rows the view passes" {
    // A cut took every row its frame planned, so the receipt's scrollback is
    // at its view and it owes nothing. The reply then rewrites its last row
    // (its paragraph was still growing) and lands four more: the source is
    // not the receipt's flow with rows added, so the frame rebases its
    // projection, and the view moves past four rows no scroll wrote. They
    // are fx's rows, so the stable anchor owes them
    // (`tests/tla/flow_ledger/FlowLedger.tla` mutant_rebase_drops_passed).
    const alloc = std.testing.allocator;
    const receipt_flow = "row-00\nrow-01\nrow-02\nrow-03\n" ++
        "row-04\nrow-05\nrow-06\nrow-07\n" ++
        "row-08\nrow-09\nrow-10\nrow-11 grow";
    for ([_]bool{ false, true }) |tracks| {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(20, 8, 4),
            .owned_top_row = 1,
            .transcript_commit_state = .{ .recovering = .{
                .normal_buffer_recovery_pending = false,
                .accepted_visual_offset = 8,
                .accepted_history_visual_offset = 8,
                .attempt_visual_offset = 8,
                .attempt_total_visual_rows = 12,
                .materialized_visual_offset = 8,
                .materialized_visual_rows = 4,
                .materialized_flow_len = receipt_flow.len,
                .attempt_cols = 20,
                .remaining_resize_reflow_rows = 0,
                .remaining_semantic_rows = 0,
                .remaining_semantic_progress_rows = 0,
                .dropped_semantic_rows = 0,
                .projection_rebase_pending = false,
                .tracks_semantic_progress = tracks,
                .flow = try alloc.dupe(u8, receipt_flow),
                .history_catchup_pending = false,
                .history_behind_live_view = false,
            } },
        };
        defer runtime.deinit(alloc);

        try commitRecoveredFrameForTest(&runtime, alloc, recovered_grown_flow);
        const anchor = runtime.transcript_commit_state.stable;
        errdefer std.debug.print("tracks={} anchor history={d} view={d} catchup={}\n", .{ tracks, anchor.history_visual_offset, anchor.visual_offset, anchor.history_catchup_pending });
        try std.testing.expectEqual(@as(u32, 8), anchor.history_visual_offset);
        try std.testing.expectEqual(@as(u32, 12), anchor.visual_offset);
        try std.testing.expect(anchor.history_catchup_pending);
    }
}

test "compatible growth after a recovered frame replays the rows it never wrote" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveRecoveringReceiptForTest(&runtime, alloc);
    try commitRecoveredFrameForTest(&runtime, alloc, recovered_rewrite_flow);

    // Only compatible growth follows, and the finality floor sits at the
    // target, so a frame that releases just the rows leaving the screen top
    // would leave the gap in scrollback for good.
    var source = try testSource(alloc, recovered_growth_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    try std.testing.expect(!transition.document_append.isEmpty());
    try std.testing.expectEqual(transition.visual_offset, transition.history_visual_offset);
}

test "recovered frame that leaves no debt is not flagged" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveRecoveringReceiptForTest(&runtime, alloc);

    // The same flow again writes the rows the receipt owed.
    try commitRecoveredFrameForTest(&runtime, alloc, recovered_grown_flow);
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(anchor.visual_offset, anchor.history_visual_offset);
    try std.testing.expect(!anchor.history_catchup_pending);
}

fn reconcileRecoveredRewriteForTest(
    runtime: *TranscriptRuntime,
    mode: transcript_store.TranscriptSourceRewriteMode,
) void {
    runtime.reconcileTranscriptCommitSourceWithRewriteMode(
        recovered_rewrite_flow,
        false,
        "test source rewrite",
        mode,
    );
}

fn expectRecoveringDebtDroppedForTest(runtime: *const TranscriptRuntime) !void {
    // The store zeroed the receipt's debt before any frame saw the rewrite.
    const receipt = runtime.transcript_commit_state.recovering;
    try std.testing.expectEqual(@as(u32, 0), receipt.remaining_semantic_rows);
    try std.testing.expect(receipt.projection_rebase_pending);
}

fn expectFlaggedDebtIsReplayedForTest(runtime: *TranscriptRuntime, alloc: Allocator) !void {
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(@as(u32, 8), anchor.history_visual_offset);
    try std.testing.expectEqual(@as(u32, 12), anchor.visual_offset);
    try std.testing.expect(anchor.history_catchup_pending);

    var source = try testSource(alloc, recovered_growth_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    try std.testing.expect(!transition.document_append.isEmpty());
    try std.testing.expectEqual(transition.visual_offset, transition.history_visual_offset);
}

test "source rewrite through the store keeps the rows it dropped owed" {
    const alloc = std.testing.allocator;
    const modes = [_]transcript_store.TranscriptSourceRewriteMode{ .strict, .preserve_same_epoch };
    for (modes) |mode| {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(20, 8, 4),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try leaveRecoveringReceiptForTest(&runtime, alloc);
        reconcileRecoveredRewriteForTest(&runtime, mode);
        try expectRecoveringDebtDroppedForTest(&runtime);

        try commitRecoveredFrameForTest(&runtime, alloc, recovered_rewrite_flow);
        try expectFlaggedDebtIsReplayedForTest(&runtime, alloc);
    }
}

test "a second source rewrite over the zeroed receipt keeps the dropped rows owed" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveRecoveringReceiptForTest(&runtime, alloc);
    reconcileRecoveredRewriteForTest(&runtime, .strict);
    // The receipt now owes nothing, so the second rewrite returns early and
    // must not forget what the first one dropped.
    reconcileRecoveredRewriteForTest(&runtime, .strict);
    try expectRecoveringDebtDroppedForTest(&runtime);

    try commitRecoveredFrameForTest(&runtime, alloc, recovered_rewrite_flow);
    try expectFlaggedDebtIsReplayedForTest(&runtime, alloc);
}

test "a rewritten frame that is itself a partial write keeps the dropped rows owed" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveRecoveringReceiptForTest(&runtime, alloc);
    reconcileRecoveredRewriteForTest(&runtime, .strict);

    var rewritten = try testSource(alloc, recovered_rewrite_flow, runtime.layout.cols);
    defer rewritten.deinit(alloc);
    var rewritten_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &rewritten);
    defer rewritten_prepared.deinit(alloc);
    try commitPreparedPartiallyForTest(&runtime, alloc, &rewritten, &rewritten_prepared);
    try expectRecoveringDebtDroppedForTest(&runtime);

    // The next frame commits stable, and the count survived the receipt that
    // was rebuilt in between.
    try commitRecoveredFrameForTest(&runtime, alloc, recovered_rewrite_flow);
    try expectFlaggedDebtIsReplayedForTest(&runtime, alloc);
}

test "a source rewrite over a receipt that owed nothing flags nothing" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    // An invalid origin recovers with nothing owed: the rows above the
    // viewport were never this runtime's to write.
    var first = try testSource(alloc, recovered_base_flow, runtime.layout.cols);
    defer first.deinit(alloc);
    var first_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &first);
    defer first_prepared.deinit(alloc);
    try commitPreparedPartiallyForTest(&runtime, alloc, &first, &first_prepared);
    const receipt = runtime.transcript_commit_state.recovering;
    try std.testing.expectEqual(@as(u32, 0), receipt.remaining_semantic_rows);

    runtime.reconcileTranscriptCommitSourceWithRewriteMode(
        recovered_rewrite_flow,
        false,
        "test source rewrite",
        .strict,
    );
    try commitRecoveredFrameForTest(&runtime, alloc, recovered_rewrite_flow);
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expect(anchor.history_visual_offset < anchor.visual_offset);
    try std.testing.expect(!anchor.history_catchup_pending);
}

test "stable frame over an unflagged recovered anchor scrolls no rows above its viewport" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    // The recovery of an invalid origin leaves history behind the viewport
    // and nothing flagged to replay it.
    var first = try testSource(alloc, recovered_base_flow, runtime.layout.cols);
    defer first.deinit(alloc);
    var first_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &first);
    defer first_prepared.deinit(alloc);
    try commitPreparedPartiallyForTest(&runtime, alloc, &first, &first_prepared);
    runtime.reconcileTranscriptCommitSourceWithRewriteMode(
        recovered_rewrite_flow,
        false,
        "test source rewrite",
        .strict,
    );
    try commitRecoveredFrameForTest(&runtime, alloc, recovered_rewrite_flow);
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expect(anchor.history_visual_offset < anchor.visual_offset);
    try std.testing.expect(!anchor.history_catchup_pending);

    // Another rewrite has no replay for those rows, so its frame holds them.
    const frame = try sealDebtFrameForTest(
        &runtime,
        alloc,
        recovered_base_flow ++ recovered_mid_rows ++ "row-15 rewrite 2\nrow-16\n",
        false,
    );
    try std.testing.expectEqual(@as(u32, 0), frame.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), frame.terminal_scroll_rows);
    try std.testing.expect(!frame.appends);
    try std.testing.expectEqual(anchor.history_visual_offset, frame.history_visual_offset);
}

test "invalidating a receipt that holds a publication keeps its owed rows flagged" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveRecoveringReceiptForTest(&runtime, alloc);
    // Only a published projection makes the invalidation defer instead of
    // resetting the anchor, so the receipt gets one.
    runtime.transcript_commit_state.recovering.retention_identity.publication_entries =
        try alloc.dupe(u32, &.{1});
    runtime.committed_frame_layout.terminal_cols = 20;
    runtime.committed_frame_layout.terminal_rows = 8;
    runtime.invalidateTranscriptAnchor("test invalidation");

    // The invalidation rebases the receipt but keeps the four rows it owes.
    const receipt = runtime.transcript_commit_state.recovering;
    try std.testing.expectEqual(@as(u32, 4), receipt.remaining_semantic_rows);
    try std.testing.expect(receipt.projection_rebase_pending);

    // The anchor it commits keeps them owed behind the live view, and the
    // next frame's history replay writes them, so no gap stays behind.
    try commitRecoveredFrameForTest(&runtime, alloc, recovered_grown_flow);
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expect(!anchor.normal_buffer_recovery_pending);
    try std.testing.expect(anchor.history_catchup_pending);
    try std.testing.expect(anchor.history_visual_offset < anchor.visual_offset);

    var source = try testSource(alloc, recovered_grown_flow ++ "row-16\n", runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    try std.testing.expect(!transition.document_append.isEmpty());
    try std.testing.expectEqual(transition.visual_offset, transition.history_visual_offset);
}

test "a restore with nothing owed ends at its commit, so no frame follows it" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try commitRecoveredFrameForTest(&runtime, alloc, recovered_grown_flow);
    // An invalidation asked for a restore, but every row is already written,
    // as after a fill that the history replay finished.
    const anchor = &runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(anchor.visual_offset, anchor.history_visual_offset);
    anchor.normal_buffer_recovery_pending = true;
    runtime.render_requests.clearReason(.transcript);

    try commitRecoveredFrameForTest(&runtime, alloc, recovered_grown_flow);
    const after = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(after.visual_offset, after.history_visual_offset);
    try std.testing.expect(!after.normal_buffer_recovery_pending);
    // Nothing is left to do, so the commit asks for no frame
    // (`tests/tla/flow_ledger/FlowLedger.tla` NoBusyFrames).
    try std.testing.expect(!runtime.render_requests.hasReason(.transcript));
}

test "a rewrite inside rows owed behind the live view still gets every row written" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    // A resumed flow's first frame paints the live view and owes every row
    // above it.
    runtime.flow_unwritten = true;
    try commitRecoveredFrameForTest(&runtime, alloc, recovered_grown_flow);
    const first = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(@as(u32, 0), first.history_visual_offset);
    try std.testing.expect(first.visual_offset > 0);
    try std.testing.expect(first.history_catchup_pending);

    // An owed row changes before any of them is written, as a regrouped
    // tool call rewrites a row's bytes. The frame that sees the change
    // commits the new bytes and writes nothing, since a row still changing
    // must not reach scrollback; the next frame writes every row.
    const rewritten = "ROW-00\n" ++ recovered_grown_flow["row-00\n".len..];
    var frames: usize = 0;
    while (frames < 3) : (frames += 1) {
        try commitRecoveredFrameForTest(&runtime, alloc, rewritten);
        const anchor = runtime.transcript_commit_state.stable;
        if (anchor.history_visual_offset == anchor.visual_offset) break;
    }
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(anchor.visual_offset, anchor.history_visual_offset);
    // The rewrite costs one frame, and only one.
    try std.testing.expectEqual(@as(usize, 1), frames);
}

// Rows of 19 characters fit 20 columns and wrap to two rows at 12 columns.
fn wrappedRowsFlow(comptime first: usize, comptime last: usize) []const u8 {
    comptime var flow: []const u8 = "";
    inline for (first..last + 1) |n| {
        flow = flow ++ std.fmt.comptimePrint("row-{d:0>2} aaaaaaaaaaaa\n", .{n});
    }
    return flow;
}

const wrapped_base_flow = wrappedRowsFlow(0, 11);
const wrapped_grown_flow = wrapped_base_flow ++ wrappedRowsFlow(12, 15);
const wrapped_rewrite_flow = wrapped_base_flow ++ wrappedRowsFlow(12, 14) ++ "row-15 bbbbbbbbbbbb\n";
const wrapped_grown_next_flow = wrapped_grown_flow ++ wrappedRowsFlow(16, 16);
const wrapped_rewrite_next_flow = wrapped_rewrite_flow ++ wrappedRowsFlow(16, 16);

/// Leaves the runtime recovering with the four owed rows, like
/// `leaveRecoveringReceiptForTest`, for rows that wrap when the width shrinks.
fn leaveWrappedRecoveringReceiptForTest(runtime: *TranscriptRuntime, alloc: Allocator) !void {
    var base = try testSource(alloc, wrapped_base_flow, runtime.layout.cols);
    defer base.deinit(alloc);
    var base_prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &base);
    defer base_prepared.deinit(alloc);
    try commitPreparedForTest(runtime, alloc, &base, &base_prepared);

    var grown = try testSource(alloc, wrapped_grown_flow, runtime.layout.cols);
    defer grown.deinit(alloc);
    var grown_prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &grown);
    defer grown_prepared.deinit(alloc);
    try commitPreparedPartiallyForTest(runtime, alloc, &grown, &grown_prepared);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.recovering,
        runtime.transcriptCommitDiagnostic().state,
    );
}

fn commitWrappedFrameForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    flow: []const u8,
    partial: bool,
) !void {
    var source = try testSource(alloc, flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &source);
    defer prepared.deinit(alloc);
    if (partial) {
        try commitPreparedPartiallyForTest(runtime, alloc, &source, &prepared);
    } else {
        try commitPreparedForTest(runtime, alloc, &source, &prepared);
    }
}

const ResizeCase = struct {
    cols: u16,
    history_row_delta: ?i32,
};

/// A width where every row wraps with its measured history delta, the same
/// width with a delta that is still pending, and a width change the terminal
/// could not measure.
const resize_cases = [_]ResizeCase{
    .{ .cols = 12, .history_row_delta = 8 },
    .{ .cols = 12, .history_row_delta = null },
    .{ .cols = 20, .history_row_delta = 3 },
};

/// Resizes, commits a partial resize frame and then the settled frame, and
/// checks that nothing is flagged and the next growth frame does not write
/// rows again that the old width already put in scrollback.
fn expectResizeSettlesWithoutReplayForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    flow: []const u8,
    next_flow: []const u8,
    resize: ResizeCase,
) !void {
    runtime.layout = transcriptTestLayout(resize.cols, 8, 4);
    runtime.resize_history_row_delta = resize.history_row_delta;
    try commitWrappedFrameForTest(runtime, alloc, flow, true);
    runtime.resize_history_row_delta = null;
    try commitWrappedFrameForTest(runtime, alloc, flow, false);
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expect(!anchor.history_catchup_pending);

    var source = try testSource(alloc, next_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    // Rows 4 to 7 were already in scrollback at the old width.
    try std.testing.expect(std.mem.find(u8, transition.document_append.bytes, "row-04") == null);
}

test "a width resize leaves the rows a rewrite left owed at the old width alone" {
    const alloc = std.testing.allocator;
    for (resize_cases) |resize| {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(20, 8, 4),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try leaveWrappedRecoveringReceiptForTest(&runtime, alloc);
        runtime.reconcileTranscriptCommitSourceWithRewriteMode(
            wrapped_rewrite_flow,
            false,
            "test source rewrite",
            .strict,
        );
        try expectResizeSettlesWithoutReplayForTest(
            &runtime,
            alloc,
            wrapped_rewrite_flow,
            wrapped_rewrite_next_flow,
            resize,
        );
    }
}

test "a width resize leaves the rows a partial write left owed at the old width alone" {
    const alloc = std.testing.allocator;
    for (resize_cases) |resize| {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(20, 8, 4),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try leaveWrappedRecoveringReceiptForTest(&runtime, alloc);
        // A terminal reset keeps a receipt that holds a publication and rebases
        // it, and the first frame after the resize then drops its rows.
        runtime.transcript_commit_state.recovering.retention_identity.publication_entries =
            try alloc.dupe(u32, &.{1});
        runtime.committed_frame_layout.terminal_cols = 20;
        runtime.committed_frame_layout.terminal_rows = 8;
        runtime.invalidateTranscriptAnchor("test terminal reset");
        runtime.terminal_reset_pending = true;
        try expectResizeSettlesWithoutReplayForTest(
            &runtime,
            alloc,
            wrapped_grown_flow,
            wrapped_grown_next_flow,
            resize,
        );
    }
}

test "a retry that writes some owed rows before a rewrite replays only the rest" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try leaveRecoveringReceiptForTest(&runtime, alloc);

    // The retry writes two of the four owed rows.
    _ = try consumeRendererRecoveryAttempt(
        &runtime,
        alloc,
        recovered_grown_flow,
        2,
        .terminal_partial_write,
    );
    const receipt = runtime.transcript_commit_state.recovering;
    try std.testing.expectEqual(@as(u32, 2), receipt.remaining_semantic_rows);
    try std.testing.expectEqual(@as(u32, 10), receipt.accepted_history_visual_offset);

    reconcileRecoveredRewriteForTest(&runtime, .strict);
    try commitRecoveredFrameForTest(&runtime, alloc, recovered_rewrite_flow);
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expectEqual(@as(u32, 10), anchor.history_visual_offset);
    try std.testing.expectEqual(@as(u32, 12), anchor.visual_offset);
    try std.testing.expect(anchor.history_catchup_pending);

    var source = try testSource(alloc, recovered_growth_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    // Rows 8 and 9 were written by the retry, so the replay starts at row 10.
    try std.testing.expect(std.mem.startsWith(u8, transition.document_append.bytes, "row-10"));
    try std.testing.expect(std.mem.find(u8, transition.document_append.bytes, "row-09") == null);
}

test "partial finality release bounds append before staging withheld viewport" {
    const alloc = std.testing.allocator;
    const committed_flow =
        "row-00\nrow-01\nrow-02\nrow-03\n" ++
        "row-04\nrow-05\nrow-06\nrow-07\n";
    const target_flow = committed_flow ++
        "row-08\nrow-09\nrow-10\nrow-11\nrow-12\nrow-13\n";
    const finality_floor = "row-00\nrow-01\nrow-02\nrow-03\nrow-04\n".len;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var committed_source = try testSource(alloc, committed_flow, runtime.layout.cols);
    defer committed_source.deinit(alloc);
    var committed_prepared = try prepareTestSourceForCurrentArea(
        &runtime,
        alloc,
        &committed_source,
    );
    defer committed_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        committed_flow,
        committed_prepared.selection,
        preparedVisualOffsetForTest(&committed_prepared),
        committed_prepared.cursor.cursor_row,
        committed_prepared.cursor.cursor_col,
        1,
    );
    switch (runtime.transcript_commit_state) {
        .stable => |*anchor| anchor.total_visual_rows = 8,
        .invalid, .recovering => return error.TestExpectedStableTranscript,
    }

    var source = try testSource(alloc, target_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    source.finality.mutation_pin_start = finality_floor;
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expectEqual(@as(u32, 4), facts.source_visual_offset);
    try std.testing.expectEqual(@as(u32, 10), facts.target_visual_offset);
    try std.testing.expectEqual(@as(u32, 1), facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 1), facts.planned_rows);
    try std.testing.expect(facts.finality_hold);

    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    try std.testing.expectEqualStrings(
        "row-08\r\n",
        transition.document_append.bytes,
    );
    try std.testing.expectEqual(@as(u32, 10), transition.visual_offset);
    try std.testing.expectEqual(@as(u32, 5), transition.history_visual_offset);
}

test "recovery growth does not release rows past the finality floor" {
    const alloc = std.testing.allocator;
    const attempt_flow =
        "row-00\nrow-01\nrow-02\nrow-03\n" ++
        "row-04\nrow-05\nrow-06\nrow-07\n";
    const grown_flow = attempt_flow ++
        "row-08\nrow-09\nrow-10\nrow-11\n";
    const finality_floor = "row-00\nrow-01\nrow-02\nrow-03\n".len;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
        .transcript_commit_state = .{ .recovering = .{
            .normal_buffer_recovery_pending = false,
            .accepted_visual_offset = 4,
            .accepted_history_visual_offset = 4,
            .attempt_visual_offset = 4,
            .attempt_total_visual_rows = 8,
            .materialized_visual_offset = 4,
            .materialized_visual_rows = 4,
            .materialized_flow_len = attempt_flow.len,
            .attempt_cols = 20,
            .remaining_resize_reflow_rows = 0,
            .remaining_semantic_rows = 0,
            .remaining_semantic_progress_rows = 0,
            .dropped_semantic_rows = 0,
            .projection_rebase_pending = false,
            .tracks_semantic_progress = true,
            .flow = try alloc.dupe(u8, attempt_flow),
            .history_catchup_pending = false,
            .history_behind_live_view = false,
        } },
    };
    defer runtime.deinit(alloc);

    var source = try testSource(alloc, grown_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    source.finality.mutation_pin_start = finality_floor;
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expect(facts.recovery_progress_compatible);
    try std.testing.expectEqual(@as(u32, 8), facts.target_visual_offset);
    try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
    try std.testing.expectEqual(@as(u32, 0), facts.semantic_progress_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);
}

const rebase_retained_attempt_flow =
    "row-00\nrow-01\nrow-02\nrow-03\n" ++
    "row-04\nrow-05\nrow-06\nrow-07\n";
const rebase_retained_grown_flow = rebase_retained_attempt_flow ++
    "row-08\nrow-09\nrow-10\nrow-11\n";

/// Leaves the runtime holding the receipt of a partial frame that still owes
/// four semantic rows.
fn installRetainedRowsReceiptForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    rebase_pending: bool,
) !void {
    runtime.transcript_commit_state = .{
        .recovering = .{
            .accepted_visual_offset = 4,
            .accepted_history_visual_offset = 4,
            .attempt_visual_offset = 4,
            .attempt_total_visual_rows = 8,
            .materialized_visual_offset = 4,
            .materialized_visual_rows = 4,
            .materialized_flow_len = if (rebase_pending) null else rebase_retained_attempt_flow.len,
            .remaining_semantic_rows = 4,
            .remaining_semantic_progress_rows = if (rebase_pending) 0 else 4,
            .attempt_cols = 20,
            .projection_rebase_pending = rebase_pending,
            .remaining_resize_reflow_rows = 0,
            .dropped_semantic_rows = 0,
            .tracks_semantic_progress = !rebase_pending,
            .flow = try alloc.dupe(u8, rebase_retained_attempt_flow),
            // A rebase frame defers history it could not write.
            .normal_buffer_recovery_pending = rebase_pending,
            .history_catchup_pending = false,
            .history_behind_live_view = false,
        },
    };
    try transcript_runtime.paintCommittedViewIntoShadowForTest(runtime, null);
}

test "rebase receipt without publication entries plans no retained scroll rows" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try installRetainedRowsReceiptForTest(&runtime, alloc, true);

    var source = try testSource(alloc, rebase_retained_grown_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);

    // A rebase receipt can append only through its publication replay. With
    // none, the retained rows cannot be written, so scrolling them would push
    // blank rows into native scrollback while history stays behind.
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expect(facts.recovery_rebase);
    try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);
}

test "frame from a rebase receipt without publication entries scrolls only rows it writes" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try installRetainedRowsReceiptForTest(&runtime, alloc, true);

    var source = try testSource(alloc, rebase_retained_grown_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan = testPaintPlan(&runtime, prepared.selection);
    var transition = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);

    // No append base exists for this receipt, so history stays where it was.
    // Scrolling the terminal anyway would push blank rows into native
    // scrollback, and the next frame would write the same rows again.
    try std.testing.expect(transition.document_append.isEmpty());
    try std.testing.expectEqual(@as(u32, 4), transition.history_visual_offset);
    try std.testing.expectEqual(@as(u16, 0), scroll_plan.terminal_scroll_rows);
}

test "rebase receipt with publication entries also releases no retained scroll rows" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try installRetainedRowsReceiptForTest(&runtime, alloc, true);
    runtime.transcript_commit_state.recovering.retention_identity.publication_entries =
        try alloc.dupe(u32, &.{1});
    runtime.committed_frame_layout.terminal_cols = 20;
    runtime.committed_frame_layout.terminal_rows = 8;

    var source = try testSource(alloc, rebase_retained_grown_flow, runtime.layout.cols);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);

    // The publication hold already releases nothing for a rebase receipt.
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(true, facts.recovery_rebase);
    try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);
}

fn appendRecordedWriteForFinalityTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    lifecycle_id: ?types.ToolLifecycleId,
) !u32 {
    const entry_id = try runtime.appendRawTranscriptEntryClassified(alloc, "● Wrote receipt.txt\n", .tool_status);
    try runtime.attachHistoricalToolDetailWithLifecycle(
        alloc,
        entry_id,
        .{ .id = "saved-write", .name = "write_file", .arguments_json = "{\"path\":\"receipt.txt\"}" },
        .write,
        .{
            .tool_call_id = @constCast("saved-write"),
            .tool_name = @constCast("write_file"),
            .status = .success,
            .output = @constCast("saved result"),
            .output_bytes = 12,
            .stored_output_bytes = 12,
        },
        lifecycle_id,
    );
    return entry_id;
}

test "recorded tool finality does not depend on the current turn watermark" {
    const alloc = std.testing.allocator;
    for ([_]?u64{ null, 1, 2, 50_000 }) |turn_id| {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(88, 24, 20) };
        defer runtime.deinit(alloc);
        const id = try appendRecordedWriteForFinalityTest(&runtime, alloc, if (turn_id) |turn|
            .{ .turn_id = turn, .call_id = "saved-write" }
        else
            null);
        var source = try runtime.prepareTranscriptSource(alloc, null);
        defer source.deinit(alloc);
        try std.testing.expectEqual(@as(?usize, null), runtime.notebook.transcript_release.finality_floor_at_or_after(source.finality, 0, null, 0));
        if (turn_id) |turn| {
            const archived_id = runtime.toolDetailForEntry(id).?.lifecycle_id.?;
            try std.testing.expectEqual(turn, archived_id.turn_id);
            try std.testing.expectEqualStrings("saved-write", archived_id.call_id);
        }
    }
}

test "a provisional call's detail is streaming until the call starts" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(88, 24, 20) };
    defer runtime.deinit(alloc);
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "streaming-read" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .presentation_group_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.tool_details.items.len);
    try std.testing.expect(runtime.notebook.tool_details.items[0].streaming);
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.tool_details.items.len);
    try std.testing.expect(!runtime.notebook.tool_details.items[0].streaming);
}

test "recorded tool finality stays independent of a live turn with the same number" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(88, 24, 20) };
    defer runtime.deinit(alloc);
    _ = try appendRecordedWriteForFinalityTest(&runtime, alloc, .{ .turn_id = 1, .call_id = "saved-write" });
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "Saved response\n", .unknown_raw);
    const live_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "live-write" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = live_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
    } });
    // Core names the call right after it starts; until then it has no row.
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{ .id = live_id, .text = "● Writing live file" } });
    for ([_]bool{ false, true }) |terminal| {
        if (terminal) _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = live_id,
            .outcome = .{ .kind = .completed, .summary = "Wrote live file" },
        } });
        var source = try runtime.prepareTranscriptSource(alloc, null);
        defer source.deinit(alloc);
        const floor = runtime.notebook.transcript_release.finality_floor_at_or_after(source.finality, 0, null, 0) orelse return error.TestExpectedLiveFinalityFloor;
        try std.testing.expect(floor > 0);
        try std.testing.expect(std.mem.find(u8, source.bytes[0..floor], "Saved response") != null);
    }
    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 1, .outcome = .completed } });
    try runtime.finishLifecycleBatch(alloc);
    var finished = try runtime.prepareTranscriptSource(alloc, null);
    defer finished.deinit(alloc);
    try std.testing.expectEqual(@as(?usize, null), runtime.notebook.transcript_release.finality_floor_at_or_after(finished.finality, runtime.finalizedToolTurnWatermark(), null, 0));
}

test "a snapshot copy of a shell result keeps the notice the person sees" {
    const alloc = std.testing.allocator;
    var copy = try transcript_store.cloneToolDetailForSnapshot(alloc, .{
        .entry_id = 4,
        .tool_name = @constCast("shell"),
        .activity_kind = .command,
        .arguments_json = @constCast("{}"),
        .notice = @constCast("fx: ran on local because of your rule for uname -s*"),
    });
    defer copy.deinit(alloc);
    try std.testing.expectEqualStrings("fx: ran on local because of your rule for uname -s*", copy.notice.?);
}

test "recorded tool finality survives an owned snapshot after source retirement" {
    const alloc = std.testing.allocator;
    var restored = TranscriptRuntime{ .layout = transcriptTestLayout(88, 24, 20) };
    defer restored.deinit(alloc);
    const entry_id = try restored.appendRawTranscriptEntryClassified(alloc, "● Wrote receipt.txt\n", .tool_status);
    {
        var original = TranscriptRuntime{ .layout = transcriptTestLayout(88, 24, 20) };
        defer original.deinit(alloc);
        const id = try appendRecordedWriteForFinalityTest(&original, alloc, .{ .turn_id = 2, .call_id = "saved-write" });
        var detail = try transcript_store.cloneToolDetailForSnapshot(alloc, original.toolDetailForEntry(id).?.*);
        errdefer detail.deinit(alloc);
        detail.entry_id = entry_id;
        try restored.notebook.tool_details.append(alloc, detail);
    }
    var source = try restored.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(@as(?usize, null), restored.notebook.transcript_release.finality_floor_at_or_after(source.finality, 0, null, 0));
    const detail = restored.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqual(@as(u64, 2), detail.lifecycle_id.?.turn_id);
    try std.testing.expectEqualStrings("saved-write", detail.lifecycle_id.?.call_id);
    try std.testing.expectEqualStrings("saved result", detail.result.?);
}

test "finality candidates keep tool turn and replaceable tail offsets independent" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(60, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const id = types.ToolLifecycleId{ .turn_id = 5, .call_id = "boundary-call" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = .{ .turn_id = 5, .anchor_step_id = 1 },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Read boundary file" },
    } });
    try runtime.finishLifecycleBatch(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "settled context line\n", .unknown_raw);
    _ = try transcript_store.appendReplaceableTranscriptLineSilent(
        &runtime,
        alloc,
        "working status line",
    );

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), source.finality.tool_turn_floors.len);
    const group_floor = source.finality.tool_turn_floors[0];
    try std.testing.expectEqual(@as(u64, 5), group_floor.turn_id);
    try std.testing.expect(group_floor.start_byte < source.bytes.len);
    // The replaceable-tail contract keeps its own offset; the finality
    // boundary does not repurpose it.
    try std.testing.expect(source.replaceable_last_line);
    try std.testing.expect(source.replaceable_start > group_floor.start_byte);
    try std.testing.expect(source.replaceable_start < source.bytes.len);
}

fn applyCompletedReadForFinalityTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    turn_id: u64,
    call_id: []const u8,
    presentation_group_id: ?types.ToolPresentationGroupId,
) !void {
    const id = types.ToolLifecycleId{ .turn_id = turn_id, .call_id = call_id };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = presentation_group_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Read finality fixture" },
    } });
}

test "finality candidates anchor a fully grouped turn at its newest rendered group" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 14, 10),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const group_a = types.ToolPresentationGroupId{ .turn_id = 9, .anchor_step_id = 1 };
    for ([_][]const u8{ "group-a-1", "group-a-2", "group-a-3" }) |call_id| {
        try applyCompletedReadForFinalityTest(&runtime, alloc, 9, call_id, group_a);
    }
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "SECOND_GROUP_INTRO\n", .unknown_raw);
    const group_b = types.ToolPresentationGroupId{ .turn_id = 9, .anchor_step_id = 2 };
    try applyCompletedReadForFinalityTest(&runtime, alloc, 9, "group-b-1", group_b);

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), source.finality.tool_turn_floors.len);
    try std.testing.expect(source.finality.mutation_pin_start == null);

    const group_a_header = try alloc.print(
        "{s}●\x1b[0m {s}Read files\x1b[0m",
        .{ user_message_card.promptMarkerStyle(), ui_render.statusline_style },
    );
    defer alloc.free(group_a_header);
    const group_b_header = try alloc.print(
        "{s}●\x1b[0m {s}Read finality fixture\x1b[0m",
        .{ user_message_card.promptMarkerStyle(), ui_render.statusline_style },
    );
    defer alloc.free(group_b_header);
    const group_a_start = std.mem.find(u8, source.bytes, group_a_header) orelse
        return error.TestExpectedGroupAHeader;
    const group_b_start = std.mem.find(u8, source.bytes, group_b_header) orelse
        return error.TestExpectedGroupBHeader;
    try std.testing.expect(group_a_start < group_b_start);

    const floor = source.finality.tool_turn_floors[0];
    try std.testing.expectEqual(@as(u64, 9), floor.turn_id);
    try std.testing.expectEqual(group_b_start, floor.start_byte);
}

test "finality candidates keep a mixed legacy turn at its earliest rendered tool row" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 14, 10),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const group_a = types.ToolPresentationGroupId{ .turn_id = 10, .anchor_step_id = 1 };
    try applyCompletedReadForFinalityTest(&runtime, alloc, 10, "mixed-group-a", group_a);
    try applyCompletedReadForFinalityTest(&runtime, alloc, 10, "mixed-legacy", null);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "LATEST_GROUP_INTRO\n", .unknown_raw);
    const group_b = types.ToolPresentationGroupId{ .turn_id = 10, .anchor_step_id = 2 };
    try applyCompletedReadForFinalityTest(&runtime, alloc, 10, "mixed-group-b", group_b);

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), source.finality.tool_turn_floors.len);
    try std.testing.expect(source.finality.mutation_pin_start == null);

    const group_a_header = try alloc.print(
        "{s}●\x1b[0m {s}Read finality fixture\x1b[0m",
        .{ user_message_card.promptMarkerStyle(), ui_render.statusline_style },
    );
    defer alloc.free(group_a_header);
    const earliest_tool_start = std.mem.find(u8, source.bytes, group_a_header) orelse
        return error.TestExpectedGroupAHeader;
    const floor = source.finality.tool_turn_floors[0];
    try std.testing.expectEqual(@as(u64, 10), floor.turn_id);
    try std.testing.expectEqual(earliest_tool_start, floor.start_byte);
}

test "finality candidates retain the global pin for an unidentified tool row" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(60, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    _ = try transcript_store.appendPinnedToolStatusAtomic(
        &runtime,
        alloc,
        "● Running unidentified tool\n",
    );
    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), source.finality.tool_turn_floors.len);
    try std.testing.expect(source.finality.mutation_pin_start != null);
}

test "grouped completed command rows shell-highlight quoted strings over the row base" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(100, 14, 10),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "cmd-1" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = null,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
    } });
    try runtime.setToolCommandMetadata(alloc, id, "printf 'hello world'", "Ran");
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf 'hello world'" },
    } });

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);

    // The action label keeps the row's ambient style; the command verb and
    // quoted string pick up syntax palette colors and return to the row base
    // after their closes.
    try std.testing.expect(std.mem.find(u8, source.bytes, "Ran " ++ shared_theme.fx_dark.statusline_style ++ shared_theme.fx_dark.syntax.function_style ++ "printf\x1b[39m" ++ shared_theme.fx_dark.statusline_style) != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, shared_theme.fx_dark.syntax.string_style ++ "'hello world'\x1b[39m" ++ shared_theme.fx_dark.statusline_style) != null);
}

test "multi-word command labels stay intact when a syntax token follows" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(100, 14, 10),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "cmd-timeout" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = null,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
    } });
    try runtime.setToolCommandMetadata(alloc, id, "sleep 5", "Timed out");
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Timed out sleep 5" },
    } });

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);

    // A first-space split would open the base style between "Timed" and
    // "out"; the recorded label keeps both words ahead of the base open.
    try std.testing.expect(std.mem.find(u8, source.bytes, "Timed out " ++ shared_theme.fx_dark.statusline_style) != null);
    // The command word colors; the bare number argument stays plain.
    try std.testing.expect(std.mem.find(u8, source.bytes, shared_theme.fx_dark.syntax.function_style ++ "sleep\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, shared_theme.fx_dark.syntax.number_style ++ "5\x1b[39m") == null);
}

test "retint rewrites custom theme colors on a variant flip" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 14, 10),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    var custom_dark = shared_theme.fx_dark;
    custom_dark.name = "probe-dark";
    custom_dark.statusline_style = "\x1b[38;5;201m";
    custom_dark.syntax.keyword_style = "\x1b[38;5;202m";
    var custom_light = shared_theme.fx_light;
    custom_light.name = "probe-light";
    custom_light.statusline_style = "\x1b[38;5;89m";
    custom_light.syntax.keyword_style = "\x1b[38;5;90m";

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[38;5;201mMuted row\x1b[39m\n",
        .subagent_status,
    );
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[38;5;202mKeyword row\x1b[39m\n",
        .subagent_status,
    );
    // Terminal output is user content: never retinted.
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[38;5;201muser output\x1b[39m\n",
        .command_output,
    );

    try runtime.retintEntriesForTheme(alloc, custom_dark, custom_light);

    const muted = runtime.notebook.transcript.items;
    try std.testing.expect(std.mem.find(u8, muted, "\x1b[38;5;89mMuted row") != null);
    try std.testing.expect(std.mem.find(u8, muted, "\x1b[38;5;90mKeyword row") != null);
    // Compact transcript hides command_output, and the stored entry itself is never retinted.
    try std.testing.expect(std.mem.find(u8, muted, "user output") == null);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.entries.items[2].raw_bytes.bytes, "\x1b[38;5;201muser output") != null);
}

test "retint rewrites inline code and links inside table cells" {
    const alloc = std.testing.allocator;
    const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 14, 10),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);

    var custom_dark = shared_theme.fx_dark;
    custom_dark.name = "probe-dark";
    custom_dark.inline_code_open = "\x1b[38;2;136;192;208m";
    custom_dark.link_style = "\x1b[38;2;129;161;193m";
    var custom_light = shared_theme.fx_light;
    custom_light.name = "probe-light";
    custom_light.inline_code_open = "\x1b[38;2;23;108;116m";
    custom_light.link_style = "\x1b[38;2;0;100;176m";

    // The table renders its cells in the theme active when it finishes.
    const previous = shared_theme.current();
    shared_theme.activate(custom_dark);
    defer shared_theme.activate(previous);
    var table = try assistant_presentation.parseTablePayload(
        alloc,
        "| Command | Docs |\n" ++
            "|---------|------|\n" ++
            "| `zig build` | [guide](https://example.com/guide) |\n",
    );
    _ = runtime.appendAssistantTableOwned(alloc, table) catch |err| {
        table.deinit(alloc);
        return err;
    };
    const drawn = runtime.notebook.transcript.items;
    try std.testing.expect(std.mem.find(u8, drawn, "\x1b[38;2;136;192;208mzig build") != null);
    try std.testing.expect(std.mem.find(u8, drawn, "\x1b[38;2;129;161;193m") != null);

    try runtime.retintEntriesForTheme(alloc, custom_dark, custom_light);

    const retinted = runtime.notebook.transcript.items;
    try std.testing.expect(std.mem.find(u8, retinted, "\x1b[38;2;23;108;116mzig build") != null);
    try std.testing.expect(std.mem.find(u8, retinted, "\x1b[38;2;0;100;176m") != null);
    try std.testing.expect(std.mem.find(u8, retinted, "136;192;208") == null);
    try std.testing.expect(std.mem.find(u8, retinted, "129;161;193") == null);
}

test "a table append that runs out of memory before a frame commits leaves the transcript as it was" {
    // Pins that a failed allocation on the uncommitted append path leaves the transcript and its entries as they were.
    const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
    const backing = testing_allocator.no_resize;
    var induced_failures: usize = 0;
    var fail_after: usize = 0;
    while (true) : (fail_after += 1) {
        var failing = std.testing.FailingAllocator.init(backing, .{});
        const alloc = failing.allocator();
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(80, 14, 10),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "KEPT_ROW\n", .unknown_raw);
        try std.testing.expect(runtime.transcript_commit_state == .invalid);

        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(backing);
        for (runtime.notebook.entries.items) |entry| try ids.append(backing, entry.id());
        const transcript_before = try backing.dupe(u8, runtime.notebook.transcript.items);
        defer backing.free(transcript_before);
        const next_before = runtime.notebook.next_entry_id;

        var table = try assistant_presentation.parseTablePayload(
            backing,
            "| Command | Docs |\n|---------|------|\n| `zig build` | guide |\n",
        );
        failing.fail_index = failing.alloc_index + fail_after;
        const result = runtime.appendAssistantTableOwned(alloc, table);
        const induced = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        if (induced) induced_failures += 1;
        if (result) |id| {
            try std.testing.expect(!induced);
            try std.testing.expectEqual(id, runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].id());
            try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "zig build") != null);
            break;
        } else |err| {
            table.deinit(backing);
            try std.testing.expect(induced);
            try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
            try std.testing.expectEqualStrings(transcript_before, runtime.notebook.transcript.items);
            try std.testing.expectEqual(ids.items.len, runtime.notebook.entries.items.len);
            for (ids.items, runtime.notebook.entries.items) |id, entry| try std.testing.expectEqual(id, entry.id());
            try std.testing.expectEqual(next_before, runtime.notebook.next_entry_id);
        }
    }
    try std.testing.expect(induced_failures > 0);
}

test "a code block append that runs out of memory before a frame commits leaves the transcript as it was" {
    // Pins that a failed allocation on the uncommitted append path leaves the transcript and its entries as they were.
    const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
    const backing = testing_allocator.no_resize;
    var induced_failures: usize = 0;
    var fail_after: usize = 0;
    while (true) : (fail_after += 1) {
        var failing = std.testing.FailingAllocator.init(backing, .{});
        const alloc = failing.allocator();
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(80, 14, 10),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "KEPT_ROW\n", .unknown_raw);
        try std.testing.expect(runtime.transcript_commit_state == .invalid);

        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(backing);
        for (runtime.notebook.entries.items) |entry| try ids.append(backing, entry.id());
        const transcript_before = try backing.dupe(u8, runtime.notebook.transcript.items);
        defer backing.free(transcript_before);
        const next_before = runtime.notebook.next_entry_id;

        var block = assistant_presentation.CodeBlockPayload{
            .language = try backing.dupe(u8, ""),
            .code = try backing.dupe(u8, "CODE_BODY_MARK\n"),
        };
        failing.fail_index = failing.alloc_index + fail_after;
        const result = runtime.appendAssistantCodeBlockOwned(alloc, block);
        const induced = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        if (induced) induced_failures += 1;
        if (result) |id| {
            try std.testing.expect(!induced);
            try std.testing.expectEqual(id, runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].id());
            try std.testing.expect(std.mem.find(u8, runtime.notebook.transcript.items, "CODE_BODY_MARK") != null);
            break;
        } else |err| {
            block.deinit(backing);
            try std.testing.expect(induced);
            try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
            try std.testing.expectEqualStrings(transcript_before, runtime.notebook.transcript.items);
            try std.testing.expectEqual(ids.items.len, runtime.notebook.entries.items.len);
            for (ids.items, runtime.notebook.entries.items) |id, entry| try std.testing.expectEqual(id, entry.id());
            try std.testing.expectEqual(next_before, runtime.notebook.next_entry_id);
        }
    }
    try std.testing.expect(induced_failures > 0);
}

test "a rule append that runs out of memory before a frame commits leaves the transcript as it was" {
    // Pins that a failed allocation on the uncommitted append path leaves the transcript and its entries as they were.
    const backing = testing_allocator.no_resize;
    var induced_failures: usize = 0;
    var fail_after: usize = 0;
    while (true) : (fail_after += 1) {
        var failing = std.testing.FailingAllocator.init(backing, .{});
        const alloc = failing.allocator();
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(80, 14, 10),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "KEPT_ROW\n", .unknown_raw);
        try std.testing.expect(runtime.transcript_commit_state == .invalid);

        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(backing);
        for (runtime.notebook.entries.items) |entry| try ids.append(backing, entry.id());
        const transcript_before = try backing.dupe(u8, runtime.notebook.transcript.items);
        defer backing.free(transcript_before);
        const next_before = runtime.notebook.next_entry_id;

        failing.fail_index = failing.alloc_index + fail_after;
        const result = runtime.appendAssistantThematicRule(alloc);
        const induced = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        if (induced) induced_failures += 1;
        if (result) |id| {
            try std.testing.expect(!induced);
            try std.testing.expectEqual(id, runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].id());
            try std.testing.expect(runtime.notebook.transcript.items.len > transcript_before.len);
            break;
        } else |err| {
            try std.testing.expect(induced);
            try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
            try std.testing.expectEqualStrings(transcript_before, runtime.notebook.transcript.items);
            try std.testing.expectEqual(ids.items.len, runtime.notebook.entries.items.len);
            for (ids.items, runtime.notebook.entries.items) |id, entry| try std.testing.expectEqual(id, entry.id());
            try std.testing.expectEqual(next_before, runtime.notebook.next_entry_id);
        }
    }
    try std.testing.expect(induced_failures > 0);
}

test "rewrite publication keeps the frozen prefix when a finished turn holds a hidden notice" {
    const alloc = std.testing.allocator;
    const frozen_prefix = @import("frozen_prefix.zig");
    var runtime = TranscriptRuntime{
        .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 },
        .shadow_vt_alloc = alloc,
        .committed_frame_layout = .{ .terminal_cols = 80, .terminal_rows = 24 },
    };
    defer runtime.deinit(alloc);
    // A finished turn whose model call left a full-detail line, which the
    // inline transcript never draws.
    for (0..8) |_| _ = try runtime.appendRawTranscriptEntryClassified(alloc, "historical row\n", .unknown_raw);
    _ = try transcript_store.appendSemanticNoticeAtomic(&runtime, alloc, .{
        .topic = "model call",
        .tone = .neutral,
        .body = "12:00:01 PM · model",
        .visibility = .full_only,
    });
    _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 1200 });
    const live_id = try runtime.appendRawTranscriptEntryClassified(alloc, "live row\n", .unknown_raw);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "next live row\n", .unknown_raw);
    var source = try prepareRetentionSourceForTest(&runtime, alloc);
    defer source.deinit(alloc);
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .normal_buffer_recovery_pending = false,
        .flow = try alloc.dupe(u8, source.bytes),
        .retention_identity = try source_preparation.RetentionIdentity.capture(&runtime, alloc, &source),
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = source.transcript_visual_row_offsets[source.transcript_visual_row_offsets.len - 1],
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = 20, .partial_skip_rows = 0, .line_count = 20 },
        .cursor_row = 12,
        .cursor_col = 1,
        .occupied_last_row = 12,
        .occupied_last_row_blank = false,
        .layout_id = 0,
    } };
    var captured = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    captured.deinit(alloc);
    const boundary = frozen_prefix.boundary(runtime.notebook.entries.items);
    try std.testing.expect(boundary > 0);

    // Dropping a live row changes the entries, so its commit rebases the
    // committed flow over a copy of the transcript.
    try std.testing.expect(try transcript_store.dropEntriesAtomic(&runtime, alloc, &.{live_id}));

    // That copy left the live prefix in place: the next frame resumes after it.
    const slot = runtime.frozen_prefix.slots[@backingInt(frozen_prefix.Mode.prepared)] orelse return error.NoPrefix;
    try std.testing.expectEqual(boundary, slot.state.entry_count);
    const misses = runtime.frozen_prefix.misses;
    var resumed = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    resumed.deinit(alloc);
    try std.testing.expectEqual(misses, runtime.frozen_prefix.misses);
}

fn isTrimmedPlaceholder(entry: transcript_blocks.TranscriptEntry) bool {
    return entry == .raw_bytes and entry.raw_bytes.class == .command_output and
        entry.raw_bytes.tail_trimmed and entry.raw_bytes.bytes.len == 0;
}

fn holdsEntry(runtime: *const TranscriptRuntime, entry_id: u32) bool {
    for (runtime.notebook.entries.items) |entry| if (entry.id() == entry_id) return true;
    return false;
}

test "compacting trimmed command output past a page keeps the Ctrl+O anchor and a pinned row" {
    // This reaches both guards past a page.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{ .iterate = true, .follow_symlinks = false });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(alloc, session_dir, session_path, .writable, .{});
    defer capability.deinit();

    const line_count = 700;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(alloc);
    for (1..line_count + 1) |line| {
        var buffer: [32]u8 = undefined;
        try output.appendSlice(alloc, try std.mem.print(&buffer, "ROW_{d:03}\n", .{line}));
    }
    var capture_arena = std.heap.ArenaAllocator.init(alloc);
    defer capture_arena.deinit();
    var capture = try command_replay_store.Capture.create(capture_arena.allocator(), 8, &capability);
    capture.appendAccepted(capture_arena.allocator(), .stdout, output.items);
    const replay = capture.retain(capture_arena.allocator()) orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedAvailableReplay,
    };
    // Best-effort artifact cleanup; `tmp.cleanup()` removes the directory.
    defer capability.delete(.command_artifacts, descriptor.handle) catch {};

    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 24, 20) };
    defer runtime.deinit(alloc);
    var metrics: Metrics = .{};
    const styles: Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "" };
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "cmd-700" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, id, .stdout, output.items, true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf" },
        .result_memory = .{ .command_output_replay = replay },
    } });

    // Two trimmed rows, each more than a page into its own run.
    var run_position: usize = 0;
    var anchor_id: ?u32 = null;
    var pinned_id: ?u32 = null;
    var placeholders_before: usize = 0;
    for (runtime.notebook.entries.items) |*entry| {
        if (!isTrimmedPlaceholder(entry.*)) continue;
        placeholders_before += 1;
        run_position += 1;
        if (run_position == 300) anchor_id = entry.id();
        if (run_position == 600) {
            entry.raw_bytes.lifecycle_pinned = true;
            pinned_id = entry.id();
        }
    }
    try std.testing.expect(placeholders_before > 600);
    runtime.full_transcript.anchor_entry_id = anchor_id.?;

    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, id, true);

    // Each run keeps its first row, which stands for the run's rows: three
    // runs around the anchor and the pinned row, which stay as they are.
    var placeholders_after: usize = 0;
    var rows_after: usize = 0;
    for (runtime.notebook.entries.items) |entry| {
        if (!isTrimmedPlaceholder(entry)) continue;
        placeholders_after += 1;
        rows_after += entry.raw_bytes.trimmed_rows;
    }
    try std.testing.expect(placeholders_after < placeholders_before);
    try std.testing.expectEqual(@as(usize, 5), placeholders_after);
    try std.testing.expectEqual(placeholders_before, rows_after);
    try std.testing.expect(holdsEntry(&runtime, anchor_id.?));
    try std.testing.expect(holdsEntry(&runtime, pinned_id.?));
    try std.testing.expectEqual(anchor_id, runtime.fullTranscriptAnchorEntryId());
}

test "the first frame after a commit lends the source prepared before it" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(24, 10, 6),
        .owned_top_row = 1,
        .notebook = .{ .max_transcript_bytes = 1024 },
    };
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "fx welcome banner line one\nfx welcome banner line two\n", .welcome);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "row-0\nrow-1\nrow-2\n", .unknown_raw);

    var before = try runtime.cachedTranscriptSource(alloc);
    defer before.deinit(alloc);
    try std.testing.expect(before.welcome_cut_line != null);

    runtime.has_committed_frame = true;
    var after = try runtime.cachedTranscriptSource(alloc);
    defer after.deinit(alloc);
    var prepared = try runtime.prepareTranscriptSource(alloc, null);
    defer prepared.deinit(alloc);
    try prepared.ensureLineIndex(alloc);

    try std.testing.expectEqual(before.bytes.ptr, after.bytes.ptr);
    try std.testing.expectEqualStrings(prepared.bytes, after.bytes);
    try std.testing.expectEqual(@as(?usize, null), prepared.welcome_cut_line);
    try std.testing.expectEqual(prepared.welcome_cut_line, after.welcome_cut_line);
    try std.testing.expectEqual(prepared.welcome_boundary, after.welcome_boundary);
    try std.testing.expectEqualSlices(usize, prepared.hard_line_starts, after.hard_line_starts);
}

test "omitting a pending file tool hides only the reviewed call and preserves normal memo and in-place completion" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 24, 20),
        .owned_top_row = 1,
        .file_link_root = "/workspace",
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "┃ Update notes\n", .unknown_raw);
    const group_id = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };

    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "w1" },
        .presentation_group_id = group_id,
        .tool_name = "write_file",
        .activity_kind = .write,
        .arguments_json = "{\"path\":\"./dir/alpha.txt\",\"content\":\"one\\n\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{
        .id = .{ .turn_id = 1, .call_id = "w1" },
        .text = "Writing ./dir/alpha.txt",
    } });
    // Normalized relative and exact workspace-root absolute paths match;
    // different paths or bare basename suffixes never fall back or false-match.
    const w1_id = runtime.pendingFileToolEntryId(alloc, "write_file", "dir/alpha.txt") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(w1_id, runtime.pendingFileToolEntryId(alloc, "write_file", "/workspace/dir/alpha.txt").?);
    try std.testing.expectEqual(@as(?u32, null), runtime.pendingFileToolEntryId(alloc, "write_file", "alpha.txt"));
    try std.testing.expectEqual(@as(?u32, null), runtime.pendingFileToolEntryId(alloc, "write_file", "other/alpha.txt"));
    try std.testing.expectEqual(@as(?u32, null), runtime.pendingFileToolEntryId(alloc, "edit_file", "dir/alpha.txt"));

    // Before approval opens, the normal transcript shows the early pending row.
    {
        var normal = try runtime.cachedTranscriptSource(alloc);
        defer normal.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, normal.bytes, "Writing ") != null);
    }

    // While file approval owns the screen, omitting w1 leaves the prompt without
    // the pending row and caches the shared source across repeated repaints.
    {
        var first = try runtime.cachedTranscriptSourceOmittingEntry(alloc, w1_id);
        defer first.deinit(alloc);
        var second = try runtime.cachedTranscriptSourceOmittingEntry(alloc, w1_id);
        defer second.deinit(alloc);
        try std.testing.expectEqual(first.bytes.ptr, second.bytes.ptr);
        try std.testing.expect(std.mem.find(u8, first.bytes, "Update notes") != null);
        try std.testing.expect(std.mem.find(u8, first.bytes, "Writing ") == null);
    }

    // Adding another call in the same presentation group keeps that call visible when w1 is omitted.
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "w2" },
        .presentation_group_id = group_id,
        .tool_name = "write_file",
        .activity_kind = .write,
        .arguments_json = "{\"path\":\"beta.txt\",\"content\":\"two\\n\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{
        .id = .{ .turn_id = 1, .call_id = "w2" },
        .text = "Writing beta.txt",
    } });
    try std.testing.expectEqual(w1_id, runtime.pendingFileToolEntryId(alloc, "write_file", "dir/alpha.txt").?);
    const w2_id = runtime.pendingFileToolEntryId(alloc, "write_file", "beta.txt") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(w1_id != w2_id);

    {
        var review_ctx = try runtime.cachedTranscriptSourceOmittingEntry(alloc, w1_id);
        defer review_ctx.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, review_ctx.bytes, "Writing ") != null);
        try std.testing.expect(std.mem.find(u8, review_ctx.bytes, "alpha.txt") == null);
        try std.testing.expect(std.mem.find(u8, review_ctx.bytes, "beta.txt") != null);
    }

    // Normal memo and cache still project both pending rows cleanly after the omitted render.
    {
        var normal = try runtime.cachedTranscriptSource(alloc);
        defer normal.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, normal.bytes, "alpha.txt") != null);
        try std.testing.expect(std.mem.find(u8, normal.bytes, "beta.txt") != null);
    }

    // Completing w1 replaces its pending row in place with no duplicate rows.
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "w1" },
        .presentation_group_id = group_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
        .arguments_json = "{\"path\":\"./dir/alpha.txt\",\"content\":\"one\\n\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "w1" },
        .outcome = .{ .kind = .completed, .summary = "Wrote dir/alpha.txt +1 -0" },
    } });
    {
        var settled = try runtime.cachedTranscriptSource(alloc);
        defer settled.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, settled.bytes, "Writing ./dir/alpha.txt") == null);
        try std.testing.expect(std.mem.find(u8, settled.bytes, "alpha.txt") != null);
        try std.testing.expect(std.mem.find(u8, settled.bytes, "Writing beta.txt") != null);
    }
    try std.testing.expectEqual(@as(?u32, null), runtime.pendingFileToolEntryId(alloc, "write_file", "dir/alpha.txt"));
    try std.testing.expectEqual(w2_id, runtime.pendingFileToolEntryId(alloc, "write_file", "beta.txt").?);
}

test "compact tool group spec: drawn provisional tool group never moves below late prose" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 24, 20) };
    defer runtime.deinit(alloc);
    const group_id = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };

    // 1. Provisional call 1 starts before late prose arrives.
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = .{ .turn_id = 1, .step_id = 1, .call_id = "call-1" },
        .presentation_group_id = group_id,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo first\"}",
        .step_order = .{ .step_id = 1, .ordinal = 0 },
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{
        .id = .{ .turn_id = 1, .step_id = 1, .call_id = "call-1" },
        .text = "Writing a command: echo",
    } });

    // 2. Late prose arrives in the same step after call 1 was already drawn.
    var metrics: Metrics = .{};
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Middle prose.\n");

    // 3. Call 1 promotes to authoritative_started. It must stay ABOVE Middle prose (UI-4.13).
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .step_id = 1, .call_id = "call-1" },
        .presentation_group_id = group_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo first\"}",
        .step_order = .{ .step_id = 1, .ordinal = 0 },
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = .{ .turn_id = 1, .step_id = 1, .call_id = "call-1" },
        .outcome = .{ .kind = .completed, .summary = "Ran echo first" },
    } });

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    const tool_pos = std.mem.find(u8, source.bytes, "Ran ") orelse return error.TestUnexpectedResult;
    const prose_pos = std.mem.find(u8, source.bytes, "Middle prose.") orelse return error.TestUnexpectedResult;
    try std.testing.expect(tool_pos < prose_pos);
}

test "compact tool group spec: tall live tool group keeps one header with total failure count" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(80, 24, 18) };
    defer runtime.deinit(alloc);
    runtime.tail_preview_max_rows = 18;
    const group_id = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };

    var id_buf: [20][16]u8 = undefined;
    var cmd_buf: [20][64]u8 = undefined;
    var sum_buf: [20][64]u8 = undefined;
    for (0..20) |i| {
        const call_id = try std.mem.print(&id_buf[i], "sh-{d:0>2}", .{i});
        const fail = i % 2 == 1;
        const cmd = try std.mem.print(&cmd_buf[i], "{{\"action\":\"run\",\"command\":\"echo step-{d:0>2}\"}}", .{i});
        const summary = if (fail)
            try std.mem.print(&sum_buf[i], "Exited 1 echo step-{d:0>2}", .{i})
        else
            try std.mem.print(&sum_buf[i], "Ran echo step-{d:0>2}", .{i});
        const lid = types.ToolLifecycleId{ .turn_id = 1, .step_id = 1, .call_id = call_id };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = lid,
            .presentation_group_id = group_id,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = cmd,
            .step_order = .{ .step_id = 1, .ordinal = @intCast(i) },
        } });
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = lid,
            .outcome = .{
                .kind = if (fail) .failed else .completed,
                .summary = summary,
            },
            .result_memory = .{ .command_process_presentation = .{ .exit_code = if (fail) 1 else 0 } },
        } });
        // Prepare a frame after each call just like live rendering does.
        var frame_source = try runtime.prepareTranscriptSource(alloc, null);
        frame_source.deinit(alloc);
    }

    var final_source = try runtime.prepareTranscriptSource(alloc, null);
    defer final_source.deinit(alloc);
    // Must have ONE header with · 10 failed, never split into two headers (UI-4.11).
    var header_count: usize = 0;
    var lines = std.mem.splitScalar(u8, final_source.bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "Ran commands") != null) header_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), header_count);
    try std.testing.expect(std.mem.find(u8, final_source.bytes, "· 10 failed") != null);
}

test "compact tool group spec: paint frame clears stale normal buffer recovery so tall open group respects finality floor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(80, 14, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    // 1. Seed a few committed lines before the tool group (history == view == 0).
    for (0..3) |i| {
        var buf: [32]u8 = undefined;
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "intro line {d}\n", .{i}), .unknown_raw);
    }
    {
        var src = try runtime.prepareTranscriptSource(alloc, null);
        defer src.deinit(alloc);
        var prep = try prepareTestSourceForCurrentArea(&runtime, alloc, &src);
        defer prep.deinit(alloc);
        try commitPreparedForTest(&runtime, alloc, &src, &prep);
    }

    // 2. Simulate an early in-place rewrite (e.g. command output consolidation
    // on shell 0 while history_visual_offset == visual_offset) setting
    // normal_buffer_recovery_pending = true, followed by a normal .paint frame
    // that repaints the viewport with zero rows owed behind it.
    runtime.transcript_commit_state.stable.normal_buffer_recovery_pending = true;
    const group_id = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    var id_buf: [14][16]u8 = undefined;
    var cmd_buf: [14][64]u8 = undefined;
    var sum_buf: [14][64]u8 = undefined;
    for (0..12) |i| {
        const call_id = try std.mem.print(&id_buf[i], "c-{d:0>2}", .{i});
        const cmd = try std.mem.print(&cmd_buf[i], "{{\"action\":\"run\",\"command\":\"echo s-{d:0>2}\"}}", .{i});
        const sum = try std.mem.print(&sum_buf[i], "Ran echo s-{d:0>2}", .{i});
        const lid = types.ToolLifecycleId{ .turn_id = 1, .step_id = 1, .call_id = call_id };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = lid,
            .presentation_group_id = group_id,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = cmd,
            .step_order = .{ .step_id = 1, .ordinal = @intCast(i) },
        } });
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = lid,
            .outcome = .{ .kind = .completed, .summary = sum },
            .result_memory = .{ .command_process_presentation = .{ .exit_code = 0 } },
        } });
        // Commit a frame after each call so the early .paint frame clears the stale flag
        // and later calls grow visual_offset past the finality floor.
        var src = try runtime.prepareTranscriptSource(alloc, null);
        defer src.deinit(alloc);
        var prep = try prepareTestSourceForCurrentArea(&runtime, alloc, &src);
        defer prep.deinit(alloc);
        try commitPreparedForTest(&runtime, alloc, &src, &prep);
    }

    // 3. Add a still-running call so the group is open and taller than the 8-row area.
    const pending_id = types.ToolLifecycleId{ .turn_id = 1, .step_id = 1, .call_id = "c-12" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = pending_id,
        .presentation_group_id = group_id,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo s-12\"}",
        .step_order = .{ .step_id = 1, .ordinal = 12 },
    } });
    {
        var src = try runtime.prepareTranscriptSource(alloc, null);
        defer src.deinit(alloc);
        var prep = try prepareTestSourceForCurrentArea(&runtime, alloc, &src);
        defer prep.deinit(alloc);
        try commitPreparedForTest(&runtime, alloc, &src, &prep);
    }

    // 4. On the next quiet tick (source_compatible == true) while the group is
    // still open and taller than the viewport, the finality floor MUST hold:
    // semantic_rows == 0 and history_visual_offset stays at or below the group floor.
    const held_history = runtime.transcript_commit_state.stable.history_visual_offset;
    const held_view = runtime.transcript_commit_state.stable.visual_offset;
    const held_recovery = runtime.transcript_commit_state.stable.normal_buffer_recovery_pending;
    errdefer std.debug.print("held_view={d} held_history={d} held_recovery={}\n", .{ held_view, held_history, held_recovery });
    try std.testing.expect(held_view > held_history);
    try std.testing.expect(!held_recovery);
    var quiet_src = try runtime.prepareTranscriptSource(alloc, null);
    defer quiet_src.deinit(alloc);
    var quiet_prep = try prepareTestSourceForCurrentArea(&runtime, alloc, &quiet_src);
    defer quiet_prep.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&quiet_prep, false, false);
    errdefer std.debug.print("facts: compat={} hold={} sem={d} plan={d}\n", .{ facts.source_compatible, facts.finality_hold, facts.semantic_rows, facts.planned_rows });
    try std.testing.expect(facts.source_compatible);
    try std.testing.expect(facts.finality_hold);
    try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);
}

test "empty view replay stays behind live view on footer height change" {
    const alloc = std.testing.allocator;
    const committed_flow = "row-00\nrow-01\nrow-02\nrow-03\n";
    const target_flow = committed_flow ++ "row-04\nrow-05\nrow-06\nrow-07\nrow-08\nrow-09\n";
    var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
    defer runtime.deinit(alloc);
    try installStableAnchorForTest(&runtime, alloc, committed_flow, testSelection(4), 4, 1, 1, 1);
    runtime.transcript_commit_state.stable.total_visual_rows = 4;

    var source = try testSource(alloc, target_flow, 20);
    defer source.deinit(alloc);
    runtime.layout = transcriptTestLayout(20, 8, 3);
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, .{ .top = 1, .bottom = 3 }, true);
    defer prepared.deinit(alloc);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, true, false);
    try std.testing.expect(facts.geometry_rebase);
    try std.testing.expectEqual(@as(u32, 3), facts.semantic_rows);
    try std.testing.expectEqual(@as(u32, 0), facts.semantic_progress_rows);
    try std.testing.expect(!facts.recovery_tracks_semantic_progress);
    try std.testing.expect(facts.history_behind_live_view);

    var plan = testPaintPlan(&runtime, prepared.selection);
    const scroll_plan = render_engine.frame_scroll_plan.merge(8, 1, 0, facts.planned_rows);
    var transition = try finalizeTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
        true,
        false,
    );
    defer transition.deinit(alloc);
    try std.testing.expectEqual(render_engine.frame_scroll_plan.FrameDocumentAppendClear{ .rows = 3 }, transition.document_append.clear);
    {
        const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
            .bytes_written = 1,
            .changed_cells = 1,
            .full_repaint = true,
            .terminal_scroll_rows_committed = 1,
            .document_append_committed = false,
            .committed_cursor_row = 1,
            .committed_cursor_col = 1,
            .shadow_state = .terminal_partial_write,
            .cut = scrollCutForTest(),
            .next_invalidation = .empty(),
        };
        runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
    }
    const receipt = runtime.transcript_commit_state.recovering;
    try std.testing.expectEqual(@as(u32, 4), receipt.accepted_visual_offset);
    try std.testing.expectEqual(@as(u32, 0), receipt.remaining_semantic_progress_rows);
    try std.testing.expect(!receipt.tracks_semantic_progress);
    try std.testing.expect(receipt.history_behind_live_view);
}

test "empty view replay requires compatible range across displaced catchup and recovery" {
    const alloc = std.testing.allocator;
    const committed_flow = "row-00\nrow-01\nrow-02\nrow-03\n";
    const target_flow = committed_flow ++ "row-04\nrow-05\nrow-06\nrow-07\nrow-08\nrow-09\n";

    // Positive control: displaced footer history replay succeeds when layout matches.
    {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(&runtime, alloc, committed_flow, testSelection(4), 4, 1, 1, 1);
        runtime.transcript_commit_state.stable.total_visual_rows = 4;

        var source = try testSource(alloc, target_flow, 20);
        defer source.deinit(alloc);
        runtime.layout = transcriptTestLayout(20, 8, 3);
        var metrics: Metrics = .{};
        var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, .{ .top = 1, .bottom = 3 }, true);
        defer prepared.deinit(alloc);
        const facts = runtime.planTranscriptScrollForFrame(&prepared, true, true);
        try std.testing.expect(facts.semantic_rows > 0);
        try std.testing.expectEqual(@as(u16, 3), facts.planned_rows);
    }

    // Displaced footer history replay with empty view and layout mismatch.
    {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(&runtime, alloc, committed_flow, testSelection(4), 4, 1, 1, 1);
        runtime.transcript_commit_state.stable.total_visual_rows = 4;
        runtime.committed_frame_layout.layout_id +%= 1;

        var source = try testSource(alloc, target_flow, 20);
        defer source.deinit(alloc);
        runtime.layout = transcriptTestLayout(20, 8, 3);
        var metrics: Metrics = .{};
        var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, .{ .top = 1, .bottom = 3 }, true);
        defer prepared.deinit(alloc);
        const facts = runtime.planTranscriptScrollForFrame(&prepared, true, true);
        try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
        try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);

        var plan = testPaintPlan(&runtime, prepared.selection);
        const scroll_plan = render_engine.frame_scroll_plan.merge(8, 1, 0, facts.planned_rows);
        var transition = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source,
            &prepared,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
            &plan,
            scroll_plan,
            true,
            true,
        );
        defer transition.deinit(alloc);
        try std.testing.expect(transition.history_catchup_pending);
        try std.testing.expect(transition.history_settle_pending);
    }

    // history_catchup_pending and normal_buffer_recovery_pending when history == view == total
    // and layout_id mismatches: frame 1 withholds, keeps live selection (does not stage stale
    // history projection when clearing recovery), schedules one follow-up frame, and frame 2
    // settles without spinning.
    inline for (.{ true, false }) |is_catchup| {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(&runtime, alloc, committed_flow, testSelection(4), 4, 1, 1, 1);
        runtime.transcript_commit_state.stable.total_visual_rows = 4;
        if (is_catchup) {
            runtime.transcript_commit_state.stable.history_catchup_pending = true;
        } else {
            runtime.transcript_commit_state.stable.normal_buffer_recovery_pending = true;
        }
        runtime.committed_frame_layout.layout_id +%= 1;

        var source = try testSource(alloc, target_flow, 20);
        defer source.deinit(alloc);
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        const live_start_line = prepared.selection.start_line;
        const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
        try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
        try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);

        var plan = testPaintPlan(&runtime, prepared.selection);
        const scroll_plan = render_engine.frame_scroll_plan.merge(8, 1, 0, facts.planned_rows);
        var transition = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source,
            &prepared,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
            &plan,
            scroll_plan,
            false,
            false,
        );
        defer transition.deinit(alloc);
        try std.testing.expect(!transition.normal_buffer_recovery_pending);
        try std.testing.expectEqual(live_start_line, transition.selection.start_line);
        try std.testing.expect(transition.history_catchup_pending);
        try std.testing.expect(transition.history_settle_pending);

        {
            const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
                .bytes_written = 1,
                .changed_cells = 1,
                .full_repaint = true,
                .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
                .document_append_committed = !transition.document_append.isEmpty(),
                .committed_cursor_row = transition.cursor_row,
                .committed_cursor_col = transition.cursor_col,
                .shadow_state = .committed,
                .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
            };
            runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
        }
        try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (transition.recovery_projection_deferred) transition.visual_offset else null);

        // Frame 2: layout_id now matches, so catch-up runs and clears settle_pending.
        var source2 = try testSource(alloc, target_flow, 20);
        defer source2.deinit(alloc);
        var prepared2 = try prepareTestSourceForCurrentArea(&runtime, alloc, &source2);
        defer prepared2.deinit(alloc);
        const facts2 = runtime.planTranscriptScrollForFrame(&prepared2, false, false);
        try std.testing.expect(facts2.semantic_rows > 0);
        var plan2 = testPaintPlan(&runtime, prepared2.selection);
        const scroll_plan2 = render_engine.frame_scroll_plan.merge(8, 1, 0, facts2.planned_rows);
        var transition2 = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source2,
            &prepared2,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan2),
            &plan2,
            scroll_plan2,
            false,
            false,
        );
        defer transition2.deinit(alloc);
        try std.testing.expect(!transition2.history_settle_pending);
    }

    // Positive control: catch-up and recovery replay immediately when layout matches.
    inline for (.{ true, false }) |is_catchup| {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(&runtime, alloc, committed_flow, testSelection(4), 4, 1, 1, 1);
        runtime.transcript_commit_state.stable.total_visual_rows = 4;
        if (is_catchup) {
            runtime.transcript_commit_state.stable.history_catchup_pending = true;
        } else {
            runtime.transcript_commit_state.stable.normal_buffer_recovery_pending = true;
        }
        var source = try testSource(alloc, target_flow, 20);
        defer source.deinit(alloc);
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
        try std.testing.expect(facts.semantic_rows > 0);
    }
}

test "empty view replay keeps catchup pending across same-width height change" {
    const alloc = std.testing.allocator;
    const committed_flow = "row-00\nrow-01\nrow-02\nrow-03\n";
    const target_flow = committed_flow ++ "row-04\nrow-05\nrow-06\nrow-07\nrow-08\nrow-09\n";
    inline for (.{ false, true }) |had_recovery| {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(&runtime, alloc, committed_flow, testSelection(4), 4, 1, 1, 1);
        runtime.transcript_commit_state.stable.total_visual_rows = 4;
        runtime.transcript_commit_state.stable.normal_buffer_recovery_pending = had_recovery;

        runtime.layout = transcriptTestLayout(20, 7, 3);
        var source = try testSource(alloc, target_flow, 20);
        defer source.deinit(alloc);
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        const live_start_line = prepared.selection.start_line;
        const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
        try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
        try std.testing.expect(facts.finality_hold);

        var plan = testPaintPlan(&runtime, prepared.selection);
        const scroll_plan = render_engine.frame_scroll_plan.merge(7, 1, 0, facts.planned_rows);
        var transition = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source,
            &prepared,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
            &plan,
            scroll_plan,
            false,
            false,
        );
        defer transition.deinit(alloc);
        try std.testing.expect(!transition.normal_buffer_recovery_pending);
        try std.testing.expectEqual(live_start_line, transition.selection.start_line);
        try std.testing.expect(transition.history_catchup_pending);
        try std.testing.expect(transition.history_settle_pending);

        {
            const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
                .bytes_written = 1,
                .changed_cells = 1,
                .full_repaint = true,
                .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
                .document_append_committed = !transition.document_append.isEmpty(),
                .committed_cursor_row = transition.cursor_row,
                .committed_cursor_col = transition.cursor_col,
                .shadow_state = .committed,
                .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
            };
            runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
        }
        try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (transition.recovery_projection_deferred) transition.visual_offset else null);

        // Frame 2: terminal_rows is now committed at 7; catch-up replays and stops spinning.
        var source2 = try testSource(alloc, target_flow, 20);
        defer source2.deinit(alloc);
        var prepared2 = try prepareTestSourceForCurrentArea(&runtime, alloc, &source2);
        defer prepared2.deinit(alloc);
        const facts2 = runtime.planTranscriptScrollForFrame(&prepared2, false, false);
        try std.testing.expect(facts2.semantic_rows > 0);
        var plan2 = testPaintPlan(&runtime, prepared2.selection);
        const scroll_plan2 = render_engine.frame_scroll_plan.merge(7, 1, 0, facts2.planned_rows);
        var transition2 = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source2,
            &prepared2,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan2),
            &plan2,
            scroll_plan2,
            false,
            false,
        );
        defer transition2.deinit(alloc);
        try std.testing.expect(!transition2.history_settle_pending);
    }

    // Persistently unmaterializable frame after commit does not spin.
    {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(&runtime, alloc, committed_flow, testSelection(4), 4, 1, 1, 1);
        runtime.transcript_commit_state.stable.total_visual_rows = 4;

        runtime.layout = transcriptTestLayout(20, 7, 3);
        var source = try testSource(alloc, target_flow, 20);
        defer source.deinit(alloc);
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
        var plan = testPaintPlan(&runtime, prepared.selection);
        const scroll_plan = render_engine.frame_scroll_plan.merge(7, 1, 0, facts.planned_rows);
        var transition = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source,
            &prepared,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
            &plan,
            scroll_plan,
            false,
            false,
        );
        defer transition.deinit(alloc);
        try std.testing.expect(transition.history_settle_pending);
        {
            const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
                .bytes_written = 1,
                .changed_cells = 1,
                .full_repaint = true,
                .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
                .document_append_committed = !transition.document_append.isEmpty(),
                .committed_cursor_row = transition.cursor_row,
                .committed_cursor_col = transition.cursor_col,
                .shadow_state = .committed,
                .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
            };
            runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
        }
        try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (transition.recovery_projection_deferred) transition.visual_offset else null);

        // While layout already matches, hold catch-up with fill_paused_for_open
        // (unchanged source, no recovery_rebase, releasable rows remain): must not spin.
        runtime.full_transcript_open_request = .{
            .content_revision = runtime.notebook.full_transcript_content_revision,
            .cols = runtime.layout.cols,
            .anchor = runtime.full_transcript_page_anchor,
        };
        var source2 = try testSource(alloc, target_flow, 20);
        defer source2.deinit(alloc);
        var prepared2 = try prepareTestSourceForCurrentArea(&runtime, alloc, &source2);
        defer prepared2.deinit(alloc);
        const facts2 = runtime.planTranscriptScrollForFrame(&prepared2, false, false);
        try std.testing.expectEqual(@as(u32, 0), facts2.semantic_rows);
        try std.testing.expect(!facts2.recovery_rebase);
        var plan2 = testPaintPlan(&runtime, prepared2.selection);
        const scroll_plan2 = render_engine.frame_scroll_plan.merge(7, 1, 0, facts2.planned_rows);
        var transition2 = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source2,
            &prepared2,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan2),
            &plan2,
            scroll_plan2,
            false,
            false,
        );
        defer transition2.deinit(alloc);
        try std.testing.expect(transition2.history_catchup_pending);
        try std.testing.expect(!transition2.history_settle_pending);
    }
}

test "empty view replay wakes settle frame once finalizing tail unblocks prefix" {
    const alloc = std.testing.allocator;
    const committed_flow = "row-00\nrow-01\nrow-02\nrow-03\n";
    const persistent_flow = committed_flow ++ "row-04\nrow-05\n";
    const target_flow = persistent_flow ++ "row-06\nrow-07\nrow-08\nrow-09\n";
    const tail_row_offset: usize = "row-00\nrow-01\nrow-02\n".len;
    const tail_lines = [_]transcript_blocks.LineProvenance{
        .unattributed,
        .unattributed,
        .unattributed,
        .{ .entry = .{
            .entry_id = transcript_store.tail_entry_id,
            .entry_class = .assistant_turn,
        } },
    };

    const AnchorMode = enum { catchup, recovery, plain };
    inline for (.{ AnchorMode.catchup, AnchorMode.recovery, AnchorMode.plain }) |mode| {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(&runtime, alloc, committed_flow, testSelection(4), 4, 1, 1, 1);
        runtime.transcript_commit_state.stable.total_visual_rows = 4;
        runtime.transcript_commit_state.stable.retention_identity.lines = try alloc.dupe(
            transcript_blocks.LineProvenance,
            &tail_lines,
        );
        switch (mode) {
            .catchup => runtime.transcript_commit_state.stable.history_catchup_pending = true,
            .recovery => runtime.transcript_commit_state.stable.normal_buffer_recovery_pending = true,
            .plain => {},
        }
        runtime.render_requests.clearReason(.transcript);

        var source = try testSource(alloc, target_flow, 20);
        defer source.deinit(alloc);
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
        try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
        try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);
        try std.testing.expect(!facts.recovery_rebase);
        try std.testing.expect(!facts.geometry_rebase);
        try std.testing.expect(facts.finality_hold);

        var plan = testPaintPlan(&runtime, prepared.selection);
        const scroll_plan = render_engine.frame_scroll_plan.merge(8, 1, 0, facts.planned_rows);
        var transition = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source,
            &prepared,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
            &plan,
            scroll_plan,
            false,
            false,
        );
        defer transition.deinit(alloc);
        try std.testing.expect(!transition.normal_buffer_recovery_pending);
        try std.testing.expect(transition.history_catchup_pending);
        try std.testing.expect(transition.history_settle_pending);

        {
            const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
                .bytes_written = 1,
                .changed_cells = 1,
                .full_repaint = true,
                .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
                .document_append_committed = !transition.document_append.isEmpty(),
                .committed_cursor_row = transition.cursor_row,
                .committed_cursor_col = transition.cursor_col,
                .shadow_state = .committed,
                .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
            };
            runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
        }
        try std.testing.expect(runtime.render_requests.hasReason(.transcript));
        try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (transition.recovery_projection_deferred) transition.visual_offset else null);
        runtime.render_requests.clearReason(.transcript);

        var source2 = try testSource(alloc, target_flow, 20);
        defer source2.deinit(alloc);
        var prepared2 = try prepareTestSourceForCurrentArea(&runtime, alloc, &source2);
        defer prepared2.deinit(alloc);
        const facts2 = runtime.planTranscriptScrollForFrame(&prepared2, false, false);
        try std.testing.expectEqual(@as(u32, 2), facts2.semantic_rows);
        var plan2 = testPaintPlan(&runtime, prepared2.selection);
        const scroll_plan2 = render_engine.frame_scroll_plan.merge(8, 1, 0, facts2.planned_rows);
        var transition2 = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source2,
            &prepared2,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan2),
            &plan2,
            scroll_plan2,
            false,
            false,
        );
        defer transition2.deinit(alloc);
        try std.testing.expect(!transition2.history_catchup_pending);
        try std.testing.expect(!transition2.history_settle_pending);
    }

    // Negative control: an unfinalized tail on a persistent empty view (4, 6, 6)
    // must not schedule follow-up frames across consecutive commits, whether
    // finality.tail_start clamps release or is null.
    inline for (.{ @as(?usize, tail_row_offset), @as(?usize, null) }) |tail_start| {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(&runtime, alloc, persistent_flow, testSelection(6), 6, 1, 1, 1);
        runtime.transcript_commit_state.stable.history_visual_offset = 4;
        runtime.transcript_commit_state.stable.total_visual_rows = 6;
        runtime.transcript_commit_state.stable.history_catchup_pending = true;
        runtime.transcript_commit_state.stable.retention_identity.lines = try alloc.dupe(
            transcript_blocks.LineProvenance,
            &tail_lines,
        );

        for (0..2) |_| {
            runtime.render_requests.clearReason(.transcript);
            var source = try testSource(alloc, persistent_flow, 20);
            defer source.deinit(alloc);
            source.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, &tail_lines);
            source.finality.tail_start = tail_start;
            var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
            defer prepared.deinit(alloc);
            try transcript_painter.reprojectPreparedTranscriptForVisualOffset(
                alloc,
                runtime.layout,
                &prepared,
                .{ .top = 1, .bottom = 4 },
                6,
            );
            const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
            try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
            try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);
            try std.testing.expect(!facts.recovery_rebase);

            var plan = testPaintPlan(&runtime, prepared.selection);
            const scroll_plan = render_engine.frame_scroll_plan.merge(8, 1, 0, facts.planned_rows);
            var transition = try finalizeTranscriptTransitionForTest(
                &runtime,
                alloc,
                &source,
                &prepared,
                render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
                &plan,
                scroll_plan,
                false,
                false,
            );
            defer transition.deinit(alloc);
            try std.testing.expect(transition.history_catchup_pending);
            try std.testing.expect(!transition.history_settle_pending);

            {
                const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
                    .bytes_written = 1,
                    .changed_cells = 1,
                    .full_repaint = true,
                    .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
                    .document_append_committed = !transition.document_append.isEmpty(),
                    .committed_cursor_row = transition.cursor_row,
                    .committed_cursor_col = transition.cursor_col,
                    .shadow_state = .committed,
                    .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
                };
                runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
            }
            try std.testing.expectEqual(@as(u32, 4), try stableHistoryVisualOffsetForTest(&runtime));
            try std.testing.expect(!runtime.render_requests.hasReason(.transcript));
            try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (transition.recovery_projection_deferred) transition.visual_offset else null);
        }
    }
}

test "empty view replay defers settle frame while full transcript open request is pending" {
    const alloc = std.testing.allocator;
    const committed_flow = "row-00\nrow-01\nrow-02\nrow-03\n";
    const target_flow = committed_flow ++ "row-04\nrow-05\nrow-06\nrow-07\nrow-08\nrow-09\n";

    // Frame-1 suppression for same-width height mismatch and displaced footer
    // geometry rebase while a full-transcript open request is pending, then
    // resume via cancelPendingFullTranscriptOpen.
    const Case = enum { height_mismatch, geometry_rebase };
    inline for (.{ Case.height_mismatch, Case.geometry_rebase }) |case| {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(&runtime, alloc, committed_flow, testSelection(4), 4, 1, 1, 1);
        runtime.transcript_commit_state.stable.total_visual_rows = 4;
        const rows: u16 = switch (case) {
            .height_mismatch => 7,
            .geometry_rebase => 8,
        };
        const footer_changed = case == .geometry_rebase;
        if (case == .geometry_rebase) {
            runtime.committed_frame_layout.layout_id +%= 1;
        }
        runtime.layout = transcriptTestLayout(20, rows, 3);
        runtime.full_transcript_open_request = .{
            .content_revision = runtime.notebook.full_transcript_content_revision,
            .cols = runtime.layout.cols,
            .anchor = runtime.full_transcript_page_anchor,
        };
        runtime.render_requests.clearReason(.transcript);

        var source = try testSource(alloc, target_flow, 20);
        defer source.deinit(alloc);
        var metrics: Metrics = .{};
        var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(
            alloc,
            &metrics,
            &source,
            .{ .top = 1, .bottom = 3 },
            footer_changed,
        );
        defer prepared.deinit(alloc);
        const facts = runtime.planTranscriptScrollForFrame(&prepared, footer_changed, footer_changed);
        try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
        try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);
        try std.testing.expect(!facts.recovery_rebase);
        try std.testing.expectEqual(footer_changed, facts.geometry_rebase);

        var plan = testPaintPlan(&runtime, prepared.selection);
        const scroll_plan = render_engine.frame_scroll_plan.merge(rows, 1, 0, facts.planned_rows);
        var transition = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source,
            &prepared,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
            &plan,
            scroll_plan,
            footer_changed,
            footer_changed,
        );
        defer transition.deinit(alloc);
        try std.testing.expect(transition.history_catchup_pending);
        try std.testing.expect(!transition.history_settle_pending);

        {
            const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
                .bytes_written = 1,
                .changed_cells = 1,
                .full_repaint = true,
                .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
                .document_append_committed = !transition.document_append.isEmpty(),
                .committed_cursor_row = transition.cursor_row,
                .committed_cursor_col = transition.cursor_col,
                .shadow_state = .committed,
                .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
            };
            runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
        }
        try std.testing.expect(!runtime.render_requests.hasReason(.transcript));
        try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (transition.recovery_projection_deferred) transition.visual_offset else null);

        try std.testing.expect(runtime.cancelPendingFullTranscriptOpen());
        try std.testing.expect(runtime.full_transcript_open_request == null);
        try std.testing.expect(runtime.render_requests.hasReason(.transcript));
        runtime.render_requests.clearReason(.transcript);

        var source2 = try testSource(alloc, target_flow, 20);
        defer source2.deinit(alloc);
        var prepared2 = try prepareTestSourceForCurrentArea(&runtime, alloc, &source2);
        defer prepared2.deinit(alloc);
        const facts2 = runtime.planTranscriptScrollForFrame(&prepared2, false, false);
        try std.testing.expect(facts2.semantic_rows > 0);
        var plan2 = testPaintPlan(&runtime, prepared2.selection);
        const scroll_plan2 = render_engine.frame_scroll_plan.merge(rows, 1, 0, facts2.planned_rows);
        var transition2 = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source2,
            &prepared2,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan2),
            &plan2,
            scroll_plan2,
            false,
            false,
        );
        defer transition2.deinit(alloc);
        try std.testing.expect(!transition2.history_catchup_pending);
        try std.testing.expect(!transition2.history_settle_pending);
    }

    // Opening and closing full transcript after suppression clears
    // full_transcript_open_content_revision so restore reports .changed and
    // requests a transcript frame to finish catch-up.
    {
        var runtime = TranscriptRuntime{ .layout = transcriptTestLayout(20, 8, 4), .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(&runtime, alloc, committed_flow, testSelection(4), 4, 1, 1, 1);
        runtime.transcript_commit_state.stable.total_visual_rows = 4;
        runtime.notebook.full_transcript_content_revision = 7;
        runtime.layout = transcriptTestLayout(20, 7, 3);
        runtime.full_transcript_open_request = .{
            .content_revision = runtime.notebook.full_transcript_content_revision,
            .cols = runtime.layout.cols,
            .anchor = runtime.full_transcript_page_anchor,
        };
        runtime.render_requests.clearReason(.transcript);

        var source = try testSource(alloc, target_flow, 20);
        defer source.deinit(alloc);
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
        var plan = testPaintPlan(&runtime, prepared.selection);
        const scroll_plan = render_engine.frame_scroll_plan.merge(7, 1, 0, facts.planned_rows);
        var transition = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source,
            &prepared,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
            &plan,
            scroll_plan,
            false,
            false,
        );
        defer transition.deinit(alloc);
        try std.testing.expect(transition.history_catchup_pending);
        try std.testing.expect(!transition.history_settle_pending);

        {
            const transition_commit_result: render_engine.terminal_diff.FrameCommitResult = .{
                .bytes_written = 1,
                .changed_cells = 1,
                .full_repaint = true,
                .terminal_scroll_rows_committed = scroll_plan.terminal_scroll_rows,
                .document_append_committed = !transition.document_append.isEmpty(),
                .committed_cursor_row = transition.cursor_row,
                .committed_cursor_col = transition.cursor_col,
                .shadow_state = .committed,
                .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
            };
            runtime.consumeTranscriptTransitionWithCommit(alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
        }
        try std.testing.expect(!runtime.render_requests.hasReason(.transcript));
        try transcript_runtime.paintCommittedViewIntoShadowForTest(&runtime, if (transition.recovery_projection_deferred) transition.visual_offset else null);

        runtime.full_transcript_open_request = null;
        try std.testing.expect(runtime.setTranscriptPresentationDepth(.full));
        try std.testing.expectEqual(@as(?u64, null), runtime.full_transcript_open_content_revision);
        try std.testing.expect(runtime.fullTranscriptPrimaryRestore() == .changed);
        runtime.render_requests.clearReason(.transcript);
        try std.testing.expect(runtime.setTranscriptPresentationDepth(.inline_mode));
        try std.testing.expect(runtime.render_requests.hasReason(.transcript));

        var source2 = try testSource(alloc, target_flow, 20);
        defer source2.deinit(alloc);
        var prepared2 = try prepareTestSourceForCurrentArea(&runtime, alloc, &source2);
        defer prepared2.deinit(alloc);
        const facts2 = runtime.planTranscriptScrollForFrame(&prepared2, false, false);
        try std.testing.expect(facts2.semantic_rows > 0);
        var plan2 = testPaintPlan(&runtime, prepared2.selection);
        const scroll_plan2 = render_engine.frame_scroll_plan.merge(7, 1, 0, facts2.planned_rows);
        var transition2 = try finalizeTranscriptTransitionForTest(
            &runtime,
            alloc,
            &source2,
            &prepared2,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan2),
            &plan2,
            scroll_plan2,
            false,
            false,
        );
        defer transition2.deinit(alloc);
        try std.testing.expect(!transition2.history_catchup_pending);
        try std.testing.expect(!transition2.history_settle_pending);
    }
}

test "pending turn summary holds hidden mark, survives flush OOM, swaps with slot, and clears on clearTranscript" {
    const alloc = std.testing.allocator;
    const tb = @import("../render_engine/transcript_blocks.zig");
    var runtime: TranscriptRuntime = .{ .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 } };
    defer runtime.deinit(alloc);

    try runtime.holdTurnSummary(alloc, .{ .completed_at_ms = 500, .turn_duration_ms = 2_000 }, false);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    const mark = runtime.notebook.entries.items[0].raw_bytes;
    try std.testing.expect(tb.isTurnEndMark(mark));
    runtime.pending_turn_summary.?.recap = .{ .text = try alloc.dupe(u8, "Ran 1 command · ") };

    // Pre-commit OOM keeps pending_turn_summary intact without leaking or duplicating.
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, runtime.flushPendingTurnSummary(failing.allocator()));
    try std.testing.expect(runtime.pending_turn_summary != null);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);

    // Slot swap isolates pending_turn_summary per transcript.
    var slot: transcript_runtime.TranscriptSlot = undefined;
    TranscriptRuntime.initSlotInto(&slot);
    defer TranscriptRuntime.deinitSlot(&slot, alloc);
    runtime.swapSlot(&slot);
    try std.testing.expect(runtime.pending_turn_summary == null);
    try std.testing.expect(slot.pending_turn_summary != null);
    runtime.swapSlot(&slot);

    // Flushing writes once and leaves pending_turn_summary null.
    try std.testing.expect(try runtime.flushPendingTurnSummary(alloc));
    try std.testing.expect(runtime.pending_turn_summary == null);
    try std.testing.expect(!try runtime.flushPendingTurnSummary(alloc));
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.entries.items.len);
    const visible = runtime.notebook.entries.items[1].raw_bytes;
    try std.testing.expect(!tb.isTurnEndMark(visible));
    try std.testing.expectEqualStrings("Ran 1 command · ", visible.turn_recap.text);

    // clearTranscript frees any held summary.
    try runtime.holdTurnSummary(alloc, .{ .turn_duration_ms = 1_000 }, true);
    runtime.pending_turn_summary.?.recap = .{ .text = try alloc.dupe(u8, "Old · ") };
    runtime.clearTranscript(alloc);
    try std.testing.expect(runtime.pending_turn_summary == null);
}

fn buildNumberedFlowForTest(alloc: Allocator, line_count: usize, trailing_newline: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (0..line_count) |i| {
        var buf: [24]u8 = undefined;
        const line = try std.mem.print(&buf, "row-{d:0>2}", .{i});
        try out.appendSlice(alloc, line);
        if (i + 1 < line_count or trailing_newline) try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

fn makePlanAndLayoutForTest(
    runtime: *const TranscriptRuntime,
    selection: viewport_selection.ViewportSelection,
    destructive: bool,
) !struct {
    plan: render_engine.paint_plan.PaintPlan,
    layout: render_engine.frame_layout.CommittedLayoutSnapshot,
} {
    var plan = testPaintPlan(runtime, selection);
    if (destructive and !runtime.committed_frame_layout.transcript_area.isEmpty()) {
        try plan.invalidation.append(.{
            .reason = .external_clear,
            .top = runtime.committed_frame_layout.transcript_area.top,
            .bottom = runtime.committed_frame_layout.transcript_area.bottom,
        });
    }
    return .{
        .plan = plan,
        .layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
    };
}

fn commitFullTransitionForTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    transition: *transcript_runtime.TranscriptTransition,
) !void {
    const result: render_engine.terminal_diff.FrameCommitResult = .{
        .bytes_written = 1,
        .changed_cells = 1,
        .full_repaint = true,
        .terminal_scroll_rows_committed = transition.scroll_plan.terminal_scroll_rows,
        .document_append_committed = !transition.document_append.isEmpty(),
        .committed_cursor_row = transition.cursor_row,
        .committed_cursor_col = transition.cursor_col,
        .shadow_state = .committed,
        .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
    };
    runtime.consumeTranscriptTransitionWithCommit(
        alloc,
        transition,
        result,
        result.scrollCommit(transition.scroll_plan),
    );
    try transcript_runtime.paintCommittedViewIntoShadowForTest(
        runtime,
        if (transition.recovery_projection_deferred) transition.visual_offset else null,
    );
}

fn expectedReplayBytesForRangeForTest(
    alloc: Allocator,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    cols: u16,
    start_row: u32,
    end_row: u32,
) ![]u8 {
    const start_byte = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(prepared, cols, start_row) orelse return error.TestUnexpectedResult;
    const end_byte = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(prepared, cols, end_row) orelse return error.TestUnexpectedResult;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (prepared.bytes[start_byte..end_byte]) |b| {
        if (b == '\n') {
            try out.appendSlice(alloc, "\r\n");
        } else {
            try out.append(alloc, b);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn stripCrForTest(alloc: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (bytes) |b| {
        if (b != '\r') try out.append(alloc, b);
    }
    return out.toOwnedSlice(alloc);
}

test "pending card shrink on geometry rebase replays displaced rows without rewinding live tail" {
    const alloc = std.testing.allocator;
    const flow = try buildNumberedFlowForTest(alloc, 16, false);
    defer alloc.free(flow);

    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 16, 10),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var init_sel = testSelectionInArea(6, 1, 10);
    init_sel.line_count = 16;
    init_sel.last_visible_row = 10;
    try installStableAnchorForTest(&runtime, alloc, flow, init_sel, 6, 10, 7, 1);
    runtime.transcript_commit_state.stable.history_visual_offset = 6;
    runtime.transcript_commit_state.stable.total_visual_rows = 16;
    runtime.transcript_commit_state.stable.normal_buffer_recovery_pending = true;
    runtime.transcript_commit_state.stable.history_catchup_pending = false;

    var source = try testSource(alloc, flow, 40);
    defer source.deinit(alloc);
    const canonical_area = render_engine.frame_layout.FrameRect{ .top = 1, .bottom = 7 };
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, canonical_area, true);
    defer prepared.deinit(alloc);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, true, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expect(facts.geometry_rebase);
    try std.testing.expectEqual(@as(u32, 9), facts.target_visual_offset);
    try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);

    const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, facts.planned_rows);
    var pl = try makePlanAndLayoutForTest(&runtime, prepared.selection, true);
    const resolved = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
        alloc,
        &source,
        &prepared,
        pl.layout,
        canonical_area,
        scroll_plan,
        facts,
        true,
    );
    try std.testing.expectEqual(@as(u32, 6), resolved.target.history_visual_offset);
    try std.testing.expectEqual(@as(usize, 9), resolved.selection().start_line);
    try std.testing.expect(resolved.cursorCol() != 1);
    try std.testing.expect(!resolved.target.normal_buffer_recovery_pending);
    try std.testing.expect(resolved.target.history_catchup_pending);

    pl.plan.viewport = resolved.selection();
    if (pl.plan.cursor_target) |*cursor| {
        cursor.row = resolved.cursorRow();
        cursor.col = resolved.cursorCol();
    }
    var transition = try runtime.sealTranscriptTransition(alloc, &source, &prepared, &pl.plan, resolved);
    defer transition.deinit(alloc);
    try std.testing.expect(transition.document_append.isEmpty());
    try std.testing.expect(transition.history_settle_pending);
    try std.testing.expect(!transition.normal_buffer_recovery_pending);
    try commitFullTransitionForTest(&runtime, alloc, &transition);

    // Frame 2 (catch-up frame after committing Frame 1) replays exact rows 6..8 into scrollback.
    var source2 = try testSource(alloc, flow, 40);
    defer source2.deinit(alloc);
    var prepared2 = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source2, canonical_area, false);
    defer prepared2.deinit(alloc);
    const facts2 = runtime.planTranscriptScrollForFrame(&prepared2, false, false);
    try std.testing.expectEqual(@as(u32, 3), facts2.semantic_rows);
    try std.testing.expect(facts2.history_behind_live_view);
    const scroll2 = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, facts2.planned_rows);
    var pl2 = try makePlanAndLayoutForTest(&runtime, prepared2.selection, false);
    const resolved2 = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
        alloc,
        &source2,
        &prepared2,
        pl2.layout,
        canonical_area,
        scroll2,
        facts2,
        false,
    );
    try std.testing.expectEqual(@as(u32, 9), resolved2.target.history_visual_offset);
    try std.testing.expect(!resolved2.target.history_catchup_pending);
    try std.testing.expectEqual(@as(usize, 9), resolved2.selection().start_line);
    pl2.plan.viewport = resolved2.selection();
    if (pl2.plan.cursor_target) |*cursor| {
        cursor.row = resolved2.cursorRow();
        cursor.col = resolved2.cursorCol();
    }
    var transition2 = try runtime.sealTranscriptTransition(alloc, &source2, &prepared2, &pl2.plan, resolved2);
    defer transition2.deinit(alloc);
    try std.testing.expect(!transition2.document_append.isEmpty());
    try std.testing.expectEqualStrings("row-06\r\nrow-07\r\nrow-08\r\n", transition2.document_append.bytes);
    try std.testing.expectEqual(render_engine.frame_scroll_plan.FrameDocumentAppendClear{ .rows = 3 }, transition2.document_append.clear);

    // Control: footer_reservation_changed=true, replay_displaced_footer_history=false,
    // and target_offset <= anchor.visual_offset leaves semantic_rows=0 and preserves
    // stagePreparedHistoryProjection when recovery is pending.
    {
        const long_flow = try buildNumberedFlowForTest(alloc, 80, false);
        defer alloc.free(long_flow);
        var ctrl = TranscriptRuntime{
            .layout = transcriptTestLayout(40, 22, 16),
            .owned_top_row = 1,
        };
        defer ctrl.deinit(alloc);
        var ctrl_sel = testSelectionInArea(62, 1, 16);
        ctrl_sel.line_count = 80;
        ctrl_sel.last_visible_row = 16;
        try installStableAnchorForTest(&ctrl, alloc, long_flow, ctrl_sel, 64, 16, 7, 1);
        ctrl.transcript_commit_state.stable.history_visual_offset = 62;
        ctrl.transcript_commit_state.stable.total_visual_rows = 80;
        ctrl.transcript_commit_state.stable.normal_buffer_recovery_pending = true;
        ctrl.transcript_commit_state.stable.history_catchup_pending = false;

        var ctrl_source = try testSource(alloc, long_flow, 40);
        defer ctrl_source.deinit(alloc);
        const ctrl_area = render_engine.frame_layout.FrameRect{ .top = 1, .bottom = 16 };
        var ctrl_metrics: Metrics = .{};
        var ctrl_prepared = try ctrl.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &ctrl_metrics, &ctrl_source, ctrl_area, true);
        defer ctrl_prepared.deinit(alloc);
        const ctrl_facts = ctrl.planTranscriptScrollForFrame(&ctrl_prepared, true, false);
        try std.testing.expectEqual(@as(u32, 64), ctrl_facts.target_visual_offset);
        try std.testing.expectEqual(@as(u32, 0), ctrl_facts.semantic_rows);

        const ctrl_scroll = render_engine.frame_scroll_plan.merge(ctrl.layout.rows, 1, 0, ctrl_facts.planned_rows);
        const ctrl_pl = try makePlanAndLayoutForTest(&ctrl, ctrl_prepared.selection, true);
        const ctrl_resolved = try ctrl.resolveTranscriptTransitionTargetForFrameInArea(
            alloc,
            &ctrl_source,
            &ctrl_prepared,
            ctrl_pl.layout,
            ctrl_area,
            ctrl_scroll,
            ctrl_facts,
            true,
        );
        try std.testing.expectEqual(@as(usize, 62), ctrl_resolved.selection().start_line);
        try std.testing.expect(ctrl_resolved.target.normal_buffer_recovery_pending);
    }
}

test "pending card shrink larger than canonical area with stale shadow keeps live tail" {
    const alloc = std.testing.allocator;
    const prefix = try buildNumberedFlowForTest(alloc, 24, true);
    defer alloc.free(prefix);
    const stale_flow = try std.mem.concat(alloc, u8, &.{ prefix, "● Running cmd" });
    defer alloc.free(stale_flow);
    const rewritten_flow = try std.mem.concat(alloc, u8, &.{ prefix, "● Still running cmd" });
    defer alloc.free(rewritten_flow);

    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 25, 19),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var init_sel = testSelectionInArea(6, 1, 19);
    init_sel.line_count = 25;
    init_sel.last_visible_row = 19;
    try installStableAnchorForTest(&runtime, alloc, stale_flow, init_sel, 6, 19, 14, 1);
    {
        const anchor = &runtime.transcript_commit_state.stable;
        anchor.history_visual_offset = 6;
        anchor.total_visual_rows = 25;
        try std.testing.expect(anchor.flow_owner == .owned);
        if (anchor.flow.len > 0) alloc.free(anchor.flow);
        anchor.flow = try alloc.dupe(u8, rewritten_flow);
        anchor.flow_prefix = .{};
        anchor.flow_owner = .owned;
        // Leave shadow_vt painted with stale_flow so stableViewShown == false.
        anchor.normal_buffer_recovery_pending = true;
        anchor.history_catchup_pending = false;
    }

    var source = try testSource(alloc, rewritten_flow, 40);
    defer source.deinit(alloc);
    const canonical_area = render_engine.frame_layout.FrameRect{ .top = 1, .bottom = 7 };
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, canonical_area, true);
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 18), prepared.selection.start_line);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, true, false);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expect(facts.geometry_rebase);
    try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);

    const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, facts.planned_rows);
    var pl = try makePlanAndLayoutForTest(&runtime, prepared.selection, true);
    const resolved = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
        alloc,
        &source,
        &prepared,
        pl.layout,
        canonical_area,
        scroll_plan,
        facts,
        true,
    );
    try std.testing.expectEqual(@as(usize, 18), resolved.selection().start_line);
    try std.testing.expectEqual(@as(u32, 6), resolved.target.history_visual_offset);
    try std.testing.expect(!resolved.target.normal_buffer_recovery_pending);
    try std.testing.expect(resolved.target.history_catchup_pending);

    const expected = try expectedReplayBytesForRangeForTest(alloc, &prepared, 40, 6, 18);
    defer alloc.free(expected);
    pl.plan.viewport = resolved.selection();
    if (pl.plan.cursor_target) |*cursor| {
        cursor.row = resolved.cursorRow();
        cursor.col = resolved.cursorCol();
    }
    var transition = try runtime.sealTranscriptTransition(alloc, &source, &prepared, &pl.plan, resolved);
    defer transition.deinit(alloc);
    try std.testing.expect(transition.history_settle_pending);
    try commitFullTransitionForTest(&runtime, alloc, &transition);

    // Follow-up catch-up frame(s) replay rows 6..17 cleanly via writes_behind_live_view without rewinding start_line.
    var replayed: std.ArrayList(u8) = .empty;
    defer replayed.deinit(alloc);
    for (0..16) |_| {
        if (!runtime.transcript_commit_state.stable.history_catchup_pending) break;
        var s2 = try testSource(alloc, rewritten_flow, 40);
        defer s2.deinit(alloc);
        var p2 = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &s2, canonical_area, false);
        defer p2.deinit(alloc);
        const f2 = runtime.planTranscriptScrollForFrame(&p2, false, false);
        try std.testing.expect(f2.semantic_rows > 0);
        try std.testing.expect(f2.history_behind_live_view);
        const sp2 = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, f2.planned_rows);
        var pl2 = try makePlanAndLayoutForTest(&runtime, p2.selection, false);
        const r2 = try runtime.resolveTranscriptTransitionTargetForFrameInArea(alloc, &s2, &p2, pl2.layout, canonical_area, sp2, f2, false);
        try std.testing.expectEqual(@as(usize, 18), r2.selection().start_line);
        pl2.plan.viewport = r2.selection();
        if (pl2.plan.cursor_target) |*cursor| {
            cursor.row = r2.cursorRow();
            cursor.col = r2.cursorCol();
        }
        var t2 = try runtime.sealTranscriptTransition(alloc, &s2, &p2, &pl2.plan, r2);
        defer t2.deinit(alloc);
        try replayed.appendSlice(alloc, t2.document_append.bytes);
        try commitFullTransitionForTest(&runtime, alloc, &t2);
    }
    try std.testing.expect(!runtime.transcript_commit_state.stable.history_catchup_pending);
    try std.testing.expectEqual(@as(u32, 18), runtime.transcript_commit_state.stable.history_visual_offset);
    try std.testing.expectEqualStrings(expected, replayed.items);
}

test "geometry rebase clearing stale recovery never advances history over empty document append" {
    const alloc = std.testing.allocator;
    const flow = try buildNumberedFlowForTest(alloc, 16, false);
    defer alloc.free(flow);

    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 16, 10),
        .owned_top_row = 1,
        .history_slice_bytes = 8, // owed_slice_end = 7 < 9
    };
    defer runtime.deinit(alloc);
    var init_sel = testSelectionInArea(6, 1, 10);
    init_sel.line_count = 16;
    init_sel.last_visible_row = 10;
    try installStableAnchorForTest(&runtime, alloc, flow, init_sel, 6, 10, 7, 1);
    runtime.transcript_commit_state.stable.history_visual_offset = 6;
    runtime.transcript_commit_state.stable.total_visual_rows = 16;
    runtime.transcript_commit_state.stable.normal_buffer_recovery_pending = true;
    // Mismatch layout_id so compatibleCommittedHistoryReplayRange returns null (empty document_append).
    runtime.transcript_commit_state.stable.layout_id = runtime.committed_frame_layout.layout_id ^ 0xdead_beef;

    var source = try testSource(alloc, flow, 40);
    defer source.deinit(alloc);
    const canonical_area = render_engine.frame_layout.FrameRect{ .top = 1, .bottom = 7 };
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, canonical_area, true);
    defer prepared.deinit(alloc);

    const facts = runtime.planTranscriptScrollForFrame(&prepared, true, true);
    try std.testing.expect(facts.geometry_rebase);
    try std.testing.expectEqual(@as(u32, 1), facts.semantic_rows);

    const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, facts.planned_rows);
    var pl = try makePlanAndLayoutForTest(&runtime, prepared.selection, true);
    const resolved = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
        alloc,
        &source,
        &prepared,
        pl.layout,
        canonical_area,
        scroll_plan,
        facts,
        true,
    );
    try std.testing.expectEqual(@as(u32, 7), resolved.target.history_visual_offset);
    try std.testing.expectEqual(@as(usize, 9), resolved.selection().start_line);
    try std.testing.expect(!resolved.target.normal_buffer_recovery_pending);

    pl.plan.viewport = resolved.selection();
    if (pl.plan.cursor_target) |*cursor| {
        cursor.row = resolved.cursorRow();
        cursor.col = resolved.cursorCol();
    }
    var transition = try runtime.sealTranscriptTransition(alloc, &source, &prepared, &pl.plan, resolved);
    defer transition.deinit(alloc);
    try std.testing.expect(transition.document_append.isEmpty());
    try std.testing.expectEqual(@as(u32, 6), transition.history_visual_offset);
    try std.testing.expect(transition.normal_buffer_recovery_pending);
}

test "pending card shrink with capped or mutable history clears stale recovery without clipping tail" {
    const alloc = std.testing.allocator;
    const flow = try buildNumberedFlowForTest(alloc, 16, false);
    defer alloc.free(flow);
    const canonical_area = render_engine.frame_layout.FrameRect{ .top = 1, .bottom = 7 };

    // (a) history_slice_bytes capping owed_slice_end < target_offset.
    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(40, 16, 10),
            .owned_top_row = 1,
            .history_slice_bytes = 8, // fits "row-06\n" (7 bytes) only -> owed_slice_end = 7 < 9
        };
        defer runtime.deinit(alloc);
        var init_sel = testSelectionInArea(6, 1, 10);
        init_sel.line_count = 16;
        init_sel.last_visible_row = 10;
        try installStableAnchorForTest(&runtime, alloc, flow, init_sel, 6, 10, 7, 1);
        runtime.transcript_commit_state.stable.history_visual_offset = 6;
        runtime.transcript_commit_state.stable.total_visual_rows = 16;
        runtime.transcript_commit_state.stable.normal_buffer_recovery_pending = true;

        var source = try testSource(alloc, flow, 40);
        defer source.deinit(alloc);
        var metrics: Metrics = .{};
        var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, canonical_area, true);
        defer prepared.deinit(alloc);
        const facts = runtime.planTranscriptScrollForFrame(&prepared, true, true);
        try std.testing.expectEqual(@as(u32, 1), facts.semantic_rows);

        const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, facts.planned_rows);
        var pl = try makePlanAndLayoutForTest(&runtime, prepared.selection, true);
        const resolved = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
            alloc,
            &source,
            &prepared,
            pl.layout,
            canonical_area,
            scroll_plan,
            facts,
            true,
        );
        try std.testing.expectEqual(@as(u32, 7), resolved.target.history_visual_offset);
        try std.testing.expectEqual(@as(usize, 9), resolved.selection().start_line);
        try std.testing.expect(!resolved.target.normal_buffer_recovery_pending);
        try std.testing.expect(resolved.target.history_catchup_pending);

        pl.plan.viewport = resolved.selection();
        if (pl.plan.cursor_target) |*cursor| {
            cursor.row = resolved.cursorRow();
            cursor.col = resolved.cursorCol();
        }
        var transition = try runtime.sealTranscriptTransition(alloc, &source, &prepared, &pl.plan, resolved);
        defer transition.deinit(alloc);
        try std.testing.expect(!transition.document_append.isEmpty());
        try std.testing.expectEqual(@as(u32, 7), transition.history_visual_offset);
        try std.testing.expect(!transition.normal_buffer_recovery_pending);
        try std.testing.expectEqualStrings("row-06\r\n", transition.document_append.bytes);
        try commitFullTransitionForTest(&runtime, alloc, &transition);

        // Next compatible frame after lifting the cap flushes rows 7..8 cleanly.
        runtime.history_slice_bytes = null;
        var source2 = try testSource(alloc, flow, 40);
        defer source2.deinit(alloc);
        var prepared2 = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source2, canonical_area, false);
        defer prepared2.deinit(alloc);
        const facts2 = runtime.planTranscriptScrollForFrame(&prepared2, false, false);
        try std.testing.expectEqual(@as(u32, 2), facts2.semantic_rows);
        const scroll2 = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, facts2.planned_rows);
        var pl2 = try makePlanAndLayoutForTest(&runtime, prepared2.selection, false);
        const resolved2 = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
            alloc,
            &source2,
            &prepared2,
            pl2.layout,
            canonical_area,
            scroll2,
            facts2,
            false,
        );
        try std.testing.expectEqual(@as(u32, 9), resolved2.target.history_visual_offset);
        try std.testing.expect(!resolved2.target.history_catchup_pending);
        pl2.plan.viewport = resolved2.selection();
        if (pl2.plan.cursor_target) |*cursor| {
            cursor.row = resolved2.cursorRow();
            cursor.col = resolved2.cursorCol();
        }
        var transition2 = try runtime.sealTranscriptTransition(alloc, &source2, &prepared2, &pl2.plan, resolved2);
        defer transition2.deinit(alloc);
        try std.testing.expectEqualStrings("row-07\r\nrow-08\r\n", transition2.document_append.bytes);
    }

    // (b) Open mutable tool row holding finalityReleasableOffset at 6.
    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(80, 16, 10),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "intro-00\nintro-01\nintro-02\nintro-03\nintro-04\n", .unknown_raw);
        const pin_id = try transcript_store.appendPinnedToolStatusAtomic(
            &runtime,
            alloc,
            "● Running sleep 30\n",
        );
        _ = try runtime.appendRawTranscriptEntryClassified(
            alloc,
            "after-00\nafter-01\nafter-02\nafter-03\nafter-04\nafter-05\nafter-06\nafter-07",
            .unknown_raw,
        );
        // Build source with a real open tool lifecycle row and verify finality floor holds.
        var source = try runtime.prepareTranscriptSource(alloc, null);
        defer source.deinit(alloc);
        var metrics: Metrics = .{};
        var base_prep = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, .{ .top = 1, .bottom = 10 }, false);
        defer base_prep.deinit(alloc);
        const total_rows = base_prep.sourceTotalVisualRows();
        const floor_byte = runtime.notebook.transcript_release.finality_floor_at_or_after(
            base_prep.finality_candidates,
            runtime.finalizedToolTurnWatermark(),
            null,
            0,
        ) orelse {
            std.debug.print("expected open tool finality floor (total_rows={d}, tool_floors={d}, pin={?d})\n", .{
                total_rows,
                source.finality.tool_turn_floors.len,
                source.finality.mutation_pin_start,
            });
            return error.TestUnexpectedResult;
        };
        const pin_rows = transcript_painter.visualRowsBeforeFlowOffset(&base_prep, floor_byte);
        const init_offset = total_rows -| 10;
        errdefer std.debug.print("open tool subcase: total_rows={d} pin_rows={d} init_offset={d}\n", .{ total_rows, pin_rows, init_offset });
        try std.testing.expectEqual(@as(u32, 16), total_rows);
        try std.testing.expectEqual(@as(u32, 6), pin_rows);
        try std.testing.expectEqual(@as(u32, 6), init_offset);
        try installStableAnchorForTest(&runtime, alloc, source.bytes, base_prep.selection, 6, base_prep.cursor.cursor_row, base_prep.cursor.cursor_col, 1);
        runtime.transcript_commit_state.stable.history_visual_offset = 6;
        runtime.transcript_commit_state.stable.total_visual_rows = 16;
        runtime.transcript_commit_state.stable.normal_buffer_recovery_pending = true;

        var shrunk = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, canonical_area, true);
        defer shrunk.deinit(alloc);
        const facts = runtime.planTranscriptScrollForFrame(&shrunk, true, false);
        try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
        try std.testing.expect(facts.finality_hold);
        const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, facts.planned_rows);
        var pl = try makePlanAndLayoutForTest(&runtime, shrunk.selection, true);
        const resolved = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
            alloc,
            &source,
            &shrunk,
            pl.layout,
            canonical_area,
            scroll_plan,
            facts,
            true,
        );
        try std.testing.expectEqual(@as(u32, 6), resolved.target.history_visual_offset);
        try std.testing.expectEqual(@as(usize, 9), resolved.selection().start_line);
        try std.testing.expect(!resolved.target.normal_buffer_recovery_pending);
        try std.testing.expect(resolved.target.history_catchup_pending);

        pl.plan.viewport = resolved.selection();
        if (pl.plan.cursor_target) |*cursor| {
            cursor.row = resolved.cursorRow();
            cursor.col = resolved.cursorCol();
        }
        var transition = try runtime.sealTranscriptTransition(alloc, &source, &shrunk, &pl.plan, resolved);
        defer transition.deinit(alloc);
        try std.testing.expect(transition.document_append.isEmpty());
        try commitFullTransitionForTest(&runtime, alloc, &transition);

        // Release the pinned tool row and confirm owed rows 6..8 flush cleanly on the next compatible frame.
        try std.testing.expect(!transition.history_settle_pending);
        try std.testing.expect(try transcript_store.releasePinnedLineAtomic(&runtime, alloc, pin_id));
        var tool_rel_source = try runtime.prepareTranscriptSource(alloc, null);
        defer tool_rel_source.deinit(alloc);
        var tool_rel_prep = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &tool_rel_source, canonical_area, false);
        defer tool_rel_prep.deinit(alloc);
        const tool_rel_facts = runtime.planTranscriptScrollForFrame(&tool_rel_prep, false, false);
        try std.testing.expectEqual(@as(u32, 3), tool_rel_facts.semantic_rows);
        const tool_rel_scroll = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, tool_rel_facts.planned_rows);
        var tool_rel_pl = try makePlanAndLayoutForTest(&runtime, tool_rel_prep.selection, false);
        const tool_rel_resolved = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
            alloc,
            &tool_rel_source,
            &tool_rel_prep,
            tool_rel_pl.layout,
            canonical_area,
            tool_rel_scroll,
            tool_rel_facts,
            false,
        );
        try std.testing.expectEqual(@as(u32, 9), tool_rel_resolved.target.history_visual_offset);
        try std.testing.expect(!tool_rel_resolved.target.history_catchup_pending);
        tool_rel_pl.plan.viewport = tool_rel_resolved.selection();
        if (tool_rel_pl.plan.cursor_target) |*cursor| {
            cursor.row = tool_rel_resolved.cursorRow();
            cursor.col = tool_rel_resolved.cursorCol();
        }
        var tool_rel_transition = try runtime.sealTranscriptTransition(alloc, &tool_rel_source, &tool_rel_prep, &tool_rel_pl.plan, tool_rel_resolved);
        defer tool_rel_transition.deinit(alloc);
        const expected_tool_rows = try expectedReplayBytesForRangeForTest(alloc, &tool_rel_prep, 80, 6, 9);
        defer alloc.free(expected_tool_rows);
        try std.testing.expectEqualStrings(expected_tool_rows, tool_rel_transition.document_append.bytes);
    }
}

test "pending card geometry rebase fuzz preserves live tail and scrollback" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5a17_b001);
    const rng = prng.random();
    const fixed_widths = [_]u16{ 27, 40, 98, 160 };
    const slice_caps = [_]?usize{ null, 1, 8, 24, 128 };
    const rewrite_tails = [_][]const u8{
        "● Still running sleep 30",
        "● Ran echo consolidated",
        "● Interrupted · Cancelled by user",
    };

    for (0..200) |trial| {
        const cols: u16 = if (trial < fixed_widths.len) fixed_widths[trial] else rng.intRangeAtMost(u16, 27, 160);
        const total_lines: usize = rng.intRangeAtMost(usize, 1, 30);
        const trailing_nl = rng.boolean();
        const term_rows: u16 = rng.intRangeAtMost(u16, 10, 28);
        const band_bottom: u16 = rng.intRangeAtMost(u16, 4, term_rows - 4);
        const anchor_bottom: u16 = rng.intRangeAtMost(u16, 1, band_bottom);

        var flow_buf: std.ArrayList(u8) = .empty;
        defer flow_buf.deinit(alloc);
        for (0..total_lines) |i| {
            var line_buf: [64]u8 = undefined;
            const text = if (i % 7 == 0)
                try std.mem.print(&line_buf, "t{d}-L{d:0>2}-wrap-content-0123456789-abcdef", .{ trial, i })
            else
                try std.mem.print(&line_buf, "t{d}-L{d:0>2}", .{ trial, i });
            try flow_buf.appendSlice(alloc, text);
            if (i + 1 < total_lines or trailing_nl) try flow_buf.append(alloc, '\n');
        }

        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(cols, term_rows, band_bottom),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);

        var init_source = try testSource(alloc, flow_buf.items, cols);
        defer init_source.deinit(alloc);
        var metrics: Metrics = .{};
        var init_prep = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &init_source, .{ .top = 1, .bottom = anchor_bottom }, false);
        defer init_prep.deinit(alloc);
        const init_total = init_prep.sourceTotalVisualRows();
        const init_visual = preparedVisualOffsetForTest(&init_prep);
        try installStableAnchorForTest(&runtime, alloc, flow_buf.items, init_prep.selection, init_visual, init_prep.cursor.cursor_row, init_prep.cursor.cursor_col, 1);
        runtime.transcript_commit_state.stable.total_visual_rows = init_total;
        // Exercise both history == visual and history < visual anchors.
        const init_history: u32 = if (init_visual > 0 and rng.uintLessThan(u8, 3) == 0)
            rng.intRangeAtMost(u32, 0, init_visual - 1)
        else
            init_visual;
        runtime.transcript_commit_state.stable.history_visual_offset = init_history;
        // Real geometry_rebase / finality_hold anchors set history_catchup_pending when history < visual.
        runtime.transcript_commit_state.stable.history_catchup_pending = init_history < init_visual;
        const init_layout_plan = testPaintPlan(&runtime, init_prep.selection);
        runtime.committed_frame_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(init_layout_plan);
        runtime.transcript_commit_state.stable.layout_id = runtime.committed_frame_layout.layout_id;

        var prev_history = init_history;
        var prev_bottom: u16 = anchor_bottom;
        var prev_visual_byte: usize = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(&init_prep, cols, init_visual) orelse 0;
        var replayed_history: std.ArrayList(u8) = .empty;
        defer replayed_history.deinit(alloc);

        const steps: usize = 6;
        for (0..steps) |step| {
            // Optional in-place rewrite (strictly within the live tail, never in scrollback) or append.
            const want_rewrite = rng.uintLessThan(u8, 5) == 0 and total_lines >= 2;
            var did_rewrite = false;
            if (want_rewrite) {
                const suffix = rewrite_tails[rng.uintLessThan(usize, rewrite_tails.len)];
                if (std.mem.findScalarLast(u8, flow_buf.items, '\n')) |nl| {
                    if (nl + 1 < flow_buf.items.len and nl + 1 >= prev_visual_byte and !std.mem.eql(u8, flow_buf.items[nl + 1 ..], suffix)) {
                        flow_buf.shrinkRetainingCapacity(nl + 1);
                        try flow_buf.appendSlice(alloc, suffix);
                        did_rewrite = true;
                    }
                }
            }
            if (!did_rewrite and rng.uintLessThan(u8, 4) == 0) {
                if (flow_buf.items.len > 0 and flow_buf.items[flow_buf.items.len - 1] != '\n') {
                    try flow_buf.append(alloc, '\n');
                }
                var add_buf: [32]u8 = undefined;
                try flow_buf.appendSlice(alloc, try std.mem.print(&add_buf, "add-{d}", .{step}));
                if (rng.boolean()) try flow_buf.append(alloc, '\n');
            }

            if (rng.boolean()) runtime.transcript_commit_state.stable.normal_buffer_recovery_pending = true;
            const cur_anchor = runtime.transcript_commit_state.stable;

            runtime.history_slice_bytes = slice_caps[rng.uintLessThan(usize, slice_caps.len)];
            const next_bottom: u16 = rng.intRangeAtMost(u16, 1, band_bottom);
            const next_area = render_engine.frame_layout.FrameRect{ .top = 1, .bottom = next_bottom };
            const footer_changed = next_bottom != prev_bottom or rng.uintLessThan(u8, 3) == 0;
            // Matches SurfaceFooterMeasurement.replaysDisplacedTranscriptHistory (measured_rows > committed_rows).
            const replay_displaced = footer_changed and next_bottom < prev_bottom and rng.uintLessThan(u8, 4) == 0;

            var source = try testSource(alloc, flow_buf.items, cols);
            defer source.deinit(alloc);
            var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, next_area, footer_changed);
            defer prepared.deinit(alloc);

            const target_total = prepared.sourceTotalVisualRows();
            const target_offset = preparedVisualOffsetForTest(&prepared);
            var pin_row: ?u32 = null;
            if (target_total > cur_anchor.history_visual_offset and rng.uintLessThan(u8, 3) == 0) {
                const pr = rng.intRangeAtMost(u32, cur_anchor.history_visual_offset, target_total - 1);
                if (transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(&prepared, cols, pr)) |byte_off| {
                    source.finality.mutation_pin_start = byte_off;
                    prepared.deinit(alloc);
                    prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(alloc, &metrics, &source, next_area, footer_changed);
                    pin_row = transcript_painter.visualRowsBeforeFlowOffset(&prepared, byte_off);
                }
            }

            const facts = runtime.planTranscriptScrollForFrame(&prepared, footer_changed, replay_displaced);
            const source_visual_growth = facts.source_compatible and
                flow_buf.items.len > cur_anchor.flow.len and
                target_total > cur_anchor.total_visual_rows;
            const committed_proj = if (cur_anchor.normal_buffer_recovery_pending)
                cur_anchor.history_visual_offset
            else
                cur_anchor.visual_offset;
            const history_behind = committed_proj > cur_anchor.history_visual_offset;
            const releasable: u32 = if (pin_row) |pr| @min(target_offset, pr) else target_offset;

            errdefer std.debug.print(
                "fuzz trial={d} step={d} cols={d} anchor=({d},{d}) proj={d} target={d} total={d} src_off={d} sem={d} sem_prog={d} planned={d} compat={} geom={} replay={} growth={} catchup={} rec={}\n",
                .{ trial, step, cols, cur_anchor.history_visual_offset, cur_anchor.visual_offset, committed_proj, target_offset, target_total, facts.source_visual_offset, facts.semantic_rows, facts.semantic_progress_rows, facts.planned_rows, facts.source_compatible, facts.geometry_rebase, replay_displaced, source_visual_growth, cur_anchor.history_catchup_pending, cur_anchor.normal_buffer_recovery_pending },
            );

            if (facts.recovery_tracks_semantic_progress) {
                try std.testing.expect(facts.source_visual_offset + facts.semantic_progress_rows <= target_total);
            }
            if (facts.geometry_rebase and !replay_displaced and !source_visual_growth) {
                try std.testing.expect(cur_anchor.history_visual_offset +| facts.semantic_rows <= @max(cur_anchor.history_visual_offset, releasable));
                if (!(history_behind and cur_anchor.history_catchup_pending)) {
                    try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
                }
            }

            // Snapshot prepared selection before resolve, since staging mutates `prepared.selection` in place.
            const initial_start = prepared.selection.start_line;
            const initial_skip = prepared.selection.partial_skip_rows;
            const destructive = footer_changed or did_rewrite;
            var pl = try makePlanAndLayoutForTest(&runtime, prepared.selection, destructive);
            const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, 1, 0, facts.planned_rows);
            const resolved = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
                alloc,
                &source,
                &prepared,
                pl.layout,
                next_area,
                scroll_plan,
                facts,
                destructive,
            );

            if (resolved.target.body_disposition == .paint and
                facts.geometry_rebase and
                cur_anchor.history_visual_offset >= cur_anchor.visual_offset and
                target_offset > cur_anchor.visual_offset and
                resolved.accepted.semantic_progress_rows == facts.semantic_progress_rows)
            {
                try std.testing.expectEqual(initial_start, resolved.selection().start_line);
                try std.testing.expectEqual(initial_skip, resolved.selection().partial_skip_rows);
            }

            pl.plan.viewport = resolved.selection();
            if (pl.plan.cursor_target) |*cursor| {
                cursor.row = resolved.cursorRow();
                cursor.col = resolved.cursorCol();
            }
            var transition = try runtime.sealTranscriptTransition(alloc, &source, &prepared, &pl.plan, resolved);
            defer transition.deinit(alloc);

            const next_history = transition.history_visual_offset;
            try std.testing.expect(next_history >= prev_history);
            if (next_history > prev_history) {
                try std.testing.expect(pl.plan.reset_terminal or !transition.document_append.isEmpty());
                const start_b = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(&prepared, cols, prev_history) orelse return error.TestUnexpectedResult;
                const end_b = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(&prepared, cols, next_history) orelse return error.TestUnexpectedResult;
                const expected_raw = prepared.bytes[start_b..end_b];
                switch (transition.document_append.clear) {
                    .rows => |rows_cleared| {
                        try std.testing.expectEqual(next_history - prev_history, @as(u32, rows_cleared));
                        const actual_raw = try stripCrForTest(alloc, transition.document_append.bytes);
                        defer alloc.free(actual_raw);
                        try std.testing.expectEqualStrings(expected_raw, actual_raw);
                        try replayed_history.appendSlice(alloc, actual_raw);
                    },
                    .remainder => {
                        // Plain inline append scrolls already-visible top rows into scrollback.
                        try std.testing.expect(end_b <= cur_anchor.flow.len);
                        try std.testing.expectEqualStrings(expected_raw, cur_anchor.flow[start_b..end_b]);
                        try replayed_history.appendSlice(alloc, expected_raw);
                    },
                }
            }
            prev_history = next_history;
            prev_bottom = next_bottom;
            prev_visual_byte = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(&prepared, cols, resolved.target.visual_offset) orelse prepared.bytes.len;
            if (prev_history > init_history) {
                const init_b = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(&prepared, cols, init_history) orelse return error.TestUnexpectedResult;
                const end_b = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(&prepared, cols, prev_history) orelse return error.TestUnexpectedResult;
                try std.testing.expectEqualStrings(prepared.bytes[init_b..end_b], replayed_history.items);
            }
            try commitFullTransitionForTest(&runtime, alloc, &transition);
            switch (runtime.transcript_commit_state) {
                .stable => {},
                .recovering => |receipt| {
                    // Only expected when the viewport scroll budget capped acceptance below semantic_rows.
                    try std.testing.expect(facts.planned_rows < facts.semantic_rows);
                    try std.testing.expect(receipt.accepted_history_visual_offset >= prev_history);
                    break;
                },
                .invalid => return error.TestUnexpectedResult,
            }
        }
    }
}

fn buildNumberedLinesFlowForTest(alloc: Allocator, count: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (0..count) |index| {
        try out.writer.print("row {d:0>3}\n", .{index});
    }
    return out.toOwnedSlice();
}

test "shrink overshoot after finished turn restores full pane on reset and keeps last row on light resize" {
    const alloc = std.testing.allocator;
    const flow = try buildNumberedLinesFlowForTest(alloc, 37);
    defer alloc.free(flow);

    // Settled reset (terminal_reset_pending = true) from a .stable anchor
    // returns the full natural 8-row pane (start_line 29, 0 unused rows)
    // instead of 37/37 blank.
    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(80, 40, 36),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(
            &runtime,
            alloc,
            flow,
            testSelectionInArea(0, 1, 36),
            0,
            36,
            1,
            900,
        );
        runtime.layout = transcriptTestLayout(24, 12, 8);
        runtime.terminal_reset_pending = true;
        runtime.resize_history_row_delta = 80;
        var source = try testSource(alloc, flow, 24);
        defer source.deinit(alloc);
        source.tail_kind = .turn_summary;
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 29), prepared.selection.start_line);
        try std.testing.expectEqual(@as(u16, 8), prepared.selection.last_visible_row);
    }

    // Light resize (terminal_reset_pending = false) clamps overshoot to 36
    // so the final visual row stays visible without duplicating scrollback.
    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(24, 12, 8),
            .owned_top_row = 1,
            .terminal_reset_pending = false,
            .resize_history_row_delta = 80,
        };
        defer runtime.deinit(alloc);
        var source = try testSource(alloc, flow, 24);
        defer source.deinit(alloc);
        source.tail_kind = .turn_summary;
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 36), prepared.selection.start_line);
        try std.testing.expectEqual(@as(u16, 1), prepared.selection.last_visible_row);
    }

    // Zero-delta restore whose stored origin sits at total_visual_rows rebases
    // to the full natural pane instead of landing on 37/37 blank.
    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(40, 12, 8),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try installStableAnchorWithOriginForTest(
            &runtime,
            alloc,
            flow,
            testSelectionInArea(0, 1, 8),
            0,
            8,
            1,
            901,
            .{ .source_cols = 80, .source_visual_offset = 37 },
        );
        runtime.layout = transcriptTestLayout(80, 12, 8);
        runtime.resize_history_row_delta = 0;
        var source = try testSource(alloc, flow, 80);
        defer source.deinit(alloc);
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 29), prepared.selection.start_line);
        try std.testing.expectEqual(@as(u16, 8), prepared.selection.last_visible_row);
        try std.testing.expect(prepared.measured_history_origin_consumed);
    }

    // Pinned welcome split stays intact when a pending reset overshoots
    // because returning null bypasses applyResizeHistoryOffset.
    {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(80, 40, 36),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try installStableAnchorForTest(
            &runtime,
            alloc,
            flow,
            testSelectionInArea(0, 1, 36),
            0,
            36,
            1,
            906,
        );
        runtime.layout = transcriptTestLayout(24, 12, 8);
        runtime.terminal_reset_pending = true;
        runtime.resize_history_row_delta = 80;
        var source = try testSource(alloc, flow, 24);
        defer source.deinit(alloc);
        source.welcome_cut_line = 2;
        var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
        defer prepared.deinit(alloc);
        try std.testing.expect(prepared.selection.split_active);
        try std.testing.expectEqual(@as(usize, 2), prepared.selection.split_prefix_lines);
        try std.testing.expectEqual(@as(usize, 31), prepared.selection.split_suffix_start_line);
    }
}

test "pending reset from invalid state ignores history delta" {
    const alloc = std.testing.allocator;
    const flow = try buildNumberedLinesFlowForTest(alloc, 30);
    defer alloc.free(flow);

    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 24, 20),
        .owned_top_row = 1,
        .terminal_reset_pending = true,
        .resize_history_row_delta = 20,
    };
    defer runtime.deinit(alloc);
    try std.testing.expect(runtime.transcript_commit_state == .invalid);

    var source = try testSource(alloc, flow, 40);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 10), prepared.selection.start_line);
}

test "zero-byte recovery retry from invalid pending reset clears history delta" {
    const alloc = std.testing.allocator;
    const flow = try buildNumberedLinesFlowForTest(alloc, 30);
    defer alloc.free(flow);

    // Use delta = 5 (natural offset 10 + 5 = 15 < 30) so neither Frame 1's
    // max(current, target) nor the upper clamp masks the stale delta on Frame 2.
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(40, 24, 20),
        .owned_top_row = 1,
        .terminal_reset_pending = true,
        .resize_history_row_delta = 5,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try std.testing.expect(runtime.transcript_commit_state == .invalid);

    var source1 = try testSource(alloc, flow, 40);
    defer source1.deinit(alloc);
    var prepared1 = try prepareTestSourceForCurrentArea(&runtime, alloc, &source1);
    defer prepared1.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 10), prepared1.selection.start_line);

    const facts1 = runtime.planTranscriptScrollForFrame(&prepared1, false, false);
    const scroll_plan1 = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts1.planned_rows,
    );
    var plan1 = testPaintPlan(&runtime, prepared1.selection);
    var transition1 = try resolveAndSealTranscriptTransitionForTest(
        &runtime,
        alloc,
        &source1,
        &prepared1,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan1),
        &plan1,
        scroll_plan1,
    );
    defer transition1.deinit(alloc);

    const partial_result: render_engine.terminal_diff.FrameCommitResult = .{
        .bytes_written = 0,
        .changed_cells = 0,
        .full_repaint = true,
        .terminal_scroll_rows_committed = 0,
        .document_append_committed = false,
        .committed_cursor_row = transition1.cursor_row,
        .committed_cursor_col = transition1.cursor_col,
        .shadow_state = .terminal_partial_write,
        .cut = .before_document_append,
        .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
    };
    runtime.consumeTranscriptTransitionWithCommit(
        alloc,
        &transition1,
        partial_result,
        partial_result.scrollCommit(transition1.scroll_plan),
    );
    try std.testing.expect(runtime.transcript_commit_state == .recovering);

    // Retry frame while still pending reset and now in .recovering must not
    // advance from 10 to 15 using the stale pre-reset delta.
    runtime.terminal_reset_pending = true;
    var source2 = try testSource(alloc, flow, 40);
    defer source2.deinit(alloc);
    var prepared2 = try prepareTestSourceForCurrentArea(&runtime, alloc, &source2);
    defer prepared2.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 10), prepared2.selection.start_line);
    try std.testing.expectEqual(@as(?i32, null), runtime.resize_history_row_delta);
    try std.testing.expectEqual(
        @as(?i32, null),
        runtime.transcript_commit_state.recovering.attempt_resize_history_row_delta,
    );
}

test "welcome replay bump clears start flow offset and resume bytes" {
    const alloc = std.testing.allocator;
    // Omit trailing newline (matching an open streaming tail) so
    // advanceMeasuredHistoryEndpoint covers the full transcript span.
    const flow =
        "\x1b[1mfx\x1b[0m\x1b[38;5;245m v0.0.21 · Run /help for commands\x1b[0m\n\nplain reply";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(24, 12, 8),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    var wide_source = try testSource(alloc, flow, 24);
    defer wide_source.deinit(alloc);
    var wide_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &wide_source);
    defer wide_prepared.deinit(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        wide_prepared.selection,
        0,
        wide_prepared.cursor.cursor_row,
        wide_prepared.cursor.cursor_col,
        902,
    );

    runtime.layout = transcriptTestLayout(16, 10, 6);
    runtime.resize_history_row_delta = 2;
    var narrow_source = try testSource(alloc, flow, 16);
    defer narrow_source.deinit(alloc);
    narrow_source.welcome_boundary = .{ .full_cut_line = 2, .tail_replay_line = 1 };
    var narrow_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &narrow_source);
    defer narrow_prepared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), narrow_prepared.selection.start_line);
    try std.testing.expectEqual(@as(?usize, null), narrow_prepared.projection_start_flow_offset);
    try std.testing.expectEqual(@as(usize, 0), narrow_prepared.projection_resume_bytes.len);
    try std.testing.expect(narrow_prepared.measured_history_origin.?.endpoint == null);
}

test "clamped assistant tail clears start flow offset and avoids stale widen rewind" {
    const alloc = std.testing.allocator;

    // Long unwrapped line clamped by assistant_tail_start at byte 0.
    {
        const flow = text_utils.repeat("a", 249);
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(120, 10, 6),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        var wide_source = try testSource(alloc, flow, 120);
        defer wide_source.deinit(alloc);
        var wide_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &wide_source);
        defer wide_prepared.deinit(alloc);
        try installStableAnchorForTest(
            &runtime,
            alloc,
            flow,
            wide_prepared.selection,
            0,
            wide_prepared.cursor.cursor_row,
            wide_prepared.cursor.cursor_col,
            903,
        );

        runtime.layout = transcriptTestLayout(70, 10, 6);
        runtime.resize_history_row_delta = 2;
        var narrow_source = try testSource(alloc, flow, 70);
        defer narrow_source.deinit(alloc);
        narrow_source.finality.assistant_tail_start = 0;
        var narrow_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &narrow_source);
        defer narrow_prepared.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), narrow_prepared.selection.start_line);
        try std.testing.expectEqual(@as(u16, 0), narrow_prepared.selection.partial_skip_rows);
        try std.testing.expectEqual(@as(?usize, null), narrow_prepared.projection_start_flow_offset);
        try std.testing.expect(narrow_prepared.measured_history_origin.?.endpoint == null);
    }
}

test "clamped assistant tail clears measured endpoint before widen rewind" {
    const alloc = std.testing.allocator;
    // Exact-match short lines clamped by assistant_tail_start at line 5 must
    // clear measured_history_origin.endpoint so a later widen rewinds to 3, not 8.
    {
        const full_flow = try buildNumberedLinesFlowForTest(alloc, 20);
        defer alloc.free(full_flow);
        const flow = full_flow[0 .. full_flow.len - 1];
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(80, 24, 20),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        var wide_source = try testSource(alloc, flow, 80);
        defer wide_source.deinit(alloc);
        var wide_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &wide_source);
        defer wide_prepared.deinit(alloc);
        try installStableAnchorForTest(
            &runtime,
            alloc,
            flow,
            wide_prepared.selection,
            0,
            wide_prepared.cursor.cursor_row,
            wide_prepared.cursor.cursor_col,
            904,
        );

        runtime.layout = transcriptTestLayout(60, 22, 18);
        runtime.resize_history_row_delta = 10;
        var narrow_source = try testSource(alloc, flow, 60);
        defer narrow_source.deinit(alloc);
        narrow_source.finality.assistant_tail_start = 5 * "row 000\n".len;
        var narrow_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &narrow_source);
        defer narrow_prepared.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 5), narrow_prepared.selection.start_line);
        const narrow_endpoint_is_null = narrow_prepared.measured_history_origin.?.endpoint == null;
        try commitPreparedForTest(&runtime, alloc, &narrow_source, &narrow_prepared);

        runtime.layout = transcriptTestLayout(70, 22, 18);
        runtime.resize_history_row_delta = -2;
        var widen_source = try testSource(alloc, flow, 70);
        defer widen_source.deinit(alloc);
        var widen_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &widen_source);
        defer widen_prepared.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 3), widen_prepared.selection.start_line);
        try std.testing.expect(narrow_endpoint_is_null);
    }
}

test "unapplied resize history offset does not install measured start flow offset" {
    const alloc = std.testing.allocator;
    // 35-col styled welcome line (2 rows at 24 cols, 3 rows at 16 cols) plus
    // 6 plain lines => 9 total visual rows at 16 cols. With row_delta = 2 and
    // no welcome boundary, measured_target = 1 (inexact col 24).
    const flow =
        "\x1b[1mfx\x1b[0m\x1b[38;5;245m v0.0.21 · Run /help for commands\x1b[0m\n" ++
        "plain 0\nplain 1\nplain 2\nplain 3\nplain 4\nplain 5";

    // visible_rows = 4 => current_offset = 5 > 1 (target < current).
    // visible_rows = 8 => current_offset = 1 == 1 (target == current).
    for ([_]u16{ 4, 8 }) |visible_rows| {
        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(24, 14, 10),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        var wide_source = try testSource(alloc, flow, 24);
        defer wide_source.deinit(alloc);
        var wide_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &wide_source);
        defer wide_prepared.deinit(alloc);
        try installStableAnchorForTest(
            &runtime,
            alloc,
            flow,
            wide_prepared.selection,
            0,
            wide_prepared.cursor.cursor_row,
            wide_prepared.cursor.cursor_col,
            905,
        );

        runtime.layout = transcriptTestLayout(16, visible_rows + 4, visible_rows);
        runtime.resize_history_row_delta = 2;
        var narrow_source = try testSource(alloc, flow, 16);
        defer narrow_source.deinit(alloc);
        var narrow_prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &narrow_source);
        defer narrow_prepared.deinit(alloc);
        try std.testing.expectEqual(@as(?usize, null), narrow_prepared.projection_start_flow_offset);
        try std.testing.expectEqual(@as(usize, 0), narrow_prepared.projection_resume_bytes.len);
    }
}

test "empty-view narrowing anchor reflow returns zero scroll rows" {
    const alloc = std.testing.allocator;
    const flow = "stable\nbase\n";
    var runtime = TranscriptRuntime{
        .layout = transcriptTestLayout(20, 8, 4),
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try installStableAnchorForTest(
        &runtime,
        alloc,
        flow,
        testSelectionInArea(2, 1, 4),
        2,
        4,
        1,
        949,
    );
    runtime.transcript_commit_state.stable.total_visual_rows = 2;
    const shadow = runtime.shadow_vt.?;
    shadow.cells[19].codepoint = 'x';
    shadow.cursor_row = 8;
    shadow.cursor_col = 1;

    runtime.viewport_clear_pending = true;
    runtime.layout = transcriptTestLayout(10, 8, 2);
    runtime.resize_history_row_delta = null;
    var source = try testSource(alloc, flow, 10);
    defer source.deinit(alloc);
    var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
    try std.testing.expectEqual(@as(u16, 0), facts.resize_reflow_rows);
}

test "empty-view anchor reflow estimate and narrowing scroll rows stay clear across fixed-seed fuzz" {
    const alloc = std.testing.allocator;
    const flow = "stable\nbase\n";
    var prng = std.Random.DefaultPrng.init(20261229);
    const rng = prng.random();

    for (0..128) |iteration| {
        const empty_view = if (iteration < 2) iteration == 0 else rng.boolean();
        const old_cols: u16 = if (iteration < 2) 20 else rng.intRangeAtMost(u16, 16, 80);
        const old_rows: u16 = if (iteration < 2) 8 else rng.intRangeAtMost(u16, 8, 40);
        const content_bottom: u16 = old_rows - 4;
        const new_cols: u16 = if (iteration < 2) 10 else rng.intRangeAtMost(u16, 8, old_cols);
        const new_rows: u16 = if (iteration < 2) 8 else rng.intRangeAtMost(u16, 6, old_rows);
        const new_bottom: u16 = if (iteration < 2) 2 else @min(new_rows - 4, rng.intRangeAtMost(u16, 1, new_rows - 4));
        const anchor_kind: u8 = if (iteration < 2) 1 else rng.intRangeAtMost(u8, 0, 2);

        var runtime = TranscriptRuntime{
            .layout = transcriptTestLayout(old_cols, old_rows, content_bottom),
            .owned_top_row = 1,
        };
        defer runtime.deinit(alloc);
        try runtime.enableShadowVt(alloc);

        if (anchor_kind == 1) {
            try installStableAnchorForTest(
                &runtime,
                alloc,
                flow,
                testSelectionInArea(if (empty_view) 2 else 0, 1, content_bottom),
                if (empty_view) 2 else 0,
                content_bottom,
                1,
                950,
            );
            runtime.transcript_commit_state.stable.total_visual_rows = 2;
        }
        const shadow = runtime.shadow_vt.?;
        if (old_cols > 1) shadow.cells[old_cols - 1].codepoint = 'x';
        shadow.cursor_row = old_rows;
        shadow.cursor_col = 1;

        const estimate = runtime.estimatedReflowedCursorRow(new_cols);
        if (anchor_kind == 1 and empty_view) {
            try std.testing.expectEqual(@as(?u32, null), estimate);
        }

        if (anchor_kind == 1 and empty_view and new_cols < old_cols) {
            runtime.viewport_clear_pending = true;
            runtime.layout = transcriptTestLayout(new_cols, new_rows, new_bottom);
            runtime.resize_history_row_delta = null;
            var source = try testSource(alloc, flow, new_cols);
            defer source.deinit(alloc);
            var prepared = try prepareTestSourceForCurrentArea(&runtime, alloc, &source);
            defer prepared.deinit(alloc);
            const facts = runtime.planTranscriptScrollForFrame(&prepared, false, false);
            try std.testing.expectEqual(@as(u16, 0), facts.resize_reflow_rows);
        }
    }
}
