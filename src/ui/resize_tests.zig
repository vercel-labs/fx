//! Grid-level resize tests that replay `TranscriptRuntime` output through
//! `vt_emulator.Grid` without a TTY or signals.

const std = @import("std");

const question_prompt = @import("../core/agent/question_prompt.zig");
const wait_card = @import("../core/agent/wait_card.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const diagnostics = @import("../core/workspace/diagnostics.zig");
const display_width = @import("../core/shared/display_width.zig");
const diff_mod = @import("../core/output/diff.zig");
const io_mod = @import("../core/shared/io.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const shared_theme = @import("../core/shared/theme.zig");
const skill_runtime = @import("../core/skills/skill_runtime.zig");
const usage = @import("../usage/usage.zig");
const workspace_access = @import("../core/workspace/workspace_access.zig");
const types = @import("../core/shared/types.zig");
const assistant_presentation = @import("../core/agent/assistant_presentation.zig");
const builtin_commands = @import("../builtins/commands.zig");

const surface_frame = @import("footer/surface_frame.zig");
const surface_invalidation = @import("footer/surface_invalidation.zig");
const approval_prompt = @import("../core/permissions/approval_prompt.zig");
const render_input = @import("footer/render_input.zig");
const footer_viewport = @import("footer/viewport.zig");
const activity_runtime = @import("../core/output/activity_runtime.zig");
const core_input_runtime = @import("../core/input/runtime.zig");
const ui_render = @import("render.zig");
const render_engine = @import("render_engine.zig");
const render_request = @import("render_request.zig");
const resize_runtime = @import("resize_runtime.zig");
const shell_runtime = @import("shell_runtime.zig");
const shimmer_runtime = @import("transcript/shimmer_runtime.zig");
const transcript_painter = @import("transcript/painter.zig");
const transcript_io = @import("transcript/io.zig");
const transcript_runtime = @import("transcript/runtime.zig");
const screen_proof = @import("transcript/screen_proof.zig");
const transcript_store = @import("transcript/store.zig");
const resume_projection = @import("transcript/resume_projection.zig");
const source_preparation = @import("transcript/source_preparation.zig");
const full_transcript_screen = @import("full_transcript_screen.zig");
const vt_emulator = @import("../core/terminal/engine.zig");
const text_utils = @import("../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const Layout = types.Layout;
const Metrics = types.Metrics;
const TranscriptPreparationSource = transcript_runtime.TranscriptPreparationSource;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const Grid = vt_emulator.Grid;
const InputRuntime = core_input_runtime.Runtime;

const TestBodyDisposition = enum {
    paint,
    retain,
};

const TestFrameObservation = struct {
    shadow_state: render_engine.terminal_diff.ShadowCommitState = .committed,
    body_disposition: TestBodyDisposition = .paint,
    body_paints: usize = 0,
    retained_transcript_changed_cells: usize = 0,
    document_append_bytes: usize = 0,
    document_append_clear_rows: ?u16 = null,
    transcript_history_floor_respected: bool = true,
    planned_scroll_rows: u16 = 0,
    committed_scroll_rows: u16 = 0,
    unplanned_scroll_rows: u16 = 0,
    changed_cells: usize = 0,
    cut: ?render_engine.terminal_diff.FrameCut = null,
};

/// Test harness that captures every byte `TranscriptRuntime` emits and
/// replays it through a virtual terminal.
pub const Harness = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    file: std.Io.File,
    path: []u8,
    read_offset: u64 = 0,
    vt: Grid,
    shell: TranscriptRuntime,
    metrics: Metrics = .{},
    frame_redraw: bool = false,
    footer_surface_opening: bool = false,
    last_frame: TestFrameObservation = .{},
    /// Footer frames read the transcript through the frame cache, as the
    /// app's frames do, instead of preparing it again.
    cached_frame_source: bool = false,
    next_terminal_transition: render_engine.terminal_diff.FrameTerminalTransition = .none,

    pub fn init(alloc: Allocator, cols: u16, rows: u16, footer_rows: u16) !Harness {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const filename = "ansi.log";
        var file = try tmp.dir.createFile(std.testing.io, filename, .{ .read = true });
        errdefer file.close(io_mod.getIo());

        const path = try alloc.dupe(u8, filename);
        errdefer alloc.free(path);

        const layout = layoutFor(cols, rows, footer_rows);

        var harness: Harness = .{
            .alloc = alloc,
            .tmp = tmp,
            .file = file,
            .path = path,
            .vt = try Grid.init(alloc, cols, rows),
            .shell = .{
                .stdout_file = file,
                .layout = layout,
            },
        };
        harness.vt.cursor_row = layout.content_bottom;
        harness.vt.cursor_col = 1;
        try harness.shell.initBacking(alloc);
        try harness.shell.enableShadowVt(alloc);
        return harness;
    }

    pub fn deinit(self: *Harness) void {
        self.shell.deinit(self.alloc);
        self.file.close(io_mod.getIo());
        self.tmp.cleanup();
        self.alloc.free(self.path);
        self.vt.deinit();
    }

    /// Pull any bytes written since the last flush into the VT grid.
    pub fn flush(self: *Harness) !void {
        const total = try self.file.length(io_mod.getIo());
        if (total <= self.read_offset) return;
        const want: usize = @intCast(total - self.read_offset);
        const buf = try self.alloc.alloc(u8, want);
        defer self.alloc.free(buf);
        const n = try self.file.readPositionalAll(io_mod.getIo(), buf, self.read_offset);
        try self.vt.feed(buf[0..n]);
        self.read_offset += n;
    }

    /// Returns all raw wire bytes written to the test terminal so far. Caller frees.
    pub fn readAllWritten(self: *Harness) ![]u8 {
        const total = try self.file.length(io_mod.getIo());
        const buf = try self.alloc.alloc(u8, @intCast(total));
        errdefer self.alloc.free(buf);
        const n = try self.file.readPositionalAll(io_mod.getIo(), buf, 0);
        return self.alloc.realloc(buf, n);
    }

    pub fn driveResize(self: *Harness, cols: u16, rows: u16, footer_rows: u16, settled: bool) !void {
        const new_layout = layoutFor(cols, rows, footer_rows);
        try self.vt.resize(cols, rows);
        try resize_runtime.applyResizeWithLayoutResolved(&self.shell, &self.metrics, new_layout, settled, null);
        try self.renderTranscriptFrameIfDirty();
        try self.flush();
    }

    pub fn renderTranscriptFrame(self: *Harness) !void {
        try self.renderTranscriptFrameWithOptions(0, null);
    }

    pub fn renderTranscriptFrameOmittingEntry(self: *Harness, entry_id: u32) !void {
        try self.renderTranscriptFrameWithOptions(0, entry_id);
    }

    pub fn renderTranscriptFrameIfDirty(self: *Harness) !void {
        if (!self.shell.transcript_band_dirty and !self.shell.render_requests.hasPending()) return;
        try self.renderTranscriptFrame();
    }

    pub fn initStartupViewport(self: *Harness, requested_start_row: u16, min_body_rows: u16) !void {
        const reserve_rows = @min(min_body_rows, self.shell.layout.content_bottom);
        const max_start_row = if (reserve_rows > 0)
            self.shell.layout.content_bottom - reserve_rows + 1
        else
            self.shell.layout.content_bottom;
        if (requested_start_row > max_start_row) {
            var cursor_buf: [32]u8 = undefined;
            const cursor = try std.mem.print(&cursor_buf, "\x1b[{d};1H", .{self.shell.layout.rows});
            try self.file.writeStreamingAll(io_mod.getIo(), cursor);
            var row: u16 = 0;
            while (row < requested_start_row - max_start_row) : (row += 1) {
                try self.file.writeStreamingAll(io_mod.getIo(), "\n");
            }
        }
        try self.shell.initViewportWithReservedRows(&self.metrics, requested_start_row, min_body_rows);
    }

    pub fn renderTranscriptFrameWithBottomReservation(self: *Harness, bottom_reserved_rows: u16) !void {
        try self.renderTranscriptFrameWithOptions(bottom_reserved_rows, null);
    }

    fn renderTranscriptFrameWithOptions(
        self: *Harness,
        bottom_reserved_rows: u16,
        omitted_entry_id: ?u32,
    ) !void {
        if (!self.shell.render_requests.hasPending()) self.shell.render_requests.request(.transcript);
        var attempt = (try self.shell.render_requests.beginAttempt()).?;
        defer attempt.deinit();
        const snapshot = attempt.snapshot;
        const reserved_rows = @min(bottom_reserved_rows, self.shell.layout.content_bottom -| 1);
        const prev_tail_max = self.shell.tail_preview_max_rows;
        defer self.shell.tail_preview_max_rows = prev_tail_max;
        if (self.shell.layout.rows > 0) {
            self.shell.tail_preview_max_rows = self.shell.layout.content_bottom -| reserved_rows;
        }
        var source = if (self.shell.fullTranscriptActive())
            try self.prepareFullTranscriptSource()
        else if (omitted_entry_id) |entry_id|
            try source_preparation.prepareTranscriptSourceInterruptible(&self.shell, self.alloc, null, null, entry_id, null)
        else
            try self.shell.prepareTranscriptSource(self.alloc, null);
        defer source.deinit(self.alloc);
        const footer_height = self.shell.layout.rows - self.shell.layout.divider_top_row + 1;
        var prepared: ?transcript_painter.PreparedTranscriptSurfacePaint = null;
        defer if (prepared) |*paint| paint.deinit(self.alloc);
        var fixed_point_ctx = ReservedTranscriptSolveContext{
            .h = self,
            .source = &source,
            .prepared = &prepared,
            .reserved_rows = reserved_rows,
        };
        const fixed_point = try render_engine.frame_fixed_point.solve(
            ReservedTranscriptSolveContext,
            &fixed_point_ctx,
            .{
                .terminal = self.shell.layout,
                .owned_top = self.shell.owned_top_row,
                .footer = .{
                    .natural_rows = footer_height +| reserved_rows,
                    .min_rows = footer_height +| reserved_rows,
                    .max_rows = footer_height +| reserved_rows,
                },
                .transcript = source.preview,
                .prior = self.shell.committed_frame_layout,
            },
            ReservedTranscriptSolveContext.prepareCandidate,
            ReservedTranscriptSolveContext.resolveCandidate,
        );

        var invalidations = snapshot.invalidations;
        self.shell.normalizeFrameInvalidations(&invalidations);
        const paint = &prepared.?;
        var plan = transcriptOnlyPlan(&self.shell, paint, fixed_point.layout.owned_top, invalidations);
        var transition = try resolveAndSealTranscriptTransitionForTest(
            &self.shell,
            self.alloc,
            &source,
            paint,
            &plan,
            fixed_point.scroll_plan,
        );
        defer transition.deinit(self.alloc);
        var paint_ctx = TestFramePaintContext{
            .h = self,
            .prepared = paint,
        };
        const result = try commitTestFrame(
            self,
            plan,
            paint,
            null,
            null,
            fixed_point.scroll_plan,
            &transition,
            &paint_ctx,
        );
        if (result == .committed) {
            attempt.commit(0, render_request.animation_interval_ms, false);
        } else {
            attempt.restore();
        }
    }

    pub fn renderFooterFrame(
        self: *Harness,
        approval: *const approval_prompt.ApprovalPrompt,
        force_redraw: *bool,
        ctx: render_input.RenderContext,
    ) !void {
        if (!self.shell.render_requests.hasPending()) self.shell.render_requests.request(.footer);
        var attempt = (try self.shell.render_requests.beginAttempt()).?;
        defer attempt.deinit();
        const snapshot = attempt.snapshot;
        var invalidations = snapshot.invalidations;
        self.shell.normalizeFrameInvalidations(&invalidations);
        var measurement = try surface_frame.measureSurfaceFooter(self.alloc, &self.shell, approval.projection(), ctx);
        defer measurement.deinit(self.alloc);
        const footer_reservation_changed = measurement.changesFooterReservation(&self.shell);
        const replay_displaced_footer_history =
            measurement.replaysDisplacedTranscriptHistory(&self.shell);
        var prepared: ?transcript_painter.PreparedTranscriptSurfacePaint = null;
        defer if (prepared) |*paint| paint.deinit(self.alloc);
        var resolved_target: ?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget = null;
        const activity = frameActivityState(self, &measurement);
        const prev_tail_max = self.shell.tail_preview_max_rows;
        defer self.shell.tail_preview_max_rows = prev_tail_max;
        self.shell.tail_preview_max_rows = render_engine.frame_layout.replyAreaCapacity(
            self.shell.layout,
            measurement.frameLayoutMeasurement(),
            activity,
        );
        var source = if (self.shell.fullTranscriptActive())
            try self.prepareFullTranscriptSource()
        else if (self.cached_frame_source)
            try self.shell.cachedTranscriptSource(self.alloc)
        else
            try self.shell.prepareTranscriptSource(self.alloc, null);
        defer source.deinit(self.alloc);
        const fixed_point = try solveTestFrame(
            self,
            &measurement,
            activity,
            &source,
            &prepared,
            &resolved_target,
            footer_reservation_changed,
            replay_displaced_footer_history,
            invalidations,
        );

        const footer_rows = measurement.frameLayoutRows(self.shell.layout.rows, fixed_point.layout.footer_area.top);
        const live_band = fixed_point.layout.placeActivity(activity);
        const activity_hides_cursor = live_band != null;
        const viewport = if (resolved_target) |target|
            target.selection()
        else if (prepared) |*paint|
            paint.selection
        else
            surface_frame.currentSurfaceFooterTranscriptState(&self.shell).selection;
        const cursor_target = if (resolved_target) |target|
            render_engine.paint_plan.FrameCursorTarget{
                .row = target.cursorRow(),
                .col = target.cursorCol(),
                .visible = !activity_hides_cursor,
            }
        else if (prepared) |*paint|
            render_engine.paint_plan.FrameCursorTarget{
                .row = paint.cursor.cursor_row,
                .col = paint.cursor.cursor_col,
                .visible = !activity_hides_cursor,
            }
        else
            render_engine.paint_plan.FrameCursorTarget{
                .row = footer_rows.input_base,
                .col = 1,
                .visible = !activity_hides_cursor,
            };
        const plan = fixed_point.layout.toPaintPlan(.{
            .footer_rows = footer_rows,
            .viewport = viewport,
            .activity = live_band,
            .cursor_target = cursor_target,
            .reset_terminal = self.shell.terminal_reset_pending,
        });
        var footer_frame = try surface_frame.prepareMeasuredSurfaceFooterFrameForPlan(
            self.alloc,
            &self.shell,
            force_redraw,
            approval.projection(),
            ctx,
            &measurement,
            plan,
            invalidations,
        );
        defer footer_frame.deinit(self.alloc);
        var transition: ?transcript_runtime.TranscriptTransition = null;
        defer if (transition) |*value| value.deinit(self.alloc);
        if (prepared) |*paint| {
            const target = resolved_target orelse return error.MissingResolvedTranscriptTarget;
            transition = try self.shell.sealTranscriptTransition(
                self.alloc,
                &source,
                paint,
                &footer_frame.paint,
                target,
            );
        }

        var paint_ctx = TestFramePaintContext{
            .h = self,
            .prepared = if (prepared) |*paint| paint else null,
            .footer_frame = &footer_frame,
        };
        const result = try commitTestFrame(
            self,
            footer_frame.paint,
            if (prepared) |*paint| paint else null,
            &footer_frame,
            &measurement,
            fixed_point.scroll_plan,
            if (transition) |*value| value else null,
            &paint_ctx,
        );
        if (result == .committed) {
            attempt.commit(0, render_request.animation_interval_ms, paint_ctx.activity_result.painted);
            force_redraw.* = false;
        } else {
            attempt.restore();
        }
    }

    fn prepareFullTranscriptSource(self: *Harness) !TranscriptPreparationSource {
        var projection = try full_transcript_screen.buildProjectionWithDiffResolverAndTailInterruptible(self.alloc, self.shell.notebook.entries.items, self.shell.notebook.tool_details.items, self.shell.notebook.command_output_blocks.items, self.shell.command_output_render.styles, self.shell.layout.cols, self.shell.fullTranscriptAnchorEntryId(), null, .{}, null);
        defer projection.deinit(self.alloc);
        const measurement = try full_transcript_screen.measureProjectionForPageCacheInterruptible(
            self.alloc,
            &projection,
            null,
            self.shell.layout.cols,
            null,
            null,
        );
        const visible_rows: u16 = @intCast(@max(@min(measurement.total_rows, std.math.maxInt(u16)), 1));
        const bytes = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(self.alloc, &projection, null, self.shell.layout.cols, visible_rows, 0, std.math.maxInt(usize), null);
        return self.shell.prepareFullTranscriptViewportSource(self.alloc, bytes);
    }
};

const ReservedTranscriptSolveContext = struct {
    h: *Harness,
    source: *const TranscriptPreparationSource,
    prepared: *?transcript_painter.PreparedTranscriptSurfacePaint,
    reserved_rows: u16,

    fn prepareCandidate(
        self: *ReservedTranscriptSolveContext,
        candidate: render_engine.frame_layout.FrameLayout,
    ) !render_engine.frame_fixed_point.CandidatePreparation {
        if (self.prepared.*) |*paint| {
            paint.deinit(self.h.alloc);
            self.prepared.* = null;
        }
        const target_bottom = self.h.shell.layout.content_bottom - self.reserved_rows;
        if (target_bottom < candidate.owned_top) return error.InvalidFrameScrollPlan;
        self.prepared.* = try self.h.shell.prepareTranscriptSurfacePaintFromSourceForArea(
            self.h.alloc,
            &self.h.metrics,
            self.source,
            .{ .top = candidate.owned_top, .bottom = target_bottom },
        );
        return .{
            .inline_advance_rows = self.h.shell.planTranscriptScrollForFrame(&self.prepared.*.?, false, false).planned_rows,
            .occupied_transcript_rows = candidate.transcript_area.height(),
        };
    }

    fn resolveCandidate(
        self: *ReservedTranscriptSolveContext,
        candidate: render_engine.frame_layout.FrameLayout,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
    ) !render_engine.frame_fixed_point.CandidateResolution {
        _ = self;
        _ = scroll_plan;
        return .{ .occupied_transcript_rows = candidate.transcript_area.height() };
    }
};

fn solveTestFrame(
    h: *Harness,
    measurement: *const surface_frame.SurfaceFooterMeasurement,
    activity: ?render_engine.paint_plan.LiveBand,
    source: *const TranscriptPreparationSource,
    prepared: *?transcript_painter.PreparedTranscriptSurfacePaint,
    resolved_target: *?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget,
    footer_reservation_changed: bool,
    replay_displaced_footer_history: bool,
    attempt_invalidations: render_engine.paint_plan.FrameInvalidationSet,
) !render_engine.frame_fixed_point.FramePlan {
    const footer_surface_opening = h.footer_surface_opening;
    h.footer_surface_opening = false;
    var ctx = TestFrameSolveContext{
        .h = h,
        .source = source,
        .prepared = prepared,
        .resolved_target = resolved_target,
        .measurement = measurement,
        .activity = activity,
        .footer_reservation_changed = footer_reservation_changed,
        .replay_displaced_footer_history = replay_displaced_footer_history,
        .attempt_invalidations = attempt_invalidations,
    };
    return h.shell.solveFrameWithFooterCloseReset(
        &h.metrics,
        TestFrameSolveContext,
        &ctx,
        .{
            .terminal = h.shell.layout,
            .owned_top = h.shell.owned_top_row,
            .footer = measurement.frameLayoutMeasurement(),
            .transcript = source.preview,
            .activity = activity,
            .prior = h.shell.committed_frame_layout,
        },
        TestFrameSolveContext.prepareCandidate,
        TestFrameSolveContext.resolveCandidate,
        footer_surface_opening,
        prepared,
    );
}

const TestFrameSolveContext = struct {
    h: *Harness,
    source: *const TranscriptPreparationSource,
    prepared: *?transcript_painter.PreparedTranscriptSurfacePaint,
    resolved_target: *?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget,
    measurement: *const surface_frame.SurfaceFooterMeasurement,
    activity: ?render_engine.paint_plan.LiveBand,
    footer_reservation_changed: bool,
    replay_displaced_footer_history: bool,
    attempt_invalidations: render_engine.paint_plan.FrameInvalidationSet,
    scroll_facts: ?transcript_runtime.TranscriptScrollFacts = null,

    fn prepareCandidate(
        self: *TestFrameSolveContext,
        candidate: render_engine.frame_layout.FrameLayout,
    ) !render_engine.frame_fixed_point.CandidatePreparation {
        if (self.prepared.*) |*paint| {
            paint.deinit(self.h.alloc);
            self.prepared.* = null;
        }
        self.resolved_target.* = null;
        self.scroll_facts = null;
        var inline_advance_rows: u16 = 0;
        var occupied_transcript_rows = candidate.transcript_area.height();
        if (!candidate.transcript_area.isEmpty()) {
            self.prepared.* = try self.h.shell.prepareTranscriptSurfacePaintFromSourceForFrame(
                self.h.alloc,
                &self.h.metrics,
                self.source,
                candidate.transcript_area,
                self.footer_reservation_changed,
            );
            const scroll_facts = try self.h.shell.prepareTranscriptScrollFactsForFrame(
                self.h.alloc,
                &self.prepared.*.?,
                self.footer_reservation_changed,
                self.replay_displaced_footer_history,
            );
            self.scroll_facts = scroll_facts;
            inline_advance_rows = scroll_facts.planned_rows;
            if (self.prepared.*.?.selection.last_visible_row >= candidate.transcript_area.top) {
                occupied_transcript_rows = self.prepared.*.?.selection.last_visible_row - candidate.transcript_area.top + 1;
            } else {
                occupied_transcript_rows = 0;
            }
        }
        return .{
            .inline_advance_rows = inline_advance_rows,
            .occupied_transcript_rows = occupied_transcript_rows,
        };
    }

    fn resolveCandidate(
        self: *TestFrameSolveContext,
        candidate: render_engine.frame_layout.FrameLayout,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
    ) !render_engine.frame_fixed_point.CandidateResolution {
        if (candidate.transcript_area.isEmpty()) {
            return .{ .occupied_transcript_rows = 0 };
        }
        const prepared = if (self.prepared.*) |*value| value else return error.MissingTranscriptPaint;
        const scroll_facts = self.scroll_facts orelse return error.MissingTranscriptScrollFacts;
        var candidate_plan = candidate.toPaintPlan(.{
            .footer_rows = self.measurement.frameLayoutRows(
                self.h.shell.layout.rows,
                candidate.footer_area.top,
            ),
            .viewport = prepared.selection,
            .activity = self.activity,
            .cursor_target = .{
                .row = prepared.cursor.cursor_row,
                .col = prepared.cursor.cursor_col,
                .visible = true,
            },
        });
        candidate_plan.invalidation = try surface_invalidation.resolveCandidateFrameInvalidations(
            &self.h.shell,
            candidate_plan,
            self.measurement.frameInvalidationUpdate(),
            self.attempt_invalidations,
        );
        const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
            self.h.shell.committed_frame_layout.transcript_area,
            candidate_plan.invalidation,
        );
        const target = try self.h.shell.resolveTranscriptTransitionTargetForFrame(
            self.h.alloc,
            self.source,
            prepared,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(candidate),
            scroll_plan,
            scroll_facts,
            destructive_invalidation,
            false,
        );
        self.resolved_target.* = target;
        return .{ .occupied_transcript_rows = target.occupiedTranscriptRows() };
    }
};

fn frameActivityState(
    h: *const Harness,
    measurement: *const surface_frame.SurfaceFooterMeasurement,
) ?render_engine.paint_plan.LiveBand {
    return switch (measurement.activity_projection) {
        .none => null,
        .turn_thinking => .{
            .gap_above = h.shell.transientAssistantGapRows(),
            .row_count = render_input.activityProjectionRows(measurement.activity_projection, h.shell.layout.cols),
            .gap_below = render_engine.transcript_blocks.footerBoundaryGapRowsForTail(.turn_summary),
        },
    };
}

const TestFramePaintContext = struct {
    h: *Harness,
    prepared: ?*const transcript_painter.PreparedTranscriptSurfacePaint,
    footer_frame: ?*const surface_frame.SurfaceFooterFrame = null,
    activity_result: render_engine.paint_plan.ActivityPaintResult = .{
        .painted = false,
    },

    fn paintBody(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
        const self: *TestFramePaintContext = @ptrCast(@alignCast(ctx));
        if (surface.plan.transcript_band.isEmpty()) return;
        const prepared = self.prepared orelse return;
        try self.h.shell.paintPreparedTranscriptIntoSurface(self.h.alloc, surface, prepared);
    }

    fn paintFooter(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
        const self: *TestFramePaintContext = @ptrCast(@alignCast(ctx));
        const frame = self.footer_frame orelse return;
        try footer_viewport.paintFooterIntoSurface(surface, &frame.composed);
    }

    fn paintActivity(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
        const self: *TestFramePaintContext = @ptrCast(@alignCast(ctx));
        const frame = self.footer_frame orelse return;
        self.activity_result = try shimmer_runtime.paintActivityIntoSurface(surface, .{
            .label = frame.label(),
            .shimmer_pos = frame.shimmer_pos,
        });
    }
};

fn commitTestFrame(
    h: *Harness,
    plan: render_engine.paint_plan.PaintPlan,
    prepared: ?*const transcript_painter.PreparedTranscriptSurfacePaint,
    footer_frame: ?*surface_frame.SurfaceFooterFrame,
    footer_measurement: ?*const surface_frame.SurfaceFooterMeasurement,
    scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
    transition: ?*transcript_runtime.TranscriptTransition,
    paint_ctx: *TestFramePaintContext,
) !render_engine.terminal_diff.ShadowCommitState {
    if (prepared != null and transition == null) return error.MissingTranscriptTransition;
    const document_append = if (transition) |value|
        value.document_append
    else
        render_engine.frame_scroll_plan.FrameDocumentAppend{};
    const transcript_body: render_engine.frame_builder.TranscriptBodyDisposition =
        if (transition) |value| switch (value.body_disposition) {
            .paint => .paint,
            .retain_committed => |retained| .{ .retain = retained },
        } else .paint;
    const body_disposition: TestBodyDisposition = switch (transcript_body) {
        .paint => .paint,
        .retain => .retain,
    };
    const resize_commit =
        shell_runtime.pendingResizeFrameCommit(&h.shell, false);
    var counters: render_engine.frame_builder.TraceCounters = .{};
    const terminal_transition = h.next_terminal_transition;
    h.next_terminal_transition = .none;
    const result = try render_engine.frame_builder.buildAndFlushFrame(
        h.alloc,
        &h.shell,
        &h.metrics,
        .{
            .plan = plan,
            .body = .transcript,
            .transcript_body = transcript_body,
            .terminal_transition = terminal_transition,
            .scroll_plan = scroll_plan,
            .document_append = document_append,
            .proven_clear_floor = if (transition) |value| value.clear_floor else 0,
            .body_painter = .{ .ctx = paint_ctx, .paint = TestFramePaintContext.paintBody },
            .footer_painter = if (footer_frame != null)
                .{ .ctx = paint_ctx, .paint = TestFramePaintContext.paintFooter }
            else
                null,
            .activity_painter = if (footer_frame != null)
                .{ .ctx = paint_ctx, .paint = TestFramePaintContext.paintActivity }
            else
                null,
            .trace_counters = &counters,
        },
    );
    h.last_frame = .{
        .shadow_state = result.state(),
        .body_disposition = body_disposition,
        .body_paints = counters.body_paints,
        .retained_transcript_changed_cells = counters.retained_transcript_changed_cells,
        .document_append_bytes = document_append.bytes.len,
        .document_append_clear_rows = switch (document_append.clear) {
            .remainder => null,
            .rows => |rows| rows,
        },
        .transcript_history_floor_respected = if (transition) |value|
            value.visual_offset >= value.history_visual_offset
        else
            true,
        .planned_scroll_rows = scroll_plan.terminal_scroll_rows,
        .committed_scroll_rows = result.terminal_scroll_rows_applied(),
        .unplanned_scroll_rows = result.scrollCommit(scroll_plan).unplanned_terminal_scroll_rows,
        .changed_cells = result.changed_cells,
        .cut = result.cut,
    };

    h.shell.consumeFrameScrollCommit(h.alloc, scroll_plan, result, transition);
    if (result.is_committed()) {
        h.shell.has_committed_frame = true;
        h.shell.terminal_reset_pending = false;
        shell_runtime.acknowledgeResizeFrameCommit(&h.shell, resize_commit);
        if (transition == null) {
            h.shell.committed_frame_layout =
                render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan);
            h.shell.invalidateTranscriptAnchor("empty_test_frame_transcript");
        }
        if (footer_frame) |frame| {
            surface_frame.commitSurfaceFooterFrame(h.alloc, &h.shell, frame, footer_measurement);
        }
        h.shell.shimmer_active = paint_ctx.activity_result.painted;
        h.shell.shimmer_is_overlay = false;
        h.shell.transcript_band_dirty = false;
        h.shell.footer_viewport.clearExternalInvalidation();
    }
    return result.state();
}

fn transcriptOnlyPlan(
    shell: *TranscriptRuntime,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    target_owned_top: u16,
    invalidation: render_engine.paint_plan.FrameInvalidationSet,
) render_engine.paint_plan.PaintPlan {
    const selection = prepared.selection;
    const preserved_band = if (target_owned_top > 1)
        render_engine.paint_plan.FrameBand{
            .top = 1,
            .bottom = target_owned_top - 1,
            .owner = .preserved_shell,
        }
    else
        render_engine.paint_plan.FrameBand.empty(.preserved_shell);
    const blank_band = if (selection.top_row > target_owned_top)
        render_engine.paint_plan.FrameBand{
            .top = target_owned_top,
            .bottom = selection.top_row - 1,
            .owner = .gap,
        }
    else
        render_engine.paint_plan.FrameBand.empty(.gap);
    const footer_gap_band = if (selection.bottom_row + 1 < shell.layout.divider_top_row)
        render_engine.paint_plan.FrameBand{
            .top = selection.bottom_row + 1,
            .bottom = shell.layout.divider_top_row - 1,
            .owner = .gap,
        }
    else
        render_engine.paint_plan.FrameBand.empty(.gap);
    return .{
        .layout = shell.layout,
        .viewport = selection,
        .footer = footerRowsForLayout(shell.layout),
        .activity = null,
        .preserved_band = preserved_band,
        .transcript_band = .{
            .top = selection.top_row,
            .bottom = selection.bottom_row,
            .owner = .transcript,
        },
        .blank_band = blank_band,
        .activity_band = render_engine.paint_plan.FrameBand.empty(.activity),
        .footer_gap_band = footer_gap_band,
        .footer_band = .{
            .top = shell.layout.divider_top_row,
            .bottom = shell.layout.rows,
            .owner = .footer,
        },
        .invalidation = invalidation,
        .footer_clean_allowed = invalidation.isEmpty(),
        .synchronized_update = true,
        .cursor_target = .{
            .row = prepared.cursor.cursor_row,
            .col = prepared.cursor.cursor_col,
            .visible = true,
        },
        .reset_terminal = shell.terminal_reset_pending,
    };
}

fn resolveAndSealTranscriptTransitionForTest(
    shell: *TranscriptRuntime,
    alloc: Allocator,
    source: *TranscriptPreparationSource,
    prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
    plan: *render_engine.paint_plan.PaintPlan,
    scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
) !transcript_runtime.TranscriptTransition {
    const scroll_facts = try shell.prepareTranscriptScrollFactsForFrame(
        alloc,
        prepared,
        false,
        false,
    );
    const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
        shell.committed_frame_layout.transcript_area,
        plan.invalidation,
    );
    const resolved = try shell.resolveTranscriptTransitionTargetForFrame(
        alloc,
        source,
        prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan.*),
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
    return shell.sealTranscriptTransition(
        alloc,
        source,
        prepared,
        plan,
        resolved,
    );
}

fn footerRowsForLayout(layout: Layout) render_engine.footer_layout.FooterRows {
    const bottom_divider = @max(layout.rows -| 1, layout.divider_top_row);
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

fn layoutFor(cols: u16, rows: u16, footer_rows: u16) Layout {
    std.debug.assert(rows > footer_rows);
    return .{
        .rows = rows,
        .cols = cols,
        .content_bottom = rows - footer_rows,
        .divider_top_row = rows - 3,
        .input_row = rows - 2,
    };
}

fn renderTestFooter(
    h: *Harness,
    input: *const InputRuntime,
    approval: *const approval_prompt.ApprovalPrompt,
    force_redraw: *bool,
) !void {
    var ctx = defaultFooterContext(input);
    ctx.transcript_depth = h.shell.transcriptPresentationDepth();
    try renderTestFooterWithContext(h, approval, force_redraw, ctx);
}

fn defaultFooterContext(input: *const InputRuntime) render_input.RenderContext {
    return .{
        .slash_registry = builtin_commands.slash_registry,
        .stream = .{},
        .has_api_key = true,
        .model = "test-model",
        .input = input,
    };
}

fn appendCompletedToolStatus(h: *Harness, label: []const u8) !u32 {
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = label };
    _ = try h.shell.applyToolLifecycle(h.alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "test_tool",
        .activity_kind = .read,
        .arguments_json = "{}",
    } });
    _ = try h.shell.applyToolLifecycle(h.alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = label },
    } });
    return h.shell.toolActivityRecord(id).?.entry_id;
}

fn renderTestFooterWithContext(
    h: *Harness,
    approval: *const approval_prompt.ApprovalPrompt,
    force_redraw: *bool,
    ctx: render_input.RenderContext,
) !void {
    try h.renderFooterFrame(approval, force_redraw, ctx);
}

fn expectRowPrefix(h: *Harness, row: u16, prefix: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    try h.vt.rowText(row, &buf);
    if (buf.items.len < prefix.len or !std.mem.eql(u8, buf.items[0..prefix.len], prefix)) {
        std.debug.print("row {d} did not start with '{s}': '{s}'\n", .{ row, prefix, buf.items });
        var dump_row: u16 = 1;
        while (dump_row <= h.vt.rows) : (dump_row += 1) {
            buf.clearRetainingCapacity();
            try h.vt.rowTextTrimmed(dump_row, &buf);
            if (buf.items.len > 0) {
                std.debug.print("row {d}: '{s}'\n", .{ dump_row, buf.items });
            }
        }
        return error.TestExpectedPrefix;
    }
}

fn expectGridContains(h: *Harness, needle: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);

    var r: u16 = 1;
    while (r <= h.vt.rows) : (r += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(r, &buf);
        if (std.mem.find(u8, buf.items, needle) != null) return;
    }

    std.debug.print("grid did not contain '{s}'\n", .{needle});
    r = 1;
    while (r <= h.vt.rows) : (r += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(r, &buf);
        if (buf.items.len > 0) {
            std.debug.print("row {d}: '{s}'\n", .{ r, buf.items });
        }
    }
    return error.TestExpectedGridText;
}

test "responsive compact menus stay inline across the VT width matrix" {
    const alloc = std.testing.allocator;
    var models: [25]usage.report.ModelRow = undefined;
    for (&models) |*model| {
        model.* = .{
            .model = "provider/model",
            .totals = .{ .request_count = 1, .input_tokens = 1, .total_cost = 0.0001 },
        };
    }
    var usage_views: [usage.Period.all.len]usage.View = undefined;
    for (&usage_views, usage.Period.all) |*v, period| {
        v.* = .{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .period = period,
            .models = &models,
            .totals = .{ .request_count = 25, .input_tokens = 25, .total_cost = 0.0025 },
            .today_current = true,
            .finished_current = true,
            .fetched_at_ms = 0,
            .budget = null,
        };
    }
    var usage_snapshot: usage.Snapshot = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .views = usage_views,
        .status = .ready,
        .label = "team (fx login)",
        .now_ms = 0,
    };
    defer usage_snapshot.deinit();
    var entries = [_]workspace_access.Entry{.{
        .path = @constCast("/workspace/long-additional-directory"),
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};

    for ([_]u16{ 50, 80, 120, 180 }) |width| {
        var h = try Harness.init(alloc, width, 36, 4);
        defer h.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try h.shell.initViewport(&h.metrics, 1);
        try h.shell.writeTranscript(
            alloc,
            &h.metrics,
            "compact menu transcript remains visible\n",
            true,
        );

        var ctx = defaultFooterContext(&input);
        ctx.statusline_menu = .{
            .active = true,
            .selected_index = 2,
            .snapshot = .{
                .statusline_context = false,
                .statusline_session = true,
                .statusline_workspace = false,
            },
        };
        try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
        try h.flush();
        try expectGridContains(&h, "compact menu transcript remains visible");
        try expectGridContains(&h, "Status line");
        try expectGridContains(&h, "Workspace");

        ctx.statusline_menu = .{};
        ctx.usage_menu = .{
            .active = true,
            .period = .month,
            .selected_model = models.len - 1,
            .model_window_start = models.len - 1,
            .snapshot = &usage_snapshot,
        };
        h.frame_redraw = true;
        try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
        try h.flush();
        try expectGridContains(&h, "Usage 25");
        try expectGridContains(&h, "  Model ");
        try std.testing.expectEqual(
            @as(usize, 10),
            try countGridOccurrences(&h, "provider/model"),
        );

        ctx.usage_menu = .{};
        ctx.workspace_menu = .{
            .active = true,
            .selected_row = 1,
            .primary_directory = "/workspace",
            .entries = &entries,
        };
        h.frame_redraw = true;
        try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
        try h.flush();
        try expectGridContains(&h, "Workspace");
        try expectGridContains(&h, "Additional directories");
        try std.testing.expectEqual(
            @as(usize, 0),
            try countGridOccurrences(&h, "provider/model"),
        );
    }
}

fn expectGridNotContains(h: *Harness, needle: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);

    var r: u16 = 1;
    while (r <= h.vt.rows) : (r += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(r, &buf);
        if (std.mem.find(u8, buf.items, needle) != null) {
            std.debug.print("grid unexpectedly contained '{s}' on row {d}: '{s}'\n", .{ needle, r, buf.items });
            return error.TestUnexpectedGridText;
        }
    }
}

fn countGridOccurrences(h: *Harness, needle: []const u8) !usize {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);

    var count: usize = 0;
    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(row, &buf);
        count += std.mem.count(u8, buf.items, needle);
    }
    return count;
}

fn expectRowEmpty(h: *Harness, row: u16) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    try h.vt.rowTextTrimmed(row, &buf);
    if (buf.items.len != 0) {
        std.debug.print("expected row {d} empty, got: '{s}'\n", .{ row, buf.items });
        return error.TestExpectedEmptyRow;
    }
}

fn expectRowTrimmedEquals(h: *Harness, row: u16, expected: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    try h.vt.rowTextTrimmed(row, &buf);
    if (!std.mem.eql(u8, buf.items, expected)) {
        std.debug.print("expected row {d} to equal '{s}', got: '{s}'\n", .{ row, expected, buf.items });
        return error.TestExpectedRowText;
    }
}

fn findRowContaining(h: *Harness, needle: []const u8) !u16 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);

    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(row, &buf);
        if (std.mem.find(u8, buf.items, needle) != null) return row;
    }

    std.debug.print("grid did not contain row text '{s}'\n", .{needle});
    row = 1;
    while (row <= h.vt.rows) : (row += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(row, &buf);
        if (buf.items.len > 0) {
            std.debug.print("row {d}: '{s}'\n", .{ row, buf.items });
        }
    }
    return error.TestExpectedGridText;
}

/// Every cell of `marker` on the grid is plain: no color, flag, or link.
fn expectMarkerPlain(h: *Harness, marker: u21) !void {
    var count: usize = 0;
    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        var col: u16 = 1;
        while (col <= h.vt.cols) : (col += 1) {
            const cell = h.vt.cellAt(row, col) orelse continue;
            if (cell.codepoint != marker) continue;
            try std.testing.expect(cell.style.eql(.{}));
            count += 1;
        }
    }
    try std.testing.expect(count > 0);
}

fn findFirstDividerRowAfter(h: *Harness, after_row: u16) !u16 {
    const horizontal = "\xe2\x94\x80";
    const composer_rail = "┃";
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);

    if (h.shell.footer_viewport.has_frame) {
        var footer_row: u16 = @max(after_row + 1, h.shell.footer_viewport.geometry.top);
        while (footer_row <= h.vt.rows) : (footer_row += 1) {
            buf.clearRetainingCapacity();
            try h.vt.rowText(footer_row, &buf);
            if (std.mem.find(u8, buf.items, horizontal) != null or
                std.mem.find(u8, buf.items, composer_rail) != null) return footer_row;
        }
    }

    var row: u16 = after_row + 1;
    while (row <= h.vt.rows) : (row += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(row, &buf);
        if (std.mem.find(u8, buf.items, horizontal) != null) return row;
    }

    std.debug.print("grid did not contain footer chrome after row {d}\n", .{after_row});
    return error.TestExpectedGridText;
}

fn firstNonEmptyRows(h: *Harness, alloc: Allocator) ![]u16 {
    var rows: std.ArrayList(u16) = .empty;
    errdefer rows.deinit(alloc);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(row, &buf);
        if (buf.items.len > 0) try rows.append(alloc, row);
    }

    return rows.toOwnedSlice(alloc);
}

fn captureTrimmedGrid(h: *Harness, alloc: Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(alloc);

    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        row_buf.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(row, &row_buf);
        try out.appendSlice(alloc, row_buf.items);
        try out.append(alloc, '\n');
    }

    return out.toOwnedSlice(alloc);
}

fn buildLargeSkillListFixture(alloc: Allocator, count: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.print("Visible skills ({d}):\n", .{count});
    for (0..count) |index| {
        try out.writer.print(
            "- skill-{d:0>3}: deterministic fixed width description segment " ++
                "for transcript resize and append validation repeated three times " ++
                "without credentials or network access.\n",
            .{index},
        );
    }
    try out.writer.print("Managed installs ({d}):\n", .{count});
    for (0..count) |index| {
        try out.writer.print(
            "- managed-{d:0>3}: deterministic fixed width installation description " ++
                "for transcript resize and append validation repeated three times " ++
                "without credentials or network access.\n",
            .{index},
        );
    }
    return out.toOwnedSlice();
}

fn expectExactlyOneBlankRowBetween(h: *Harness, content_row: u16, footer_row: u16) !void {
    try std.testing.expectEqual(content_row + 2, footer_row);
    try expectRowEmpty(h, content_row + 1);
}

fn expectAtLeastOneBlankRowBetween(h: *Harness, content_row: u16, footer_row: u16) !void {
    try std.testing.expect(footer_row >= content_row + 2);
    try expectRowEmpty(h, content_row + 1);
}

fn expectOnlyBlankRowsBetween(h: *Harness, content_row: u16, next_row: u16) !void {
    try std.testing.expect(next_row >= content_row + 2);
    var row = content_row + 1;
    while (row < next_row) : (row += 1) {
        try expectRowEmpty(h, row);
    }
}

fn expectCommittedFooterContains(
    h: *const Harness,
    needle: []const u8,
) !void {
    if (!h.shell.footer_viewport.has_frame) return error.TestExpectedEqual;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    var row: u16 = @max(h.shell.footer_viewport.geometry.top, 1);
    while (row <= h.vt.rows) : (row += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(row, &buf);
        if (std.mem.find(u8, buf.items, needle) != null) {
            return;
        }
    }
    return error.TestExpectedEqual;
}

fn expectActiveInputSurvivesResize(
    input_text: []const u8,
    target_height: u16,
    expected_pre_resize_extra: u16,
) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, input_text);
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 15);
    // Tiny targets require the committed frame to own the full terminal.
    h.shell.owned_top_row = 1;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expectEqual(expected_pre_resize_extra, h.shell.extra_input_rows);
    try std.testing.expect(h.shell.footer_viewport.has_frame);

    try h.vt.resize(8, target_height);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(8, target_height, 4), true, null);

    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    // "test-model" is two columns wider than the row, so its cut ends in "…".
    try expectGridContains(&h, "test-mo…");
}

test "active hard-newline footer survives every valid tiny height" {
    for ([_]u16{ 5, 6, 7, 8 }) |target_height| {
        try expectActiveInputSurvivesResize("a\nb", target_height, 1);
    }
}

test "active soft-wrapped footer survives every valid tiny height" {
    const input = "FX_SOFT_START " ++ text_utils.repeat("filler ", 16) ++ "FX_SOFT_END";
    for ([_]u16{ 5, 6, 7, 8 }) |target_height| {
        try expectActiveInputSurvivesResize(input, target_height, 1);
    }
}

test "empty input survives valid tiny height" {
    try expectActiveInputSurvivesResize("", 6, 0);
}

test "single-row input survives valid tiny height" {
    try expectActiveInputSurvivesResize("single row", 6, 0);
}

test "active hard-newline footer renders normally at height nine" {
    try expectActiveInputSurvivesResize("a\nb", 9, 1);
}

test "active file approval resize preserves request selection and priority projection" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 96, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .deletion, .old_line = 2, .text = "before" },
        .{ .op = .addition, .new_line = 2, .text = "after" },
    };
    try std.testing.expect(try approval.syncRequest(alloc, .{
        .label = "edit_file note.txt",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .preview = .{
                .path = "note.txt",
                .lines = &preview_lines,
                .additions = 1,
                .deletions = 1,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    }));
    approval.decision.choice_index = 2;
    const request_ptr = approval.request.?.label.ptr;

    try h.shell.initViewport(&h.metrics, 4);
    h.shell.owned_top_row = 1;

    for ([_]u16{ 8, 9, 11, 8 }) |height| {
        try h.vt.resize(80, height);
        try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(80, height, 4), true, null);
        h.frame_redraw = true;
        try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
        try h.flush();

        try std.testing.expect(approval.isActive());
        try std.testing.expectEqual(request_ptr, approval.request.?.label.ptr);
        try std.testing.expectEqual(@as(u8, 2), approval.decision.choice_index);
        try expectCommittedFooterContains(&h, "note.txt");
        try expectCommittedFooterContains(&h, "- before");
        try expectCommittedFooterContains(&h, "+ after");
        try expectCommittedFooterContains(&h, "1  Apply once");
        try expectCommittedFooterContains(
            &h,
            "2  Apply + allow workspace file access for this session",
        );
        try expectCommittedFooterContains(&h, "❯ 3  Don't apply");
    }
}

test "double trailing newline renders one blank row before footer" {
    var h = try Harness.init(std.testing.allocator, 80, 22, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 15);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "hello\n\n", true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const hello_row = try findRowContaining(&h, "hello");
    const footer_row = try findFirstDividerRowAfter(&h, hello_row);
    try expectExactlyOneBlankRowBetween(&h, hello_row, footer_row);
}

test "bottom blank assistant row remains visible before footer" {
    var h = try Harness.init(std.testing.allocator, 96, 10, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, "one\ntwo\nthree\nfour\nfive\nsix\n\n");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const tail_row = try findRowContaining(&h, "six");
    const footer_row = try findFirstDividerRowAfter(&h, tail_row);
    try expectExactlyOneBlankRowBetween(&h, tail_row, footer_row);
}

test "dirty assistant repaint preserves reserved footer gap" {
    var h = try Harness.init(std.testing.allocator, 96, 10, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, "one\ntwo\nthree\nfour\nfive\nsix");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, " plus");
    try h.renderTranscriptFrameIfDirty();

    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const tail_row = try findRowContaining(&h, "six plus");
    const footer_row = try findFirstDividerRowAfter(&h, tail_row);
    try expectExactlyOneBlankRowBetween(&h, tail_row, footer_row);
}

test "semantic notice tail keeps one block gap before footer" {
    var h = try Harness.init(std.testing.allocator, 40, 10, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendSemanticNotice(h.alloc, .{ .topic = "system", .tone = .information, .body = "one" });
    _ = try h.shell.appendSemanticNotice(h.alloc, .{ .topic = "system", .tone = .information, .body = "two" });
    _ = try h.shell.appendSemanticNotice(h.alloc, .{ .topic = "system", .tone = .information, .body = "three" });
    _ = try h.shell.appendSemanticNotice(h.alloc, .{ .topic = "system", .tone = .information, .body = "four" });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const content_row = try findRowContaining(&h, "four");
    const footer_row = try findFirstDividerRowAfter(&h, content_row);
    try expectExactlyOneBlankRowBetween(&h, content_row, footer_row);
}

test "tool status update keeps surrounding row geometry stable" {
    var h = try Harness.init(std.testing.allocator, 80, 22, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 12);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "prompt\n\n", true);
    const status_id = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "running tests\n", .unknown_raw);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const before_rows = try firstNonEmptyRows(&h, h.alloc);
    defer h.alloc.free(before_rows);
    const before_status_row = try findRowContaining(&h, "running tests");
    const before_footer_row = try findFirstDividerRowAfter(&h, before_status_row);

    _ = try h.shell.updateRawBytesEntry(h.alloc, status_id, "tests passed\n");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const after_rows = try firstNonEmptyRows(&h, h.alloc);
    defer h.alloc.free(after_rows);
    const after_status_row = try findRowContaining(&h, "tests passed");
    const after_footer_row = try findFirstDividerRowAfter(&h, after_status_row);

    try std.testing.expectEqualSlices(u16, before_rows, after_rows);
    try std.testing.expectEqual(before_status_row, after_status_row);
    try std.testing.expectEqual(before_footer_row, after_footer_row);
}

test "assistant chunking does not change final row geometry" {
    var one = try Harness.init(std.testing.allocator, 60, 24, 4);
    defer one.deinit();
    var many = try Harness.init(std.testing.allocator, 60, 24, 4);
    defer many.deinit();
    var one_input = InputRuntime{};
    defer one_input.deinit(one.alloc);
    var many_input = InputRuntime{};
    defer many_input.deinit(many.alloc);
    var one_approval: approval_prompt.ApprovalPrompt = .{};
    defer one_approval.deinit(one.alloc);
    var many_approval: approval_prompt.ApprovalPrompt = .{};
    defer many_approval.deinit(many.alloc);

    try one.shell.initViewport(&one.metrics, 10);
    try many.shell.initViewport(&many.metrics, 10);

    try one.shell.writeTranscript(one.alloc, &one.metrics, "prompt\n\n", true);
    try many.shell.writeTranscript(many.alloc, &many.metrics, "prompt\n\n", true);

    _ = try one.shell.streamAssistantChunk(one.alloc, &one.metrics, "alpha beta gamma");

    _ = try many.shell.streamAssistantChunk(many.alloc, &many.metrics, "alpha ");
    _ = try many.shell.streamAssistantChunk(many.alloc, &many.metrics, "beta ");
    _ = try many.shell.streamAssistantChunk(many.alloc, &many.metrics, "gamma");

    try one.renderTranscriptFrame();
    try many.renderTranscriptFrame();
    one.frame_redraw = true;
    many.frame_redraw = true;
    try renderTestFooter(&one, &one_input, &one_approval, &one.frame_redraw);
    try renderTestFooter(&many, &many_input, &many_approval, &many.frame_redraw);
    try one.flush();
    try many.flush();

    const one_footer = try findFirstDividerRowAfter(&one, 1);
    const many_footer = try findFirstDividerRowAfter(&many, 1);
    try std.testing.expectEqual(one_footer, many_footer);

    const one_grid = try captureTrimmedGrid(&one, one.alloc);
    defer one.alloc.free(one_grid);
    const many_grid = try captureTrimmedGrid(&many, many.alloc);
    defer many.alloc.free(many_grid);

    try std.testing.expectEqualStrings(one_grid, many_grid);
}

test "streamed markdown lists reflow through shrink and grow" {
    var h = try Harness.init(std.testing.allocator, 20, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(
        h.alloc,
        "- first-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
            "1. second-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
            "  - third-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n",
        &formatted,
    );
    try processor.flush(h.alloc, &formatted);

    const first_line_end = std.mem.findScalar(u8, formatted.items, '\n').? + 1;
    const second_line_end = first_line_end + std.mem.findScalar(u8, formatted.items[first_line_end..], '\n').? + 1;
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items[0..first_line_end]);
    try h.renderTranscriptFrame();
    try h.flush();

    const first_initial = try findRowContaining(&h, "first-");
    try expectRowPrefix(&h, first_initial, "  • first-");
    try expectRowPrefix(&h, first_initial + 1, "    ");

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items[first_line_end..second_line_end]);
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items[second_line_end..]);
    try h.renderTranscriptFrame();
    try h.flush();

    const ordered_initial = try findRowContaining(&h, "second-");
    const nested_initial = try findRowContaining(&h, "third-");
    try std.testing.expect(first_initial < ordered_initial and ordered_initial < nested_initial);
    try expectRowPrefix(&h, ordered_initial, "    1. second-");
    try expectRowPrefix(&h, ordered_initial + 1, "       ");
    try expectRowPrefix(&h, nested_initial, "    • third-");
    try expectRowPrefix(&h, nested_initial + 1, "      ");

    try h.driveResize(15, 40, 4, true);

    const first_narrow = try findRowContaining(&h, "first-");
    const ordered_narrow = try findRowContaining(&h, "second-");
    const nested_narrow = try findRowContaining(&h, "third-");
    try std.testing.expect(first_narrow < ordered_narrow and ordered_narrow < nested_narrow);
    try expectRowPrefix(&h, first_narrow + 1, "    ");
    try expectRowPrefix(&h, ordered_narrow + 1, "       ");
    try expectRowPrefix(&h, nested_narrow + 1, "      ");

    try h.driveResize(26, 40, 4, true);

    const first_wide = try findRowContaining(&h, "first-");
    const ordered_wide = try findRowContaining(&h, "second-");
    const nested_wide = try findRowContaining(&h, "third-");
    try std.testing.expect(first_wide < ordered_wide and ordered_wide < nested_wide);
    try expectRowPrefix(&h, first_wide + 1, "    ");
    try expectRowPrefix(&h, ordered_wide + 1, "       ");
    try expectRowPrefix(&h, nested_wide + 1, "      ");
}

test "streamed ordered list markers stay aligned through shrink and grow" {
    var h = try Harness.init(std.testing.allocator, 24, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(
        h.alloc,
        "8. eight\n" ++
            "9. nine-abcdefghijklmnopqrstuvwxyz\n" ++
            "   - child-abcdefghijklmnopqrstuvwxyz\n" ++
            "10. ten-abcdefghijklmnopqrstuvwxyz\n" ++
            "100. hundred\n",
        &formatted,
    );
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();
    try expectAlignedOrderedList(&h);

    try h.driveResize(17, 40, 4, true);
    try expectAlignedOrderedList(&h);

    try h.driveResize(30, 40, 4, true);
    try expectAlignedOrderedList(&h);
}

/// Checks the list from "streamed ordered list markers stay aligned through
/// shrink and grow": every marker ends in the same column, and each wrapped
/// row starts where its item's text starts.
fn expectAlignedOrderedList(h: *Harness) !void {
    const eight = try findRowContaining(h, "eight");
    const nine = try findRowContaining(h, "nine-");
    const child = try findRowContaining(h, "child-");
    const ten = try findRowContaining(h, "ten-");
    const hundred = try findRowContaining(h, "hundred");
    try std.testing.expect(eight < nine and nine < child and child < ten and ten < hundred);
    try expectRowPrefix(h, eight, "    8. eight");
    try expectRowPrefix(h, nine, "    9. nine-");
    try expectRowPrefix(h, child, "       \xe2\x80\xa2 child-");
    try expectRowPrefix(h, ten, "   10. ten-");
    try expectRowPrefix(h, hundred, "  100. hundred");

    for ([_][3]u16{ .{ nine, child, 7 }, .{ child, ten, 9 }, .{ ten, hundred, 7 } }) |item| {
        try std.testing.expect(item[1] - item[0] > 1);
        var row = item[0] + 1;
        while (row < item[1]) : (row += 1) {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(h.alloc);
            try h.vt.rowText(row, &text);
            const indent = text.items.len - std.mem.trimStart(u8, text.items, " ").len;
            try std.testing.expectEqual(@as(usize, item[2]), indent);
        }
    }
}

test "streamed longer code fence keeps inner fences inside the block" {
    var h = try Harness.init(std.testing.allocator, 40, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(
        h.alloc,
        "````md\n```zig\nconst inner = 1;\n```\n````\nafter the block\n",
        &formatted,
    );
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const open_row = try findRowContaining(&h, "```zig");
    try expectRowPrefix(&h, open_row, "  │ ```zig");
    try expectRowPrefix(&h, open_row + 1, "  │ const inner = 1;");
    try expectRowPrefix(&h, open_row + 2, "  │ ```");
    try expectRowPrefix(&h, open_row + 3, "  after the block");
    try expectGridNotContains(&h, "````");

    try h.driveResize(24, 40, 4, true);
    const narrow_row = try findRowContaining(&h, "```zig");
    try expectRowPrefix(&h, narrow_row, "  │ ```zig");
    try expectRowPrefix(&h, narrow_row + 2, "  │ ```");
    try expectGridNotContains(&h, "````");
}

test "streamed tab indented fence closes and releases the following prose" {
    var h = try Harness.init(std.testing.allocator, 40, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(h.alloc, "1. item\n\t```sh\n\tls\n\t```\n\tprose after\n", &formatted);
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const code_row = try findRowContaining(&h, "ls");
    try expectRowPrefix(&h, code_row, "  │ ls");
    const prose_row = try findRowContaining(&h, "prose after");
    try std.testing.expect(prose_row > code_row);
    var prose_text: std.ArrayList(u8) = .empty;
    defer prose_text.deinit(h.alloc);
    try h.vt.rowText(prose_row, &prose_text);
    const prose_index = std.mem.find(u8, prose_text.items, "prose after") orelse return error.TestMissingProse;
    const prose_cell = h.vt.cellAt(prose_row, @intCast(prose_index + 1)) orelse return error.TestMissingCell;
    try std.testing.expect(prose_cell.codepoint == 'p' and prose_cell.style.eql(.{}));
    try expectGridNotContains(&h, "│ ```");
    try expectGridNotContains(&h, "│ prose");
}

test "streamed plus and paren list markers wrap under their text" {
    var h = try Harness.init(std.testing.allocator, 20, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(
        h.alloc,
        "+ plus-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
            "1) paren-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n",
        &formatted,
    );
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const plus_row = try findRowContaining(&h, "plus-");
    try expectRowPrefix(&h, plus_row, "  • plus-");
    try expectRowPrefix(&h, plus_row + 1, "    ");
    try expectGridNotContains(&h, "+ plus");

    const paren_row = try findRowContaining(&h, "paren-");
    try expectRowPrefix(&h, paren_row, "    1) paren-");
    try expectRowPrefix(&h, paren_row + 1, "       ");

    try h.driveResize(14, 40, 4, true);
    const plus_narrow = try findRowContaining(&h, "plus-");
    const paren_narrow = try findRowContaining(&h, "paren-");
    try expectRowPrefix(&h, plus_narrow + 1, "    ");
    try expectRowPrefix(&h, paren_narrow + 1, "       ");
}

test "streamed blockquote keeps heading and bullet styling inside the quote" {
    var h = try Harness.init(std.testing.allocator, 40, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(h.alloc, "> ## Quoted note\n> - quoted item\n", &formatted);
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const heading_row = try findRowContaining(&h, "Quoted note");
    try expectRowPrefix(&h, heading_row, "  │ Quoted note");
    const heading_cell = h.vt.cellAt(heading_row, 5) orelse return error.TestMissingHeadingCell;
    try std.testing.expect(heading_cell.style.flags.bold);
    try expectGridNotContains(&h, "## Quoted");

    const item_row = try findRowContaining(&h, "quoted item");
    try expectRowPrefix(&h, item_row, "  │ • quoted item");
    try expectGridNotContains(&h, "- quoted");
}

test "streamed markdown definitions reflow through shrink and grow" {
    const Capture = struct {
        fn deliver(_: *anyopaque, _: *std.ArrayList(u8)) !void {}
    };

    var h = try Harness.init(std.testing.allocator, 20, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    var capture: u8 = 0;
    var completion = assistant_presentation.ThematicRuleCompletion{
        .ctx = &capture,
        .deliver = Capture.deliver,
    };
    try processor.pushWithCompletions(
        h.alloc,
        "Status\n: first-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n",
        &formatted,
        .{ .thematic_rule = &completion },
    );
    try processor.flushWithCompletions(h.alloc, &formatted, .{ .thematic_rule = &completion });

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const initial = try findRowContaining(&h, "first-");
    try expectRowPrefix(&h, initial, "    first-");
    try expectRowPrefix(&h, initial + 1, "    ");

    try h.driveResize(15, 40, 4, true);

    const narrow = try findRowContaining(&h, "first-");
    try expectRowPrefix(&h, narrow, "    first-");
    try expectRowPrefix(&h, narrow + 1, "    ");

    try h.driveResize(26, 40, 4, true);

    const wide = try findRowContaining(&h, "first-");
    try expectRowPrefix(&h, wide, "    first-");
    try expectRowPrefix(&h, wide + 1, "    ");
}

test "streamed markdown footnotes reflow through shrink and grow" {
    var h = try Harness.init(std.testing.allocator, 20, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(
        h.alloc,
        "The cache is scoped to this request.[^cache]\n" ++
            "[^cache]: first-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n",
        &formatted,
    );
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const initial = try findRowContaining(&h, "first-");
    try expectRowPrefix(&h, initial, "  [1] first-");
    try expectRowPrefix(&h, initial + 1, "      ");

    try h.driveResize(15, 40, 4, true);

    const narrow = try findRowContaining(&h, "first-");
    try expectRowPrefix(&h, narrow, "  [1] first-");
    try expectRowPrefix(&h, narrow + 1, "      ");

    try h.driveResize(26, 40, 4, true);

    const wide = try findRowContaining(&h, "first-");
    try expectRowPrefix(&h, wide, "  [1] first-");
    try expectRowPrefix(&h, wide + 1, "      ");
}

test "paced footnote marker reflows after its following chunk" {
    var h = try Harness.init(std.testing.allocator, 32, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    _ = try h.shell.streamAssistantChunk(
        h.alloc,
        &h.metrics,
        "Forward reference.\n\n\x1b[2m[2] ",
    );
    try h.renderTranscriptFrame();
    try h.flush();

    _ = try h.shell.streamAssistantChunk(
        h.alloc,
        &h.metrics,
        "\x1b[0m\x1b[2mThis definition appears before its reference and ends with FOOTNOTE_DONE.\x1b[22m",
    );
    try h.renderTranscriptFrame();
    try h.flush();

    const marker = try findRowContaining(&h, "This definition appears");
    try expectRowPrefix(&h, marker, "  [2] This definition appears");
    try expectRowPrefix(&h, marker + 1, "      before its reference");
}

test "streamed markdown task lists reflow through shrink and grow" {
    var h = try Harness.init(std.testing.allocator, 20, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(
        h.alloc,
        "- [ ] first-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
            "1. [x] completed-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
            "  - [X] nested-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n",
        &formatted,
    );
    try processor.flush(h.alloc, &formatted);

    const first_line_end = std.mem.findScalar(u8, formatted.items, '\n').? + 1;
    const second_line_end = first_line_end + std.mem.findScalar(u8, formatted.items[first_line_end..], '\n').? + 1;
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items[0..first_line_end]);
    try h.renderTranscriptFrame();
    try h.flush();

    const first_initial = try findRowContaining(&h, "first-");
    try expectRowPrefix(&h, first_initial, "  \xe2\x98\x90 first-");
    try expectRowPrefix(&h, first_initial + 1, "    ");

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items[first_line_end..second_line_end]);
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items[second_line_end..]);
    try h.renderTranscriptFrame();
    try h.flush();

    const completed_initial = try findRowContaining(&h, "1. \xe2\x9c\x93");
    const nested_initial = try findRowContaining(&h, "nested-");
    try std.testing.expect(first_initial < completed_initial and completed_initial < nested_initial);
    try expectRowPrefix(&h, completed_initial + 1, "         ");
    try expectRowPrefix(&h, nested_initial + 1, "      ");
    try expectGridNotContains(&h, "[ ]");
    try expectGridNotContains(&h, "[x]");
    try expectGridNotContains(&h, "[X]");

    const completed_marker = h.vt.cellAt(completed_initial, 8) orelse return error.TestMissingTaskMarker;
    try std.testing.expectEqual(@as(u21, '\u{2713}'), completed_marker.codepoint);
    try std.testing.expect(completed_marker.style.fg.eql(.{ .indexed = 252 }));
    const completed_body = h.vt.cellAt(completed_initial, 10) orelse return error.TestMissingTaskBody;
    try std.testing.expectEqual(@as(u21, 'c'), completed_body.codepoint);
    try std.testing.expect(completed_body.style.eql(.{}));

    try h.driveResize(15, 40, 4, true);

    const first_narrow = try findRowContaining(&h, "first-");
    const completed_narrow = try findRowContaining(&h, "1. \xe2\x9c\x93");
    const nested_narrow = try findRowContaining(&h, "nested-");
    try std.testing.expect(first_narrow < completed_narrow and completed_narrow < nested_narrow);
    try expectRowPrefix(&h, first_narrow + 1, "    ");
    try expectRowPrefix(&h, completed_narrow + 1, "         ");
    try expectRowPrefix(&h, nested_narrow + 1, "      ");

    const completed_narrow_marker = h.vt.cellAt(completed_narrow, 8) orelse return error.TestMissingTaskMarker;
    try std.testing.expect(completed_narrow_marker.style.fg.eql(.{ .indexed = 252 }));
    const completed_narrow_body = h.vt.cellAt(completed_narrow, 10) orelse return error.TestMissingTaskBody;
    try std.testing.expectEqual(@as(u21, 'c'), completed_narrow_body.codepoint);
    try std.testing.expect(completed_narrow_body.style.eql(.{}));

    try h.driveResize(26, 40, 4, true);

    const first_wide = try findRowContaining(&h, "first-");
    const completed_wide = try findRowContaining(&h, "1. \xe2\x9c\x93");
    const nested_wide = try findRowContaining(&h, "nested-");
    try std.testing.expect(first_wide < completed_wide and completed_wide < nested_wide);
    try expectRowPrefix(&h, first_wide + 1, "    ");
    try expectRowPrefix(&h, completed_wide + 1, "         ");
    try expectRowPrefix(&h, nested_wide + 1, "      ");

    const completed_wide_marker = h.vt.cellAt(completed_wide, 8) orelse return error.TestMissingTaskMarker;
    try std.testing.expect(completed_wide_marker.style.fg.eql(.{ .indexed = 252 }));
    const completed_wide_body = h.vt.cellAt(completed_wide, 10) orelse return error.TestMissingTaskBody;
    try std.testing.expectEqual(@as(u21, 'c'), completed_wide_body.codepoint);
    try std.testing.expect(completed_wide_body.style.eql(.{}));
}

test "streamed depth-three markdown blockquotes reflow through shrink and grow" {
    var h = try Harness.init(std.testing.allocator, 20, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);
    var frame_redraw = true;

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(
        h.alloc,
        "> > > first-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
            "lazy-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n",
        &formatted,
    );
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const initial = try findRowContaining(&h, "first-");
    const initial_lazy = try findRowContaining(&h, "lazy-");
    try expectRowPrefix(&h, initial, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 first-");
    try expectRowPrefix(&h, initial + 1, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 ");
    try expectRowPrefix(&h, initial_lazy, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 lazy-");
    try expectRowPrefix(&h, initial_lazy + 1, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 ");
    try expectGridNotContains(&h, "> > > first-");

    try h.driveResize(15, 40, 4, true);

    const narrow = try findRowContaining(&h, "first-");
    const narrow_lazy = try findRowContaining(&h, "lazy-");
    try expectRowPrefix(&h, narrow, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 first-");
    try expectRowPrefix(&h, narrow + 1, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 ");
    try expectRowPrefix(&h, narrow_lazy, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 lazy-");
    try expectRowPrefix(&h, narrow_lazy + 1, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 ");

    try h.driveResize(26, 40, 4, true);

    const wide = try findRowContaining(&h, "first-");
    const wide_lazy = try findRowContaining(&h, "lazy-");
    try expectRowPrefix(&h, wide, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 first-");
    try expectRowPrefix(&h, wide + 1, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 ");
    try expectRowPrefix(&h, wide_lazy, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 lazy-");
    try expectRowPrefix(&h, wide_lazy + 1, "  \xe2\x94\x82 \xe2\x94\x82 \xe2\x94\x82 ");

    try renderTestFooter(&h, &input, &approval, &frame_redraw);
    try h.flush();
    _ = try findFirstDividerRowAfter(&h, wide);
}

test "streamed H1 keeps bold underline through shrink and grow" {
    var h = try Harness.init(std.testing.allocator, 30, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(
        h.alloc,
        "# Heading alpha beta gamma delta epsilon zeta\n",
        &formatted,
    );

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const initial = try findRowContaining(&h, "Heading");
    const initial_cell = h.vt.cellAt(initial, 3) orelse return error.TestMissingHeadingCell;
    try std.testing.expect(initial_cell.style.flags.bold);
    try std.testing.expect(initial_cell.style.flags.underline);
    try expectGridNotContains(&h, "# Heading");

    try h.driveResize(12, 40, 4, true);
    const narrow = try findRowContaining(&h, "Heading");
    const narrow_cell = h.vt.cellAt(narrow, 3) orelse return error.TestMissingHeadingCell;
    try std.testing.expect(narrow_cell.style.flags.bold);
    try std.testing.expect(narrow_cell.style.flags.underline);

    try h.driveResize(30, 40, 4, true);
    const wide = try findRowContaining(&h, "Heading");
    const wide_cell = h.vt.cellAt(wide, 3) orelse return error.TestMissingHeadingCell;
    try std.testing.expect(wide_cell.style.flags.bold);
    try std.testing.expect(wide_cell.style.flags.underline);
}

/// Streams plain lines that fill the screen, then `span_line`, in pieces of
/// a few bytes until just after `cut_after` inside its span, so the frame
/// ends with the span open. One piece then closes the span, ends the line,
/// and adds a plain line, so that append starts inside the span and the
/// stream scrolls; the rest goes in small pieces, so later frames scroll
/// past it. After each frame, every row that shows a plain line must draw
/// with no style and no link: the span's style belongs only to its row.
fn expectStreamedSpanLeavesPlainRowsPlain(span_line: []const u8, cut_after: []const u8) !void {
    const piece_bytes = 5;
    const plain_line_count = 16;
    const tail_line_count = 6;
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    for (0..plain_line_count) |index| try source.print(alloc, "- plain {d}\n", .{index});
    try source.print(alloc, "\n{s}\n\n", .{span_line});
    for (0..tail_line_count) |index| try source.print(alloc, "- plain tail {d}\n", .{index});
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(alloc);
    try processor.push(alloc, source.items, &formatted);
    try processor.flush(alloc, &formatted);
    const cut_start = std.mem.find(u8, formatted.items, cut_after) orelse return error.TestMissingCut;
    const cut = cut_start + cut_after.len;
    const first_tail_line = "plain tail 0";
    const first_tail_start = std.mem.findPos(u8, formatted.items, cut, first_tail_line) orelse return error.TestMissingTail;
    const span_piece_end = first_tail_start + first_tail_line.len;

    var start: usize = 0;
    var plain_rows_checked: usize = 0;
    while (start < formatted.items.len) {
        const end = if (start < cut)
            nextPieceEnd(formatted.items, start, @min(start + piece_bytes, cut))
        else if (start < span_piece_end)
            span_piece_end
        else
            nextPieceEnd(formatted.items, start, @min(start + piece_bytes, formatted.items.len));
        _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, formatted.items[start..end]);
        try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
        try h.flush();
        start = end;
        plain_rows_checked += try expectPlainRowsUnstyled(&h);
    }
    try std.testing.expect(plain_rows_checked > 0);
}

/// `wanted`, moved past any escape sequence or UTF-8 sequence it would cut,
/// as a model's stream never cuts either.
fn nextPieceEnd(bytes: []const u8, start: usize, wanted: usize) usize {
    var end = wanted;
    var scan = start;
    while (scan < end) {
        if (bytes[scan] == 0x1b) {
            scan = display_width.ansiSequenceEnd(bytes, scan);
            end = @max(end, scan);
        } else scan += 1;
    }
    while (end < bytes.len and bytes[end] & 0xc0 == 0x80) end += 1;
    return end;
}

/// Fails when a row that shows a plain list item has a cell with a style or
/// a link in its gutter or from its text to the row's end; only its bullet
/// is dim. Returns how many such rows it checked.
fn expectPlainRowsUnstyled(h: *Harness) !usize {
    const gutter_cols = 2;
    var checked: usize = 0;
    var row: u16 = 1;
    while (row <= h.shell.layout.content_bottom) : (row += 1) {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(h.alloc);
        try h.vt.rowTextTrimmed(row, &text);
        const text_start = std.mem.find(u8, text.items, "plain ") orelse continue;
        checked += 1;
        const text_col: u16 = @intCast(display_width.visibleWidth(text.items[0..text_start]) + 1);
        var col: u16 = 1;
        while (col <= h.vt.cols) : (col += 1) {
            if (col > gutter_cols and col < text_col) continue;
            const cell = h.vt.cellAt(row, col) orelse return error.TestMissingCell;
            errdefer std.debug.print("row {d} col {d} \"{s}\" drew with another row's style\n", .{ row, col, text.items });
            try std.testing.expect(cell.style.eql(.{}));
        }
    }
    return checked;
}

test "a heading streamed on a full screen leaves the plain rows above it without underline" {
    try expectStreamedSpanLeavesPlainRowsPlain("### Short heading", "Short he");
}

test "bold text streamed on a full screen leaves the plain rows above it without bold" {
    try expectStreamedSpanLeavesPlainRowsPlain("1. **Bold *and italic* span.** Then.", "and ita");
}

test "a link streamed on a full screen leaves the plain rows above it without its style or link" {
    try expectStreamedSpanLeavesPlainRowsPlain("See [the doc](https://example.com/doc) end.", "the d");
}

test "streamed link with parenthesized destination keeps the full URL" {
    var h = try Harness.init(std.testing.allocator, 40, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(
        h.alloc,
        "See [wiki](https://en.wikipedia.org/wiki/Foo_(bar) \"Foo\") tail\n",
        &formatted,
    );
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const row = try findRowContaining(&h, "wiki");
    try expectRowTrimmedEquals(&h, row, "  See wiki tail");
    const link_cell = h.vt.cellAt(row, 7) orelse return error.TestMissingLinkCell;
    try std.testing.expect(link_cell.style.flags.underline);
    try std.testing.expectEqualStrings(
        "https://en.wikipedia.org/wiki/Foo_(bar)",
        h.vt.hyperlinkUrl(link_cell.style.hyperlink_id) orelse return error.TestMissingHyperlink,
    );
    const tail_cell = h.vt.cellAt(row, 13) orelse return error.TestMissingTailCell;
    try std.testing.expect(tail_cell.style.eql(.{}));
}

test "streamed double backtick span and entities render as plain characters" {
    var h = try Harness.init(std.testing.allocator, 40, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(h.alloc, "Use ``a ` b`` for &lt;x&gt; &amp; y\n", &formatted);
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const row = try findRowContaining(&h, "Use ");
    try expectRowTrimmedEquals(&h, row, "  Use a ` b for <x> & y");
    const code_cell = h.vt.cellAt(row, 7) orelse return error.TestMissingInlineCodeCell;
    try std.testing.expect(code_cell.style.fg.eql(.{ .indexed = 255 }));
    const inner_tick = h.vt.cellAt(row, 9) orelse return error.TestMissingInlineCodeCell;
    try std.testing.expect(inner_tick.style.fg.eql(.{ .indexed = 255 }));
    const prose_cell = h.vt.cellAt(row, 17) orelse return error.TestMissingProseCell;
    try std.testing.expect(prose_cell.style.eql(.{}));
    try expectGridNotContains(&h, "``");
    try expectGridNotContains(&h, "&amp;");
}

test "streamed control character entity cannot erase transcript cells" {
    var h = try Harness.init(std.testing.allocator, 40, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(h.alloc, "keep x&#27;[2Ky and &#x9b;2J end\n", &formatted);
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const row = try findRowContaining(&h, "keep x");
    try expectRowTrimmedEquals(&h, row, "  keep x&#27;[2Ky and &#x9b;2J end");
}

test "streamed unmatched emphasis markers stay literal and unstyled" {
    var h = try Harness.init(std.testing.allocator, 40, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(h.alloc, "*not a list item\n**bold** then **open tail\nrun `zig build\n", &formatted);
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const star_row = try findRowContaining(&h, "not a list");
    try expectRowTrimmedEquals(&h, star_row, "  *not a list item");
    const star_cell = h.vt.cellAt(star_row, 4) orelse return error.TestMissingCell;
    try std.testing.expect(star_cell.codepoint == 'n' and star_cell.style.eql(.{}));

    const bold_row = try findRowContaining(&h, "then");
    try expectRowTrimmedEquals(&h, bold_row, "  bold then **open tail");
    const bold_cell = h.vt.cellAt(bold_row, 3) orelse return error.TestMissingCell;
    try std.testing.expect(bold_cell.codepoint == 'b' and bold_cell.style.flags.bold);
    const open_cell = h.vt.cellAt(bold_row, 15) orelse return error.TestMissingCell;
    try std.testing.expect(open_cell.codepoint == 'o' and open_cell.style.eql(.{}));

    const code_row = try findRowContaining(&h, "zig build");
    try expectRowTrimmedEquals(&h, code_row, "  run `zig build");
    const code_cell = h.vt.cellAt(code_row, 8) orelse return error.TestMissingCell;
    try std.testing.expect(code_cell.codepoint == 'z' and code_cell.style.eql(.{}));
}

test "streamed nested and mixed emphasis pairs resolve on the grid" {
    var h = try Harness.init(std.testing.allocator, 60, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var formatted: std.ArrayList(u8) = .empty;
    defer formatted.deinit(h.alloc);
    try processor.push(h.alloc, "See _a ``b`c`` d_ end\n***both*** and **** literal **x**\nSee *italic** plain\n", &formatted);
    try processor.flush(h.alloc, &formatted);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
    try h.renderTranscriptFrame();
    try h.flush();

    const under_row = try findRowContaining(&h, "See a");
    try expectRowTrimmedEquals(&h, under_row, "  See a b`c d end");
    const a_cell = h.vt.cellAt(under_row, 7) orelse return error.TestMissingCell;
    try std.testing.expect(a_cell.codepoint == 'a' and a_cell.style.flags.italic);
    const tick_cell = h.vt.cellAt(under_row, 10) orelse return error.TestMissingCell;
    try std.testing.expect(tick_cell.codepoint == '`' and tick_cell.style.fg.eql(.{ .indexed = 255 }));
    const d_cell = h.vt.cellAt(under_row, 13) orelse return error.TestMissingCell;
    try std.testing.expect(d_cell.codepoint == 'd' and d_cell.style.flags.italic);
    const end_cell = h.vt.cellAt(under_row, 15) orelse return error.TestMissingCell;
    try std.testing.expect(end_cell.codepoint == 'e' and end_cell.style.eql(.{}));

    const both_row = try findRowContaining(&h, "both and");
    try expectRowTrimmedEquals(&h, both_row, "  both and **** literal x");
    const both_cell = h.vt.cellAt(both_row, 3) orelse return error.TestMissingCell;
    try std.testing.expect(both_cell.codepoint == 'b' and both_cell.style.flags.bold and both_cell.style.flags.italic);
    const stars_cell = h.vt.cellAt(both_row, 12) orelse return error.TestMissingCell;
    try std.testing.expect(stars_cell.codepoint == '*' and stars_cell.style.eql(.{}));
    const x_cell = h.vt.cellAt(both_row, 25) orelse return error.TestMissingCell;
    try std.testing.expect(x_cell.codepoint == 'x' and x_cell.style.flags.bold and !x_cell.style.flags.italic);

    const plain_row = try findRowContaining(&h, "plain");
    try expectRowTrimmedEquals(&h, plain_row, "  See italic* plain");
    const italic_cell = h.vt.cellAt(plain_row, 7) orelse return error.TestMissingCell;
    try std.testing.expect(italic_cell.codepoint == 'i' and italic_cell.style.flags.italic);
    const plain_cell = h.vt.cellAt(plain_row, 15) orelse return error.TestMissingCell;
    try std.testing.expect(plain_cell.codepoint == 'p' and plain_cell.style.eql(.{}));
}

test "streamed inline code color survives shrink and grow" {
    const cases = [_]struct { light: bool, fg: u8 }{
        .{ .light = false, .fg = 255 },
        .{ .light = true, .fg = 235 },
    };
    defer assistant_presentation.applyTheme(shared_theme.builtin(false));

    for (cases) |case| {
        assistant_presentation.applyTheme(shared_theme.builtin(case.light));

        var h = try Harness.init(std.testing.allocator, 40, 40, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(h.alloc);
        var formatted: std.ArrayList(u8) = .empty;
        defer formatted.deinit(h.alloc);
        try processor.push(h.alloc, "`inline code spans multiple rows` Q\n", &formatted);

        _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, formatted.items);
        try h.renderTranscriptFrame();
        try h.flush();

        var code_row = try findRowContaining(&h, "inline code spans multiple rows Q");
        var code_cell = h.vt.cellAt(code_row, 3) orelse return error.TestMissingInlineCodeCell;
        try std.testing.expect(code_cell.style.fg.eql(.{ .indexed = case.fg }));
        try std.testing.expect(code_cell.style.bg.eql(.default));
        try expectMarkerPlain(&h, 'Q');

        try h.driveResize(12, 40, 4, true);
        code_row = try findRowContaining(&h, "inline");
        code_cell = h.vt.cellAt(code_row, 3) orelse return error.TestMissingInlineCodeCell;
        try std.testing.expect(code_cell.style.fg.eql(.{ .indexed = case.fg }));
        try std.testing.expect(code_cell.style.bg.eql(.default));
        try expectMarkerPlain(&h, 'Q');

        try h.driveResize(40, 40, 4, true);
        code_row = try findRowContaining(&h, "inline code spans multiple rows Q");
        code_cell = h.vt.cellAt(code_row, 3) orelse return error.TestMissingInlineCodeCell;
        try std.testing.expect(code_cell.style.fg.eql(.{ .indexed = case.fg }));
        try std.testing.expect(code_cell.style.bg.eql(.default));
        try expectMarkerPlain(&h, 'Q');
    }
}

test "semantic code block colors source and keeps current footer rail styled through resize" {
    var h = try Harness.init(std.testing.allocator, 40, 40, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);
    var frame_redraw = true;
    try h.shell.initViewport(&h.metrics, 1);

    {
        var block = assistant_presentation.CodeBlockPayload{
            .language = try h.alloc.dupe(u8, ""),
            .code = try h.alloc.dupe(u8, "const hook = await resumeHook(token, { cleanup: true } as CleanupSignal);\n"),
        };
        errdefer block.deinit(h.alloc);
        _ = try h.shell.appendAssistantCodeBlockOwned(h.alloc, block);
    }
    {
        var block = assistant_presentation.CodeBlockPayload{
            .language = try h.alloc.dupe(u8, "python"),
            .code = try h.alloc.dupe(u8, "def ready():\n    return True\n"),
        };
        errdefer block.deinit(h.alloc);
        _ = try h.shell.appendAssistantCodeBlockOwned(h.alloc, block);
    }
    try h.renderTranscriptFrame();
    try renderTestFooter(&h, &input, &approval, &frame_redraw);
    try h.flush();

    var code_row = try findRowContaining(&h, "const hook");
    var code_cell = h.vt.cellAt(code_row, 3) orelse return error.TestMissingCodeCell;
    try std.testing.expectEqual(@as(u21, 'c'), code_cell.codepoint);
    try std.testing.expect(code_cell.style.fg.eql(.{ .indexed = 252 }));
    var python_row = try findRowContaining(&h, "def ready");
    var python_cell = h.vt.cellAt(python_row, 3) orelse return error.TestMissingCodeCell;
    try std.testing.expectEqual(@as(u21, 'd'), python_cell.codepoint);
    try std.testing.expect(python_cell.style.fg.eql(.{ .indexed = 252 }));
    const initial_footer = try findFirstDividerRowAfter(&h, code_row);
    const initial_footer_cell = h.vt.cellAt(initial_footer, 1) orelse return error.TestMissingFooterCell;
    try std.testing.expectEqual(@as(u21, '┃'), initial_footer_cell.codepoint);
    try std.testing.expect(initial_footer_cell.style.fg.eql(.{ .indexed = 255 }));

    try h.driveResize(20, 40, 4, true);
    frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &frame_redraw);
    try h.flush();

    code_row = try findRowContaining(&h, "const hook");
    code_cell = h.vt.cellAt(code_row, 3) orelse return error.TestMissingCodeCell;
    try std.testing.expectEqual(@as(u21, 'c'), code_cell.codepoint);
    try std.testing.expect(code_cell.style.fg.eql(.{ .indexed = 252 }));
    python_row = try findRowContaining(&h, "def ready");
    python_cell = h.vt.cellAt(python_row, 3) orelse return error.TestMissingCodeCell;
    try std.testing.expectEqual(@as(u21, 'd'), python_cell.codepoint);
    try std.testing.expect(python_cell.style.fg.eql(.{ .indexed = 252 }));
    const resized_footer = try findFirstDividerRowAfter(&h, code_row);
    const resized_footer_cell = h.vt.cellAt(resized_footer, 1) orelse return error.TestMissingFooterCell;
    try std.testing.expectEqual(@as(u21, '┃'), resized_footer_cell.codepoint);
    try std.testing.expect(resized_footer_cell.style.fg.eql(.{ .indexed = 255 }));
}

test "semantic code block keeps readable light theme colors through resize" {
    var h = try Harness.init(std.testing.allocator, 40, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    h.shell.setCommandOutputRenderPolicy(.{ .code_highlight_theme = .light });

    {
        var block = assistant_presentation.CodeBlockPayload{
            .language = try h.alloc.dupe(u8, "zig"),
            .code = try h.alloc.dupe(u8, "const value = \"ready\"; // comment\n"),
        };
        errdefer block.deinit(h.alloc);
        _ = try h.shell.appendAssistantCodeBlockOwned(h.alloc, block);
    }
    try h.renderTranscriptFrame();
    try h.flush();

    var code_row = try findRowContaining(&h, "const value");
    var keyword_cell = h.vt.cellAt(code_row, 3) orelse return error.TestMissingCodeCell;
    try std.testing.expectEqual(@as(u21, 'c'), keyword_cell.codepoint);
    try std.testing.expect(keyword_cell.style.fg.eql(.{ .indexed = 238 }));

    try h.driveResize(20, 40, 4, true);
    code_row = try findRowContaining(&h, "const value");
    keyword_cell = h.vt.cellAt(code_row, 3) orelse return error.TestMissingCodeCell;
    try std.testing.expectEqual(@as(u21, 'c'), keyword_cell.codepoint);
    try std.testing.expect(keyword_cell.style.fg.eql(.{ .indexed = 238 }));
}

test "semantic code block keeps solid rules while source reflows" {
    var h = try Harness.init(std.testing.allocator, 44, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    {
        var block = assistant_presentation.CodeBlockPayload{
            .language = try h.alloc.dupe(u8, "text"),
            .code = try h.alloc.dupe(
                u8,
                "    ┌────────────────────────────────┐\n" ++
                    "    │ ROOT                           │\n" ++
                    "    └────────────────────────────────┘\n",
            ),
        };
        errdefer block.deinit(h.alloc);
        _ = try h.shell.appendAssistantCodeBlockOwned(h.alloc, block);
    }
    try h.renderTranscriptFrame();
    try h.flush();
    try expectGridContains(&h, "─ text");

    try h.driveResize(40, 40, 4, true);
    try expectGridContains(&h, "─ text");
    const first_source_row = try findRowContaining(&h, "┌────────────────────────────────┐");
    try expectRowTrimmedEquals(&h, first_source_row, "      ┌────────────────────────────────┐");
    try expectRowTrimmedEquals(&h, first_source_row + 1, "      │ ROOT                           │");
    try expectRowTrimmedEquals(&h, first_source_row + 2, "      └────────────────────────────────┘");

    try h.driveResize(39, 40, 4, true);
    try expectGridContains(&h, "─ text");

    try h.driveResize(44, 40, 4, true);
    try expectGridContains(&h, "─ text");
}

test "streamed paragraphs keep words together through shrink and grow" {
    var h = try Harness.init(std.testing.allocator, 32, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, "alpha beta gamma delta epsilon");
    try h.renderTranscriptFrame();
    try h.flush();
    _ = try findRowContaining(&h, "alpha beta gamma delta epsilon");

    try h.driveResize(16, 24, 4, true);
    const narrow_first = try findRowContaining(&h, "alpha beta");
    try expectRowPrefix(&h, narrow_first + 1, "  gamma");

    try h.driveResize(32, 24, 4, true);
    _ = try findRowContaining(&h, "alpha beta gamma delta epsilon");
}

fn applyProvisionalTail(h: *Harness, processor: *const assistant_presentation.MarkdownProcessor) !void {
    var events: std.ArrayList(assistant_presentation.Event) = .empty;
    defer events.deinit(h.alloc);
    const policy: assistant_presentation.OpenLinePreview = if (h.shell.tail_last_line == .open) .decided else .live;
    _ = try processor.renderProvisionalWithPolicy(h.alloc, &events, policy);
    const id = h.shell.stageAssistantTailUpdate(h.alloc, .replace, &.{}, try events.toOwnedSlice(h.alloc));
    h.shell.applyStagedAssistantTail(h.alloc, id);
}

fn countRowsContaining(h: *Harness, needle: []const u8) !usize {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    var count: usize = 0;
    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(row, &buf);
        if (std.mem.find(u8, buf.items, needle) != null) count += 1;
    }
    return count;
}

test "a provisional tail draws an open bold run formatted before the line ends" {
    var h = try Harness.init(std.testing.allocator, 40, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(h.alloc);
    try processor.push(h.alloc, "Streaming **bold", &committed);
    try std.testing.expectEqual(@as(usize, 0), committed.items.len);

    try applyProvisionalTail(&h, &processor);
    try h.renderTranscriptFrame();
    try h.flush();
    // An open bold run previews bold immediately without exposing raw markers.
    const open_row = try findRowContaining(&h, "Streaming bold");
    try expectRowTrimmedEquals(&h, open_row, "  Streaming bold");
    {
        var open_buf: std.ArrayList(u8) = .empty;
        defer open_buf.deinit(h.alloc);
        try h.vt.rowText(open_row, &open_buf);
        try std.testing.expect(std.mem.find(u8, open_buf.items, "**") == null);
        const open_bold_index = std.mem.find(u8, open_buf.items, "bold") orelse return error.TestMissingBoldWord;
        const open_bold_cell = h.vt.cellAt(open_row, @intCast(open_bold_index + 1)) orelse return error.TestMissingCell;
        try std.testing.expect(open_bold_cell.codepoint == 'b' and open_bold_cell.style.flags.bold);
    }

    try processor.push(h.alloc, "** run and more", &committed);
    try std.testing.expectEqual(@as(usize, 0), committed.items.len);
    try applyProvisionalTail(&h, &processor);
    try h.renderTranscriptFrame();
    try h.flush();

    const row = try findRowContaining(&h, "Streaming bold run and more");
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    try h.vt.rowText(row, &buf);
    try std.testing.expect(std.mem.find(u8, buf.items, "**") == null);
    const bold_index = std.mem.find(u8, buf.items, "bold") orelse return error.TestMissingBoldWord;
    const bold_cell = h.vt.cellAt(row, @intCast(bold_index + 1)) orelse return error.TestMissingCell;
    try std.testing.expect(bold_cell.codepoint == 'b' and bold_cell.style.flags.bold);
    const plain_index = std.mem.find(u8, buf.items, "Streaming") orelse return error.TestMissingPlainWord;
    const plain_cell = h.vt.cellAt(row, @intCast(plain_index + 1)) orelse return error.TestMissingCell;
    try std.testing.expect(plain_cell.codepoint == 'S' and plain_cell.style.eql(.{}));
}

test "a cancelled tail freezes into the same bold row it showed" {
    var h = try Harness.init(std.testing.allocator, 40, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(h.alloc);
    try processor.push(h.alloc, "Streaming **bold** run and more", &committed);

    try applyProvisionalTail(&h, &processor);
    try h.renderTranscriptFrame();
    try h.flush();
    const shown_row = try findRowContaining(&h, "Streaming bold");
    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(h.alloc);
    try h.vt.rowText(shown_row, &shown);

    try h.shell.freezeAssistantTail(h.alloc, "cancel");
    try std.testing.expectEqual(@as(usize, 0), h.shell.assistant_tail.items.len);
    try h.renderTranscriptFrame();
    try h.flush();

    const frozen_row = try findRowContaining(&h, "Streaming bold");
    try std.testing.expectEqual(shown_row, frozen_row);
    var frozen: std.ArrayList(u8) = .empty;
    defer frozen.deinit(h.alloc);
    try h.vt.rowText(frozen_row, &frozen);
    // The frozen line has ended, so the words the open line held show after
    // the ones it showed, which stay where they were.
    try std.testing.expect(std.mem.startsWith(u8, frozen.items, std.mem.trimEnd(u8, shown.items, " ")));
    try std.testing.expect(std.mem.find(u8, frozen.items, "run and") != null);
    const bold_index = std.mem.find(u8, frozen.items, "bold") orelse return error.TestMissingBoldWord;
    const bold_cell = h.vt.cellAt(frozen_row, @intCast(bold_index + 1)) orelse return error.TestMissingCell;
    try std.testing.expect(bold_cell.codepoint == 'b' and bold_cell.style.flags.bold);
}

test "a cancelled reply keeps a final mark, an unfinished entity, and link brackets it showed" {
    for ([_][]const u8{ "Done, it works!", "Use AT&amp", "see [label]" }) |text| {
        var h = try Harness.init(std.testing.allocator, 40, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);
        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(h.alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(h.alloc);
        try processor.push(h.alloc, text, &committed);
        try applyProvisionalTail(&h, &processor);
        try h.renderTranscriptFrame();
        try h.flush();
        try h.shell.freezeAssistantTail(h.alloc, "cancel");
        try h.renderTranscriptFrame();
        try h.flush();
        _ = try findRowContaining(&h, text);
    }
}

test "an open line with control bytes draws the row its committed line draws" {
    const line = "Streaming \x1b[31mred\x1b[0m \x1b]0;title\x07 done";
    var open = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer open.deinit();
    try open.shell.initViewport(&open.metrics, 1);
    var open_processor = assistant_presentation.MarkdownProcessor{};
    defer open_processor.deinit(open.alloc);
    var open_committed: std.ArrayList(u8) = .empty;
    defer open_committed.deinit(open.alloc);
    try open_processor.push(open.alloc, line, &open_committed);
    try applyProvisionalTail(&open, &open_processor);
    try open.renderTranscriptFrame();
    try open.flush();
    const open_row = try findRowContaining(&open, "Streaming");
    var open_text: std.ArrayList(u8) = .empty;
    defer open_text.deinit(open.alloc);
    try open.vt.rowText(open_row, &open_text);

    var done = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer done.deinit();
    try done.shell.initViewport(&done.metrics, 1);
    var done_processor = assistant_presentation.MarkdownProcessor{};
    defer done_processor.deinit(done.alloc);
    var done_committed: std.ArrayList(u8) = .empty;
    defer done_committed.deinit(done.alloc);
    try done_processor.push(done.alloc, line ++ "\n", &done_committed);
    _ = try done.shell.streamAssistantChunk(done.alloc, &done.metrics, done_committed.items);
    try done.renderTranscriptFrame();
    try done.flush();
    const done_row = try findRowContaining(&done, "Streaming");
    var done_text: std.ArrayList(u8) = .empty;
    defer done_text.deinit(done.alloc);
    try done.vt.rowText(done_row, &done_text);

    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, done_text.items, " "), std.mem.trimEnd(u8, open_text.items, " "));
    try std.testing.expect(std.mem.find(u8, open_text.items, "\x1b") == null);
    const red_index = std.mem.find(u8, open_text.items, "red") orelse return error.TestMissingRedWord;
    const red_cell = open.vt.cellAt(open_row, @intCast(red_index + 1)) orelse return error.TestMissingCell;
    try std.testing.expect(red_cell.codepoint == 'r' and red_cell.style.eql(.{}));
}

test "live TUI tail shows partial words, ten bold words, live rewrap, and preserves open hold for ask" {
    // Partial word growth and ten-word bold sentence at wide width.
    {
        var h = try Harness.init(std.testing.allocator, 80, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(h.alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(h.alloc);

        try processor.push(h.alloc, "read", &committed);
        try applyProvisionalTail(&h, &processor);
        try h.renderTranscriptFrame();
        try h.flush();
        try expectRowTrimmedEquals(&h, try findRowContaining(&h, "read"), "  read");

        try processor.push(h.alloc, "ing", &committed);
        try applyProvisionalTail(&h, &processor);
        try h.renderTranscriptFrame();
        try h.flush();
        try expectRowTrimmedEquals(&h, try findRowContaining(&h, "reading"), "  reading");

        try processor.push(h.alloc, "\n\nI will check the project files before running **the tests.**", &committed);
        if (committed.items.len > 0) {
            _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, committed.items);
            committed.clearRetainingCapacity();
        }
        try applyProvisionalTail(&h, &processor);
        try h.renderTranscriptFrame();
        try h.flush();

        const bold_row = try findRowContaining(&h, "I will check the project files before running the tests.");
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(h.alloc);
        try h.vt.rowText(bold_row, &buf);
        try std.testing.expect(std.mem.find(u8, buf.items, "**") == null);
        const tests_at = std.mem.find(u8, buf.items, "tests.") orelse return error.TestMissingBoldWord;
        const tests_cell = h.vt.cellAt(bold_row, @intCast(tests_at + 1)) orelse return error.TestMissingCell;
        try std.testing.expect(tests_cell.codepoint == 't' and tests_cell.style.flags.bold);
        const running_at = std.mem.find(u8, buf.items, "running") orelse return error.TestMissingPlainWord;
        const running_cell = h.vt.cellAt(bold_row, @intCast(running_at + 1)) orelse return error.TestMissingCell;
        try std.testing.expect(running_cell.codepoint == 'r' and running_cell.style.eql(.{}));
    }

    // Live rewrap and in-place style transition at narrow width.
    {
        var h = try Harness.init(std.testing.allocator, 20, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(h.alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(h.alloc);

        try processor.push(h.alloc, "alpha **beta", &committed);
        try applyProvisionalTail(&h, &processor);
        try h.renderTranscriptFrame();
        try h.flush();
        const first_row = try findRowContaining(&h, "alpha beta");
        try expectRowTrimmedEquals(&h, first_row, "  alpha beta");

        try processor.push(h.alloc, "** gamma delta", &committed);
        try applyProvisionalTail(&h, &processor);
        try h.renderTranscriptFrame();
        try h.flush();
        // On a live unfinished line (`LastLine.live`), orphan avoidance stays
        // off so `"gamma"` stays on row 1 instead of bouncing down to join
        // `"delta"` while more words may still stream (UI-3.6; see
        // "a live provisional tail does not bounce an already-placed word").
        const wrapped_first = try findRowContaining(&h, "alpha beta");
        try expectRowTrimmedEquals(&h, wrapped_first, "  alpha beta gamma");
        try expectRowTrimmedEquals(&h, wrapped_first + 1, "  delta");
        var first_buf: std.ArrayList(u8) = .empty;
        defer first_buf.deinit(h.alloc);
        try h.vt.rowText(wrapped_first, &first_buf);
        const gamma_at = std.mem.find(u8, first_buf.items, "gamma") orelse return error.TestMissingPlainWord;
        const gamma_cell = h.vt.cellAt(wrapped_first, @intCast(gamma_at + 1)) orelse return error.TestMissingCell;
        try std.testing.expect(gamma_cell.codepoint == 'g' and gamma_cell.style.eql(.{}));
        var second_buf: std.ArrayList(u8) = .empty;
        defer second_buf.deinit(h.alloc);
        try h.vt.rowText(wrapped_first + 1, &second_buf);
        const delta_at = std.mem.find(u8, second_buf.items, "delta") orelse return error.TestMissingPlainWord;
        const delta_cell = h.vt.cellAt(wrapped_first + 1, @intCast(delta_at + 1)) orelse return error.TestMissingCell;
        try std.testing.expect(delta_cell.codepoint == 'd' and delta_cell.style.eql(.{}));
    }

    // Open wrap mode (fx ask) still holds the last two words of an open line.
    {
        var h = try Harness.init(std.testing.allocator, 48, 24, 4);
        defer h.deinit();
        h.shell.tail_last_line = .open;
        try h.shell.initViewport(&h.metrics, 1);

        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(h.alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(h.alloc);
        try processor.push(h.alloc, "Streaming bold words here ", &committed);
        try applyProvisionalTail(&h, &processor);
        try h.renderTranscriptFrame();
        try h.flush();
        try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "Streaming bold"));
        try std.testing.expectEqual(@as(usize, 0), try countRowsContaining(&h, "words"));
    }
}

test "a live provisional tail does not bounce an already-placed word across rows while streaming in tiny chunks" {
    const alloc = std.testing.allocator;
    const Case = struct {
        cols: u16,
        rows: u16,
        chunks: []const []const u8,
        pinned_row_prefix: []const u8,
        pinned_word: []const u8,
        final_line2_prefix: []const u8,
    };
    const cases = [_]Case{
        .{
            .cols = 80,
            .rows = 24,
            .chunks = &.{
                "[T002] Tiny-chunk paragraph two after pause: testing whether paused bursts ",
                "c",
                "re",
                "at",
                "e ",
                "ph",
                "antom gaps.\n",
            },
            .pinned_row_prefix = "  [T002] Tiny-chunk paragraph two after pause: testing whether paused bursts",
            .pinned_word = "bursts",
            .final_line2_prefix = "  create phantom gaps.",
        },
        .{
            .cols = 48,
            .rows = 16,
            .chunks = &.{
                "Tiny-chunk paragraph testing paused bursts ",
                "c",
                "re",
                "at",
                "e ",
                "ph",
                "antom gaps.\n",
            },
            .pinned_row_prefix = "  Tiny-chunk paragraph testing paused bursts",
            .pinned_word = "bursts",
            .final_line2_prefix = "  create phantom gaps.",
        },
    };

    for (cases) |case| {
        var h = try Harness.init(alloc, case.cols, case.rows, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(alloc);

        var pinned_row: ?u16 = null;
        for (case.chunks) |chunk| {
            try processor.push(alloc, chunk, &committed);
            if (committed.items.len > 0) {
                _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, committed.items);
                committed.clearRetainingCapacity();
                h.shell.clearAssistantTail(alloc);
            } else {
                try applyProvisionalTail(&h, &processor);
            }
            try h.renderTranscriptFrame();
            try h.flush();

            const row = try findRowContaining(&h, case.pinned_word);
            if (pinned_row) |expected_row| {
                try std.testing.expectEqual(expected_row, row);
            } else {
                pinned_row = row;
            }
            try expectRowPrefix(&h, row, case.pinned_row_prefix);
        }
        try expectRowPrefix(&h, pinned_row.? + 1, case.final_line2_prefix);
    }
}

test "an open line of block markers draws no rule row" {
    var h = try Harness.init(std.testing.allocator, 40, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(h.alloc);
    try processor.push(h.alloc, "w1\n", &committed);
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, committed.items);
    committed.clearRetainingCapacity();
    try h.renderTranscriptFrame();
    try h.flush();
    const rules_before = try countRowsContaining(&h, "─");

    try processor.push(h.alloc, "** **", &committed);
    try applyProvisionalTail(&h, &processor);
    try h.renderTranscriptFrame();
    try h.flush();

    try std.testing.expectEqual(rules_before, try countRowsContaining(&h, "─"));
    try std.testing.expectEqual(@as(usize, 0), try countRowsContaining(&h, "** **"));
    _ = try findRowContaining(&h, "w1");
}

test "a long open tail never enters native history and its line commits once" {
    const alloc = std.testing.allocator;
    const early = "EARLY_01\nEARLY_02\nEARLY_03\nEARLY_04\nEARLY_05\nEARLY_06\nEARLY_07\nEARLY_08\n" ++
        "EARLY_09\nEARLY_10\nEARLY_11\nEARLY_12\nEARLY_13\nEARLY_14\nEARLY_15\nEARLY_16\nEARLY_17\nEARLY_18\n" ++
        "EARLY_19\nEARLY_20\n";
    const words = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike " ++
        "november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu ";
    const line = words ++ words ++ "TAIL_END";
    const early_rows: u32 = 20;

    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, early, .unknown_raw);
    try h.renderTranscriptFrame();
    // The first frame owes the rows above its view; later frames write them.
    while (h.shell.historyCatchupPending()) try h.renderTranscriptFrame();
    try h.flush();
    const history_before = h.shell.transcriptCommitDiagnostic().history_visual_offset;
    try std.testing.expect(history_before > 0);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    try processor.push(alloc, line, &committed);
    try applyProvisionalTail(&h, &processor);
    try h.renderTranscriptFrame();
    try h.flush();
    // The live tail draws every word, including the final partial word, without
    // pushing any tail row into native history.
    _ = try findRowContaining(&h, "victor whiskey xray");
    try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "TAIL_END"));
    try std.testing.expectEqual(early_rows, h.shell.transcriptCommitDiagnostic().history_visual_offset);

    try processor.push(alloc, "\n", &committed);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, committed.items);
    try h.renderTranscriptFrame();
    try h.flush();

    var reference = try Harness.init(alloc, 40, 12, 4);
    defer reference.deinit();
    try reference.shell.initViewport(&reference.metrics, 1);
    _ = try reference.shell.appendRawTranscriptEntryClassified(alloc, early, .unknown_raw);
    try reference.renderTranscriptFrame();
    try reference.flush();
    var reference_processor = assistant_presentation.MarkdownProcessor{};
    defer reference_processor.deinit(alloc);
    var reference_committed: std.ArrayList(u8) = .empty;
    defer reference_committed.deinit(alloc);
    try reference_processor.push(alloc, line ++ "\n", &reference_committed);
    _ = try reference.shell.streamAssistantChunk(alloc, &reference.metrics, reference_committed.items);
    try reference.renderTranscriptFrame();
    try reference.flush();

    try std.testing.expectEqual(
        reference.shell.transcriptCommitDiagnostic().history_visual_offset,
        h.shell.transcriptCommitDiagnostic().history_visual_offset,
    );
    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(alloc);
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(alloc);
        try h.vt.rowText(row, &got);
        try reference.vt.rowText(row, &want);
        try std.testing.expectEqualStrings(want.items, got.items);
    }
}

test "a provisional tail continues the committed text of its turn without a second block" {
    var h = try Harness.init(std.testing.allocator, 40, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(h.alloc);
    try processor.push(h.alloc, "Committed line\nsecond line\n", &committed);
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, committed.items);
    committed.clearRetainingCapacity();
    try processor.push(h.alloc, "third words more and then", &committed);

    try applyProvisionalTail(&h, &processor);
    try h.renderTranscriptFrame();
    try h.flush();

    try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "Committed line"));
    try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "second line"));
    try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "third words more and then"));
    const second_row = try findRowContaining(&h, "second line");
    try expectRowTrimmedEquals(&h, second_row + 1, "  third words more and then");
}

test "a provisional tail keeps the blank rows its committed text ends with" {
    const cases = [_]struct { gap: []const u8, blank_rows: u16 }{
        .{ .gap = "\n", .blank_rows = 0 },
        .{ .gap = "\n\n", .blank_rows = 1 },
        .{ .gap = "\n\n\n", .blank_rows = 2 },
    };
    for (cases) |case| {
        var h = try Harness.init(std.testing.allocator, 40, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(h.alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(h.alloc);
        try processor.push(h.alloc, "First paragraph", &committed);
        try processor.push(h.alloc, case.gap, &committed);
        // The space ends the word, so the tail draws it.
        try processor.push(h.alloc, "Second ", &committed);
        _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, committed.items);
        committed.clearRetainingCapacity();

        try applyProvisionalTail(&h, &processor);
        try h.renderTranscriptFrame();
        try h.flush();
        const first_row = try findRowContaining(&h, "First paragraph");
        const open_row = try findRowContaining(&h, "Second");
        try std.testing.expectEqual(first_row + 1 + case.blank_rows, open_row);

        try processor.push(h.alloc, "paragraph\n", &committed);
        _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, committed.items);
        try h.renderTranscriptFrame();
        try h.flush();
        try std.testing.expectEqual(open_row, try findRowContaining(&h, "Second paragraph"));
    }
}

test "a provisional tail after a user prompt keeps the footer gap of its committed text" {
    var h = try Harness.init(std.testing.allocator, 96, 10, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    const prompt = try h.alloc.dupe(u8, "Explain it");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = prompt, .images = &.{} });

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(h.alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(h.alloc);
    // The space ends the last word, and the wrap holds the last two, so the
    // tail draws the first two words.
    try processor.push(h.alloc, "Tail answer here now ", &committed);
    try applyProvisionalTail(&h, &processor);

    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const tail_row = try findRowContaining(&h, "Tail answer");
    const footer_row = try findFirstDividerRowAfter(&h, tail_row);
    try expectExactlyOneBlankRowBetween(&h, tail_row, footer_row);
}

const DocumentStream = struct {
    h: *Harness,
    processor: assistant_presentation.MarkdownProcessor = .{},
    formatted: std.ArrayList(u8) = .empty,

    fn deinit(self: *DocumentStream) void {
        self.processor.deinit(self.h.alloc);
        self.formatted.deinit(self.h.alloc);
    }

    fn push(self: *DocumentStream, chunk: []const u8) !void {
        var table = assistant_presentation.TableCompletion{ .ctx = self, .deliver = deliverTable };
        var code = assistant_presentation.CodeBlockCompletion{ .ctx = self, .deliver = deliverCode };
        const completions = assistant_presentation.MarkdownCompletions{ .table = &table, .code = &code };
        try self.processor.pushWithCompletions(self.h.alloc, chunk, &self.formatted, completions);
        try self.show();
    }

    fn finish(self: *DocumentStream) !void {
        var table = assistant_presentation.TableCompletion{ .ctx = self, .deliver = deliverTable };
        var code = assistant_presentation.CodeBlockCompletion{ .ctx = self, .deliver = deliverCode };
        const completions = assistant_presentation.MarkdownCompletions{ .table = &table, .code = &code };
        try self.processor.flushWithCompletions(self.h.alloc, &self.formatted, completions);
        try self.show();
    }

    fn show(self: *DocumentStream) !void {
        try self.commitText(&self.formatted);
        try applyProvisionalTail(self.h, &self.processor);
        try self.h.renderTranscriptFrame();
        try self.h.flush();
    }

    fn commitText(self: *DocumentStream, out: *std.ArrayList(u8)) !void {
        if (out.items.len == 0) return;
        _ = try self.h.shell.streamAssistantChunk(self.h.alloc, &self.h.metrics, out.items);
        out.clearRetainingCapacity();
    }

    fn deliverTable(ctx: *anyopaque, table: assistant_presentation.TablePayload, out: *std.ArrayList(u8)) !void {
        const self: *DocumentStream = @ptrCast(@alignCast(ctx));
        try self.commitText(out);
        _ = try self.h.shell.appendAssistantTableOwned(self.h.alloc, table);
    }

    fn deliverCode(ctx: *anyopaque, block: assistant_presentation.CodeBlockPayload, out: *std.ArrayList(u8)) !void {
        const self: *DocumentStream = @ptrCast(@alignCast(ctx));
        try self.commitText(out);
        _ = try self.h.shell.appendAssistantCodeBlockOwned(self.h.alloc, block);
    }
};

fn historyOffset(h: *Harness) u32 {
    return h.shell.transcriptCommitDiagnostic().history_visual_offset;
}

fn appendScreenText(h: *Harness, out: *std.ArrayList(u8)) !void {
    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        try h.vt.rowTextTrimmed(row, out);
        try out.append(h.alloc, '\n');
    }
}

fn appendRows(h: *Harness, first: u16, count: u16, out: *std.ArrayList(u8)) !void {
    var row = first;
    while (row < first + count) : (row += 1) {
        try h.vt.rowTextTrimmed(row, out);
        try out.append(h.alloc, '\n');
    }
}

fn appendStyledRows(h: *Harness, first: u16, count: u16, out: *std.ArrayList(u8)) !void {
    var row = first;
    while (row < first + count) : (row += 1) {
        var line: std.Io.Writer.Allocating = .init(h.alloc);
        defer line.deinit();
        try h.vt.rowStyledTextTrimmed(row, &line.writer);
        try out.appendSlice(h.alloc, line.written());
        try out.append(h.alloc, '\n');
    }
}

fn nonBlankRunLength(h: *Harness, first: u16) !u16 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    var count: u16 = 0;
    var row = first;
    while (row <= h.vt.rows) : (row += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(row, &buf);
        if (buf.items.len == 0) break;
        count += 1;
    }
    return count;
}

test "an open table stays held until closed then commits once at final width" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 30, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var open = DocumentStream{ .h = &h };
    defer open.deinit();
    try open.push("| name | value |\n| --- | --- |\n| a | 1 |\n| b | 2 |\n| c | 3");

    // While open, no table rows or raw pipes appear on screen (UI-3.6).
    try std.testing.expect(!try gridHasText(&h, "name"));
    try std.testing.expect(!try gridHasText(&h, "| --- |"));

    try open.push("\n\nDone.\n");
    const first = try findRowContaining(&h, "name");
    const count = try nonBlankRunLength(&h, first);
    try std.testing.expect(count >= 4);
    var committed_text: std.ArrayList(u8) = .empty;
    defer committed_text.deinit(alloc);
    try appendRows(&h, first, count, &committed_text);
    try std.testing.expect(std.mem.find(u8, committed_text.items, "| --- |") == null);
    try std.testing.expect(std.mem.find(u8, committed_text.items, "value") != null);
    _ = try findRowContaining(&h, "Done.");
}

test "a table header with no delimiter yet stays held and never draws raw pipes" {
    var h = try Harness.init(std.testing.allocator, 80, 30, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var open = DocumentStream{ .h = &h };
    defer open.deinit();
    try open.push("| name | value |");

    try std.testing.expect(!try gridHasText(&h, "| name"));
    try std.testing.expect(!try gridHasText(&h, "value"));
}

test "an open code fence stays held until closed then commits once at final width" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 30, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var open = DocumentStream{ .h = &h };
    defer open.deinit();
    try open.push("```zig\nconst a = 1;\nconst b = 2;\nconst c = 3");

    // While open, no code rows, border rules, or fences appear on screen (UI-3.6).
    try std.testing.expect(!try gridHasText(&h, "const a"));
    try std.testing.expect(!try gridHasText(&h, "```"));

    try open.push("\n```\n\nDone.\n");
    const committed_top = (try findRowContaining(&h, "const a")) - 1;
    const committed_bottom = try findRowContaining(&h, "const c");
    var committed_text: std.ArrayList(u8) = .empty;
    defer committed_text.deinit(alloc);
    try appendRows(&h, committed_top, committed_bottom - committed_top + 1, &committed_text);
    try std.testing.expect(std.mem.find(u8, committed_text.items, "const c = 3") != null);
    try std.testing.expect(std.mem.find(u8, committed_text.items, "```") == null);
    var committed_styled: std.ArrayList(u8) = .empty;
    defer committed_styled.deinit(alloc);
    try appendStyledRows(&h, committed_top, committed_bottom - committed_top + 1, &committed_styled);
    try std.testing.expect(std.mem.find(u8, committed_styled.items, "\x1b[") != null);
    _ = try findRowContaining(&h, "Done.");
}

const tall_table_header = "| n | v |\n| --- | --- |\n";
const tall_table_rows = blk: {
    @setEvalBranchQuota(2000000);
    var rows: [60][]const u8 = undefined;
    for (&rows, 0..) |*row, index| {
        row.* = std.fmt.comptimePrint("| row {d} | {d} |\n", .{ index + 1, index + 1 });
    }
    break :blk rows;
};
const tall_table_text = blk: {
    @setEvalBranchQuota(2000000);
    var text: []const u8 = "";
    for (tall_table_rows) |row| text = text ++ row;
    break :blk text;
};

fn gridHasText(h: *Harness, needle: []const u8) !bool {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(row, &buf);
        if (std.mem.find(u8, buf.items, needle) != null) return true;
    }
    return false;
}

test "cancelling a held open code block or table escapes terminal controls on the unfinished line" {
    const alloc = std.testing.allocator;
    const payload_line = "echo \x1b]52;c;cHdu\x07 \x1b[31mred\x1b[0m \xc2\x9b31m \xc2\x9d52;c;cHdu\xc2\x9c";

    // 1. Held open code block cancelled mid-line (Ctrl+C / Esc Esc).
    {
        var h = try Harness.init(alloc, 80, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try processor.pushWithCompletions(alloc, "```sh\ncommitted_ok \x1b]52;c;cHdu\x07\n" ++ payload_line, &out, .{});

        var raw = (try processor.heldBlockRaw(alloc)) orelse return error.TestUnexpectedResult;
        defer raw.deinit(alloc);
        // Neither committed bytes nor open_line may contain raw ESC, BEL, or C1 controls.
        try std.testing.expect(std.mem.findScalar(u8, raw.committed, 0x1b) == null);
        try std.testing.expect(std.mem.findScalar(u8, raw.committed, 0x07) == null);
        try std.testing.expect(std.mem.findScalar(u8, raw.open_line, 0x1b) == null);
        try std.testing.expect(std.mem.findScalar(u8, raw.open_line, 0x07) == null);
        try std.testing.expect(std.mem.find(u8, raw.open_line, "\xc2\x9b") == null);
        try std.testing.expect(std.mem.find(u8, raw.open_line, "\xc2\x9d") == null);
        try std.testing.expect(std.mem.find(u8, raw.open_line, "\xc2\x9c") == null);

        try h.shell.applyHeldBlockUpdate(alloc, .{
            .progress = processor.heldBlockProgress(),
            .reset = true,
            .language = raw.language,
            .committed_delta = raw.committed,
            .open_line = raw.open_line,
        });
        try h.shell.freezeAssistantTail(alloc, "cancel");
        try h.renderTranscriptFrame();
        try h.flush();

        // Wire output must never emit the attacker-controlled OSC 52 sequence.
        const wire = try h.readAllWritten();
        defer alloc.free(wire);
        try std.testing.expect(std.mem.find(u8, wire, "\x1b]52;c;") == null);
        try std.testing.expect(std.mem.find(u8, wire, "\xc2\x9b") == null);
        try std.testing.expect(std.mem.find(u8, wire, "\xc2\x9d") == null);
        // Visible escaped forms appear in the rendered code row.
        try std.testing.expect(try gridHasText(&h, "echo"));
        try std.testing.expect(try gridHasText(&h, "\\x1b]52;c;cHdu\\x07"));
    }

    // 2. Defense-in-depth: even if a raw open_line reaches TranscriptRuntime directly,
    //    freezeAssistantTail must still escape it before building CodeBlockPayload.
    {
        var h = try Harness.init(alloc, 80, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        try h.shell.applyHeldBlockUpdate(alloc, .{
            .progress = .{ .kind = .code, .lines = 1 },
            .reset = true,
            .language = "sh\x1b]52;c;bGFuZw==\x07",
            .committed_delta = "",
            .open_line = payload_line,
        });
        try h.shell.freezeAssistantTail(alloc, "cancel");
        try h.renderTranscriptFrame();
        try h.flush();

        const wire = try h.readAllWritten();
        defer alloc.free(wire);
        try std.testing.expect(std.mem.find(u8, wire, "\x1b]52;c;") == null);
        try std.testing.expect(std.mem.find(u8, wire, "\xc2\x9b") == null);
        try std.testing.expect(std.mem.find(u8, wire, "\xc2\x9d") == null);
        try std.testing.expect(try gridHasText(&h, "\\x1b]52;c;cHdu\\x07"));
    }

    // 3. Held open table cancelled mid-row with OSC 52 / CSI / C1 controls.
    {
        var h = try Harness.init(alloc, 80, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try processor.pushWithCompletions(alloc, "| k | v |\n|---|---|\n| row1 | " ++ payload_line, &out, .{});

        var raw = (try processor.heldBlockRaw(alloc)) orelse return error.TestUnexpectedResult;
        defer raw.deinit(alloc);
        try std.testing.expect(std.mem.findScalar(u8, raw.open_line, 0x1b) == null);
        try std.testing.expect(std.mem.find(u8, raw.open_line, "\xc2\x9b") == null);

        try h.shell.applyHeldBlockUpdate(alloc, .{
            .progress = processor.heldBlockProgress(),
            .reset = true,
            .language = raw.language,
            .committed_delta = raw.committed,
            .open_line = raw.open_line,
        });
        try h.shell.freezeAssistantTail(alloc, "cancel");
        try h.renderTranscriptFrame();
        try h.flush();

        const wire = try h.readAllWritten();
        defer alloc.free(wire);
        try std.testing.expect(std.mem.find(u8, wire, "\x1b]52;c;") == null);
        try std.testing.expect(try gridHasText(&h, "row1"));
    }

    // 4. Reply end without closing fence (EOF flush) also escapes controls on the wire.
    {
        var h = try Harness.init(alloc, 80, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        var open = DocumentStream{ .h = &h };
        defer open.deinit();
        try open.push("```sh\n" ++ payload_line);
        try open.finish();

        const wire = try h.readAllWritten();
        defer alloc.free(wire);
        try std.testing.expect(std.mem.find(u8, wire, "\x1b]52;c;") == null);
        try std.testing.expect(std.mem.find(u8, wire, "\xc2\x9b") == null);
        try std.testing.expect(std.mem.find(u8, wire, "\xc2\x9d") == null);
        try std.testing.expect(try gridHasText(&h, "\\x1b]52;c;cHdu\\x07"));
    }
}

test "a tall open table stays held off screen and history until it commits once" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var open = DocumentStream{ .h = &h };
    defer open.deinit();
    try open.push("Intro\n");
    try open.push(tall_table_header);

    for (tall_table_rows, 1..) |row, row_num| {
        try open.push(row);
        var marker_buf: [24]u8 = undefined;
        const marker = try std.mem.print(&marker_buf, "row {d}", .{row_num});
        try std.testing.expect(!try gridHasText(&h, marker));
    }
    try std.testing.expectEqual(@as(u32, 0), historyOffset(&h));
    _ = try findRowContaining(&h, "Intro");

    try open.push("\n\nDone.\n");

    var reference = try Harness.init(alloc, 80, 24, 4);
    defer reference.deinit();
    try reference.shell.initViewport(&reference.metrics, 1);
    var whole = DocumentStream{ .h = &reference };
    defer whole.deinit();
    try whole.push("Intro\n" ++ tall_table_header ++ tall_table_text ++ "\n\nDone.\n");
    try whole.finish();

    try std.testing.expectEqual(historyOffset(&reference), historyOffset(&h));
    var live_text: std.ArrayList(u8) = .empty;
    defer live_text.deinit(alloc);
    var reference_text: std.ArrayList(u8) = .empty;
    defer reference_text.deinit(alloc);
    try appendScreenText(&h, &live_text);
    try appendScreenText(&reference, &reference_text);
    try std.testing.expectEqualStrings(reference_text.items, live_text.items);
}

fn countMarkerOccurrences(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.findPos(u8, haystack, pos, needle)) |found| {
        count += 1;
        pos = found + needle.len;
    }
    return count;
}

fn expectMarkersOnceInOrder(
    alloc: Allocator,
    h: *Harness,
    probe: *const PhysicalHistoryProbe,
    prefix: []const u8,
    count: usize,
) !void {
    const screen = try captureTrimmedGrid(h, alloc);
    defer alloc.free(screen);
    var full: std.ArrayList(u8) = .empty;
    defer full.deinit(alloc);
    try full.appendSlice(alloc, probe.history.items);
    if (full.items.len > 0 and full.items[full.items.len - 1] != '\n') try full.append(alloc, '\n');
    try full.appendSlice(alloc, screen);

    var last_pos: usize = 0;
    for (1..count + 1) |i| {
        var marker_buf: [32]u8 = undefined;
        const marker = try std.mem.print(&marker_buf, "{s}{d:0>2}", .{ prefix, i });
        try std.testing.expectEqual(@as(usize, 1), countMarkerOccurrences(full.items, marker));
        const pos = std.mem.findPos(u8, full.items, last_pos, marker) orelse return error.TestExpectedMarkerInOrder;
        last_pos = pos + marker.len;
    }
}

test "oversized 95-row table and 95-line code block freeze at exact fit and commit once at 80x24 and 155x79" {
    const alloc = std.testing.allocator;
    const Size = struct { cols: u16, rows: u16 };
    const sizes = [_]Size{
        .{ .cols = 80, .rows = 24 },
        .{ .cols = 155, .rows = 79 },
    };
    const Kind = enum { table, code };
    const Delivery = enum { individual, burst };

    for (sizes) |size| {
        for ([_]Kind{ .table, .code }) |kind| {
            for ([_]Delivery{ .individual, .burst }) |delivery| {
                var h = try Harness.init(alloc, size.cols, size.rows, 4);
                defer h.deinit();
                var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
                defer probe.deinit();
                var input = InputRuntime{};
                defer input.deinit(alloc);
                var approval = approval_prompt.ApprovalPrompt{};
                defer approval.deinit(alloc);
                try h.shell.initViewport(&h.metrics, 1);

                const renderGenerating = struct {
                    fn call(
                        harness: *Harness,
                        p: *PhysicalHistoryProbe,
                        inp: *const InputRuntime,
                        app: *const approval_prompt.ApprovalPrompt,
                        generating: bool,
                    ) !void {
                        var ctx = defaultFooterContext(inp);
                        ctx.transcript_depth = harness.shell.transcriptPresentationDepth();
                        ctx.stream.active = generating;
                        if (generating) ctx.activity = .{ .turn_thinking = .{ .label = "Generating" } };
                        harness.frame_redraw = true;
                        try renderTestFooterWithContext(harness, app, &harness.frame_redraw, ctx);
                        try capturePhysicalFrame(harness, p);
                    }
                }.call;

                var stream = DocumentStream{ .h = &h };
                defer stream.deinit();
                var table_cb = assistant_presentation.TableCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverTable };
                var code_cb = assistant_presentation.CodeBlockCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverCode };
                const completions = assistant_presentation.MarkdownCompletions{ .table = &table_cb, .code = &code_cb };

                const pushAndRender = struct {
                    fn call(
                        s: *DocumentStream,
                        p: *PhysicalHistoryProbe,
                        inp: *const InputRuntime,
                        app: *const approval_prompt.ApprovalPrompt,
                        comp: assistant_presentation.MarkdownCompletions,
                        chunk: []const u8,
                        generating: bool,
                    ) !void {
                        try s.processor.pushWithCompletions(s.h.alloc, chunk, &s.formatted, comp);
                        try s.commitText(&s.formatted);
                        try applyProvisionalTail(s.h, &s.processor);
                        try renderGenerating(s.h, p, inp, app, generating);
                    }
                }.call;

                try pushAndRender(&stream, &probe, &input, &approval, completions, "Intro prose.\n\n", true);
                if (kind == .table) {
                    try pushAndRender(&stream, &probe, &input, &approval, completions, "| id | val |\n| --- | --- |\n", true);
                } else {
                    try pushAndRender(&stream, &probe, &input, &approval, completions, "```zig\n", true);
                }

                const prefix = if (kind == .table) "TROW" else "CLIN";

                switch (delivery) {
                    .individual => {
                        for (1..96) |i| {
                            var row_buf: [64]u8 = undefined;
                            const line = if (kind == .table)
                                try std.mem.print(&row_buf, "| {s}{d:0>2} | {d} |\n", .{ prefix, i, i })
                            else
                                try std.mem.print(&row_buf, "const {s}{d:0>2} = {d};\n", .{ prefix, i, i });
                            try pushAndRender(&stream, &probe, &input, &approval, completions, line, true);

                            var marker_buf: [24]u8 = undefined;
                            const marker = try std.mem.print(&marker_buf, "{s}{d:0>2}", .{ prefix, i });
                            try std.testing.expect(!try gridHasText(&h, marker));
                        }
                        try std.testing.expectEqual(@as(u32, 0), historyOffset(&h));
                    },
                    .burst => {
                        var burst: std.ArrayList(u8) = .empty;
                        defer burst.deinit(alloc);
                        for (1..96) |i| {
                            var row_buf: [64]u8 = undefined;
                            const line = if (kind == .table)
                                try std.mem.print(&row_buf, "| {s}{d:0>2} | {d} |\n", .{ prefix, i, i })
                            else
                                try std.mem.print(&row_buf, "const {s}{d:0>2} = {d};\n", .{ prefix, i, i });
                            try burst.appendSlice(alloc, line);
                        }
                        try pushAndRender(&stream, &probe, &input, &approval, completions, burst.items, true);
                        try std.testing.expect(!try gridHasText(&h, if (kind == .table) "TROW01" else "CLIN01"));
                        try std.testing.expect(!try gridHasText(&h, if (kind == .table) "TROW95" else "CLIN95"));
                        try std.testing.expectEqual(@as(u32, 0), historyOffset(&h));
                    },
                }

                // Close the block and add following prose.
                const closer = if (kind == .table) "\nAfter block.\n" else "```\n\nAfter block.\n";
                try pushAndRender(&stream, &probe, &input, &approval, completions, closer, false);
                try stream.processor.flushWithCompletions(alloc, &stream.formatted, completions);
                try stream.commitText(&stream.formatted);
                try applyProvisionalTail(&h, &stream.processor);
                try renderGenerating(&h, &probe, &input, &approval, false);

                try expectMarkersOnceInOrder(alloc, &h, &probe, prefix, 95);
                _ = try findRowContaining(&h, "After block.");
            }
        }
    }
}

fn feedPhysicalProbeFrom(h: *Harness, probe: *PhysicalHistoryProbe, offset: *u64) !void {
    const end = try h.file.length(std.testing.io);
    if (end <= offset.*) return;
    const bytes = try h.alloc.alloc(u8, @intCast(end - offset.*));
    defer h.alloc.free(bytes);
    try std.testing.expectEqual(bytes.len, try h.file.readPositionalAll(std.testing.io, bytes, offset.*));
    try probe.feed(bytes);
    offset.* = end;
}

test "first block update too tall preserves prior text and shows full block once at closure" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var probe_offset: u64 = 0;
    try h.shell.initViewport(&h.metrics, 1);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();
    try stream.push("PRIOR_PROSE_VISIBLE\n\n");
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    _ = try findRowContaining(&h, "PRIOR_PROSE_VISIBLE");

    var huge: std.ArrayList(u8) = .empty;
    defer huge.deinit(alloc);
    try huge.appendSlice(alloc, "| k | v |\n| --- | --- |\n");
    for (1..36) |i| {
        var buf: [32]u8 = undefined;
        try huge.appendSlice(alloc, try std.mem.print(&buf, "| FROW{d:0>2} | {d} |\n", .{ i, i }));
    }
    try stream.push(huge.items);
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);

    // Prior prose remains visible with no partial table rows in screen or history.
    _ = try findRowContaining(&h, "PRIOR_PROSE_VISIBLE");
    try std.testing.expect(!try gridHasText(&h, "FROW01"));
    try std.testing.expect(!try gridHasText(&h, "FROW35"));
    try std.testing.expectEqual(@as(u32, 0), historyOffset(&h));

    try stream.push("\nAFTER_FIRST_TOO_TALL\n");
    try stream.finish();
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);

    try expectMarkersOnceInOrder(alloc, &h, &probe, "FROW", 35);
    _ = try findRowContaining(&h, "AFTER_FIRST_TOO_TALL");
}

test "a paused block stays paused across resize and following prose appears after closure" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var probe_offset: u64 = 0;
    try h.shell.initViewport(&h.metrics, 1);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();
    try stream.push("Resize intro.\n\n```zig\n");
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    for (1..26) |i| {
        var buf: [48]u8 = undefined;
        try stream.push(try std.mem.print(&buf, "const RLIN{d:0>2} = {d};\n", .{ i, i }));
        try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    }
    try std.testing.expect(!try gridHasText(&h, "RLIN01"));
    try std.testing.expect(!try gridHasText(&h, "RLIN25"));

    // Grow terminal to 155x79: held block stays held until closure and renders at final width.
    try probe.grid.resize(155, 79);
    try h.driveResize(155, 79, 4, true);
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);

    for (26..41) |i| {
        var buf: [48]u8 = undefined;
        try stream.push(try std.mem.print(&buf, "const RLIN{d:0>2} = {d};\n", .{ i, i }));
        try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    }
    try std.testing.expect(!try gridHasText(&h, "RLIN01"));
    try std.testing.expect(!try gridHasText(&h, "RLIN40"));

    try stream.push("```\n\nAFTER_RESIZE_PROSE\n");
    try stream.finish();
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    try expectMarkersOnceInOrder(alloc, &h, &probe, "RLIN", 40);
    _ = try findRowContaining(&h, "AFTER_RESIZE_PROSE");
}

test "cancelling or ending an oversized paused block commits all received rows once" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var probe_offset: u64 = 0;
    try h.shell.initViewport(&h.metrics, 1);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();
    try stream.push("Cancel intro.\n\n| id | val |\n| --- | --- |\n");
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    for (1..31) |i| {
        var buf: [48]u8 = undefined;
        try stream.push(try std.mem.print(&buf, "| CROW{d:0>2} | {d} |\n", .{ i, i }));
        try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    }
    // Held off screen while open; cancelling flushes the processor and commits all 30 received rows once.
    try std.testing.expect(!try gridHasText(&h, "CROW01"));
    try std.testing.expect(!try gridHasText(&h, "CROW30"));

    // User cancels with Esc -> flushAssistantStream commits all 30 received rows once.
    try stream.finish();
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);

    try expectMarkersOnceInOrder(alloc, &h, &probe, "CROW", 30);
}

test "wrapped code lines count toward exact fit and unclosed EOF commits all received lines once" {
    const alloc = std.testing.allocator;
    // 40 cols x 24 rows (20 reply rows above 4-row footer).
    // With 1 gap row and 2 border rows, 17 visual code rows fit.
    // Each 50-char code line wraps to 2 visual rows inside the ~34-col panel, so 8 lines = 16 rows (total 19 <= 20) fits,
    // and line 9 makes 18 visual code rows (total 21 > 20) -> freezes at line 8.
    var h = try Harness.init(alloc, 40, 24, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var probe_offset: u64 = 0;
    try h.shell.initViewport(&h.metrics, 1);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();
    try stream.push("Wrap intro.\n\n```text\n");
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    for (1..16) |i| {
        var buf: [96]u8 = undefined;
        try stream.push(try std.mem.print(&buf, "WLIN{d:0>2}_0123456789_0123456789_0123456789_end\n", .{i}));
        try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    }
    try std.testing.expect(!try gridHasText(&h, "WLIN01"));
    try std.testing.expect(!try gridHasText(&h, "WLIN15"));

    // Reply ends without closing fence -> finish() flushes and commits all 15 lines once.
    try stream.finish();
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    try expectMarkersOnceInOrder(alloc, &h, &probe, "WLIN", 15);
}

test "shrinking terminal during an open block recalculates space and pauses without overflow" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 155, 79, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var probe_offset: u64 = 0;
    try h.shell.initViewport(&h.metrics, 1);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();
    try stream.push("Shrink intro.\n\n```zig\n");
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    for (1..26) |i| {
        var buf: [48]u8 = undefined;
        try stream.push(try std.mem.print(&buf, "const SLIN{d:0>2} = {d};\n", .{ i, i }));
        try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    }
    try std.testing.expect(!try gridHasText(&h, "SLIN01"));

    // Shrink terminal to 80x24 while open: block remains held off screen and commits cleanly at 80x24 upon close.
    try probe.grid.resize(80, 24);
    try h.driveResize(80, 24, 4, true);
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);

    for (26..36) |i| {
        var buf: [48]u8 = undefined;
        try stream.push(try std.mem.print(&buf, "const SLIN{d:0>2} = {d};\n", .{ i, i }));
        try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    }
    try std.testing.expect(!try gridHasText(&h, "SLIN01"));
    try std.testing.expect(!try gridHasText(&h, "SLIN35"));

    try stream.push("```\n\nAFTER_SHRINK\n");
    try stream.finish();
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    try expectMarkersOnceInOrder(alloc, &h, &probe, "SLIN", 35);
    _ = try findRowContaining(&h, "AFTER_SHRINK");
}

test "table hitting max_pipe_buffer_bytes fallback while paused matches single delivery" {
    const alloc = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    try payload.appendSlice(alloc, "Cap intro.\n\n| id | payload |\n| --- | --- |\n");
    // Exceed ansi.max_pipe_buffer_bytes (32 KiB) across ~350 rows.
    for (1..360) |i| {
        var row_buf: [140]u8 = undefined;
        try payload.appendSlice(alloc, try std.mem.print(
            &row_buf,
            "| PROW{d:0>3} | 0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdef |\n",
            .{i},
        ));
    }
    try payload.appendSlice(alloc, "\nCAP_DONE\n");

    var h = try Harness.init(alloc, 100, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    var live = DocumentStream{ .h = &h };
    defer live.deinit();
    // Stream line by line so the preview pauses before the 32 KiB cap trips.
    var pos: usize = 0;
    while (pos < payload.items.len) {
        const next = if (std.mem.findScalarPos(u8, payload.items, pos, '\n')) |nl| nl + 1 else payload.items.len;
        try live.push(payload.items[pos..next]);
        pos = next;
    }
    try live.finish();
    for (0..8) |_| {
        if (!h.shell.render_requests.hasPending()) break;
        try h.renderTranscriptFrame();
        try h.flush();
    }

    var ref = try Harness.init(alloc, 100, 24, 4);
    defer ref.deinit();
    try ref.shell.initViewport(&ref.metrics, 1);
    var whole = DocumentStream{ .h = &ref };
    defer whole.deinit();
    try whole.push(payload.items);
    try whole.finish();
    for (0..8) |_| {
        if (!ref.shell.render_requests.hasPending()) break;
        try ref.renderTranscriptFrame();
        try ref.flush();
    }

    try std.testing.expectEqual(historyOffset(&ref), historyOffset(&h));
    var live_text: std.ArrayList(u8) = .empty;
    defer live_text.deinit(alloc);
    var ref_text: std.ArrayList(u8) = .empty;
    defer ref_text.deinit(alloc);
    try appendScreenText(&h, &live_text);
    try appendScreenText(&ref, &ref_text);
    try std.testing.expectEqualStrings(ref_text.items, live_text.items);
}

test "standalone prepareTranscriptSource leaves live pause state untouched and mismatched staged block is not promoted on cancel" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    // 1. Standalone prepareTranscriptSource (as fx ask and retention probes call it)
    // leaves tail_preview_max_rows null and never pauses or mutates tail_block_previews.
    var code_lines: std.ArrayList(u8) = .empty;
    defer code_lines.deinit(alloc);
    for (1..30) |i| {
        var line_buf: [32]u8 = undefined;
        try code_lines.appendSlice(alloc, try std.mem.print(&line_buf, "const x_{d} = {d};\n", .{ i, i }));
    }
    var tall_events = [_]assistant_presentation.Event{.{ .code_block = .{
        .language = @constCast("zig"),
        .code = code_lines.items,
    } }};
    transcript_store.setAssistantTail(&h.shell, alloc, try transcript_store.tailEntriesFromEvents(alloc, &tall_events));
    var standalone = try h.shell.prepareTranscriptSource(alloc, null);
    defer standalone.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, standalone.bytes, "x_29") != null);
    try std.testing.expect(h.shell.tail_block_previews.pausedBlock() == null);

    // 2. Interactive TUI frame pauses an oversized code-block tail entry, then a mismatched
    // staged code block (different language / unrelated content) must NOT be promoted on cancel.
    h.shell.clearAssistantTail(alloc);
    h.shell.clearAssistantTail(alloc); // idempotent clear must not double-free
    var klin_code: std.ArrayList(u8) = .empty;
    defer klin_code.deinit(alloc);
    for (1..25) |i| {
        var line_buf: [32]u8 = undefined;
        try klin_code.appendSlice(alloc, try std.mem.print(&line_buf, "const KLIN{d:0>2} = {d};\n", .{ i, i }));
    }
    var klin_events = [_]assistant_presentation.Event{.{ .code_block = .{
        .language = @constCast("zig"),
        .code = klin_code.items,
    } }};
    transcript_store.setAssistantTail(&h.shell, alloc, try transcript_store.tailEntriesFromEvents(alloc, &klin_events));
    try h.renderTranscriptFrame();
    try h.flush();
    try std.testing.expect(h.shell.tail_block_previews.pausedBlock() != null);

    // Stage an unrelated code block with a different language and content.
    const wrong_events = try alloc.alloc(assistant_presentation.Event, 1);
    wrong_events[0] = .{ .code_block = .{
        .language = try alloc.dupe(u8, "python"),
        .code = try alloc.dupe(u8, "UNRELATED_STAGED_BLOCK = 1\n"),
    } };
    _ = h.shell.stageAssistantTailUpdate(alloc, .replace, &.{}, wrong_events);

    try h.shell.freezeAssistantTail(alloc, "cancel");
    try h.renderTranscriptFrame();
    try h.flush();
    try std.testing.expect(!try gridHasText(&h, "UNRELATED_STAGED_BLOCK"));
    _ = try findRowContaining(&h, "KLIN24");
}

test "closing an oversized paused block unlocks live updates for a same-kind follow-up block" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var probe_offset: u64 = 0;
    try h.shell.initViewport(&h.metrics, 1);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();

    // First oversized table stays held until it closes.
    try stream.push("| id | val |\n| --- | --- |\n");
    for (1..25) |i| {
        var buf: [48]u8 = undefined;
        try stream.push(try std.mem.print(&buf, "| TONE{d:0>2} | {d} |\n", .{ i, i }));
    }
    try std.testing.expect(!try gridHasText(&h, "TONE01"));
    try std.testing.expect(!try gridHasText(&h, "TONE24"));

    // Close table 1 (commits all 24 rows) and immediately start a second table (held until it closes).
    try stream.push("\n| next | val |\n| --- | --- |\n| TTWO01 | 1 |\n");
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    try std.testing.expect(!try gridHasText(&h, "TTWO01"));
    try stream.push("| TTWO02 | 2 |\n");
    try std.testing.expect(!try gridHasText(&h, "TTWO02"));
    try stream.push("\n");
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);
    _ = try findRowContaining(&h, "TTWO02");

    // Same check for two consecutive code blocks.
    try stream.push("```zig\n");
    for (1..25) |i| {
        var buf: [48]u8 = undefined;
        try stream.push(try std.mem.print(&buf, "const CONE{d:0>2} = {d};\n", .{ i, i }));
    }
    try std.testing.expect(!try gridHasText(&h, "CONE01"));
    try std.testing.expect(!try gridHasText(&h, "CONE24"));

    try stream.push("```\n\n```zig\nconst CTWO01 = 1;\n");
    try std.testing.expect(!try gridHasText(&h, "CTWO01"));
    try stream.push("const CTWO02 = 2;\n");
    try std.testing.expect(!try gridHasText(&h, "CTWO02"));
    try stream.push("```\n");
    try stream.finish();
    try feedPhysicalProbeFrom(&h, &probe, &probe_offset);

    try expectMarkersOnceInOrder(alloc, &h, &probe, "TONE", 24);
    try expectMarkersOnceInOrder(alloc, &h, &probe, "CONE", 24);
    _ = try findRowContaining(&h, "CTWO02");
}

test "shrinking from 155x79 to 80x24 while paused keeps fitting preview visible and preserves all 95 rows" {
    const alloc = std.testing.allocator;
    inline for (.{ false, true }) |is_table| {
        var h = try Harness.init(alloc, 155, 79, 4);
        defer h.deinit();
        var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
        defer probe.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval: approval_prompt.ApprovalPrompt = .{};
        defer approval.deinit(alloc);

        const renderFrame = struct {
            fn call(
                harness: *Harness,
                p: *PhysicalHistoryProbe,
                inp: *const InputRuntime,
                app: *const approval_prompt.ApprovalPrompt,
                generating: bool,
            ) !void {
                var ctx = defaultFooterContext(inp);
                ctx.stream.active = generating;
                if (generating) ctx.activity = .{ .turn_thinking = .{ .label = "Generating" } };
                harness.frame_redraw = true;
                try renderTestFooterWithContext(harness, app, &harness.frame_redraw, ctx);
                try capturePhysicalFrame(harness, p);
            }
        }.call;

        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "banner\n\n", .unknown_raw);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "┃ go\n\n", .unknown_raw);
        try renderFrame(&h, &probe, &input, &approval, true);

        var stream = DocumentStream{ .h = &h };
        defer stream.deinit();
        var table_cb = assistant_presentation.TableCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverTable };
        var code_cb = assistant_presentation.CodeBlockCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverCode };
        const completions = assistant_presentation.MarkdownCompletions{ .table = &table_cb, .code = &code_cb };

        const prefix = if (is_table) "STBL" else "SCOD";
        const opener = if (is_table) "INTRO_LINE\n\n| id | val |\n| --- | --- |\n" else "INTRO_LINE\n\n```zig\n";
        try stream.processor.pushWithCompletions(alloc, opener, &stream.formatted, completions);
        try stream.commitText(&stream.formatted);
        try applyProvisionalTail(&h, &stream.processor);
        try renderFrame(&h, &probe, &input, &approval, true);

        for (1..81) |i| {
            var buf: [64]u8 = undefined;
            const row = if (is_table)
                try std.mem.print(&buf, "| {s}{d:0>2} | v{d} |\n", .{ prefix, i, i })
            else
                try std.mem.print(&buf, "const {s}{d:0>2} = {d};\n", .{ prefix, i, i });
            try stream.processor.pushWithCompletions(alloc, row, &stream.formatted, completions);
            try stream.commitText(&stream.formatted);
            try applyProvisionalTail(&h, &stream.processor);
            try renderFrame(&h, &probe, &input, &approval, true);
        }
        // Shrink 155x79 -> 80x24 while block is held: intro stays visible and block remains held until close.
        try probe.grid.resize(80, 24);
        probe.history.clearRetainingCapacity();
        try h.vt.resize(80, 24);
        try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(80, 24, 4), true, null);
        try renderFrame(&h, &probe, &input, &approval, true);

        var first_marker: [16]u8 = undefined;
        const m01 = try std.mem.print(&first_marker, "{s}01", .{prefix});
        try std.testing.expect(!try gridHasText(&h, m01));

        // Rows 81..94 arrive while held: screen stays clean without partial block rows.
        for (81..95) |i| {
            var buf: [64]u8 = undefined;
            const row = if (is_table)
                try std.mem.print(&buf, "| {s}{d:0>2} | v{d} |\n", .{ prefix, i, i })
            else
                try std.mem.print(&buf, "const {s}{d:0>2} = {d};\n", .{ prefix, i, i });
            try stream.processor.pushWithCompletions(alloc, row, &stream.formatted, completions);
            try stream.commitText(&stream.formatted);
            try applyProvisionalTail(&h, &stream.processor);
            try renderFrame(&h, &probe, &input, &approval, true);
            try std.testing.expect(!try gridHasText(&h, m01));
        }

        const closing = if (is_table)
            "| STBL95 | v95 |\n\nAFTER_PROSE done.\n"
        else
            "const SCOD95 = 95;\n```\n\nAFTER_PROSE done.\n";
        try stream.processor.pushWithCompletions(alloc, closing, &stream.formatted, completions);
        try stream.commitText(&stream.formatted);
        try stream.processor.flushWithCompletions(alloc, &stream.formatted, completions);
        try stream.commitText(&stream.formatted);
        try applyProvisionalTail(&h, &stream.processor);
        try renderFrame(&h, &probe, &input, &approval, false);

        try expectMarkersOnceInOrder(alloc, &h, &probe, prefix, 95);
        _ = try findRowContaining(&h, "AFTER_PROSE");
    }
}

test "cancelling a paused table with committed rows in scrollback does not hit InvalidFrameScrollPlan" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(alloc);

    const renderFrame = struct {
        fn call(
            harness: *Harness,
            p: *PhysicalHistoryProbe,
            inp: *const InputRuntime,
            app: *const approval_prompt.ApprovalPrompt,
            generating: bool,
        ) !void {
            var ctx = defaultFooterContext(inp);
            ctx.stream.active = generating;
            if (generating) ctx.activity = .{ .turn_thinking = .{ .label = "Generating" } };
            harness.frame_redraw = true;
            try renderTestFooterWithContext(harness, app, &harness.frame_redraw, ctx);
            try capturePhysicalFrame(harness, p);
        }
    }.call;

    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "banner\n\n", .unknown_raw);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "┃ Stream the block.\n\n", .unknown_raw);
    try renderFrame(&h, &probe, &input, &approval, true);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();
    var table_cb = assistant_presentation.TableCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverTable };
    var code_cb = assistant_presentation.CodeBlockCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverCode };
    const completions = assistant_presentation.MarkdownCompletions{ .table = &table_cb, .code = &code_cb };

    try stream.processor.pushWithCompletions(alloc, "Intro prose.\n\n| id | val |\n| --- | --- |\n", &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    try renderFrame(&h, &probe, &input, &approval, true);

    for (1..61) |i| {
        var buf: [64]u8 = undefined;
        const row = try std.mem.print(&buf, "| XTBL{d:0>2} | {d} |\n", .{ i, i });
        try stream.processor.pushWithCompletions(alloc, row, &stream.formatted, completions);
        try stream.commitText(&stream.formatted);
        try applyProvisionalTail(&h, &stream.processor);
        try renderFrame(&h, &probe, &input, &approval, true);
    }
    try std.testing.expect(!try gridHasText(&h, "XTBL01"));
    try std.testing.expect(!try gridHasText(&h, "XTBL60"));

    // Mirrors Esc Esc cancellation: flush held table into committed transcript, append Cancelled line, drop Generating activity row, then paint.
    try stream.processor.flushWithCompletions(alloc, &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "▪ Cancelled · What can fx do differently?\n", .unknown_raw);
    try renderFrame(&h, &probe, &input, &approval, false);
    if (h.shell.render_requests.hasPending()) {
        try renderFrame(&h, &probe, &input, &approval, false);
    }

    try expectMarkersOnceInOrder(alloc, &h, &probe, "XTBL", 60);
    _ = try findRowContaining(&h, "Cancelled");
}

test "held 60-line code block streamed in 8-byte chunks at 80x24 keeps preview and commits all 60 lines once in order" {
    const alloc = std.testing.allocator;
    inline for (.{ true, false }) |close_fence| {
        var h = try Harness.init(alloc, 80, 24, 4);
        defer h.deinit();
        var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
        defer probe.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval: approval_prompt.ApprovalPrompt = .{};
        defer approval.deinit(alloc);

        const renderFrame = struct {
            fn call(
                harness: *Harness,
                p: *PhysicalHistoryProbe,
                inp: *const InputRuntime,
                app: *const approval_prompt.ApprovalPrompt,
                generating: bool,
            ) !void {
                var ctx = defaultFooterContext(inp);
                ctx.transcript_depth = harness.shell.transcriptPresentationDepth();
                ctx.stream.active = generating;
                if (generating) ctx.activity = .{ .turn_thinking = .{ .label = "Generating" } };
                harness.frame_redraw = true;
                try renderTestFooterWithContext(harness, app, &harness.frame_redraw, ctx);
                try capturePhysicalFrame(harness, p);
            }
        }.call;

        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "banner\n\n", .unknown_raw);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "┃ first turn please\n\n", .unknown_raw);
        try renderFrame(&h, &probe, &input, &approval, true);

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(alloc);
        try payload.appendSlice(alloc, "Intro text BEFORE-BLOCK.\n\n```python\n");
        for (1..61) |i| {
            var line_buf: [32]u8 = undefined;
            try payload.appendSlice(alloc, try std.mem.print(&line_buf, "CLN{d:0>2} code line\n", .{i}));
        }
        if (close_fence) {
            try payload.appendSlice(alloc, "```\n\nAfter block prose AFTER-BLOCK.\n");
        }

        var stream = DocumentStream{ .h = &h };
        defer stream.deinit();
        var table_cb = assistant_presentation.TableCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverTable };
        var code_cb = assistant_presentation.CodeBlockCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverCode };
        const completions = assistant_presentation.MarkdownCompletions{ .table = &table_cb, .code = &code_cb };

        var pos: usize = 0;
        while (pos < payload.items.len) {
            const end = @min(pos + 8, payload.items.len);
            try stream.processor.pushWithCompletions(alloc, payload.items[pos..end], &stream.formatted, completions);
            try stream.commitText(&stream.formatted);
            try applyProvisionalTail(&h, &stream.processor);
            try renderFrame(&h, &probe, &input, &approval, true);
            if (stream.processor.heldBlockProgress() != null) {
                try std.testing.expect(!try gridHasText(&h, "CLN01"));
            }
            pos = end;
        }

        try stream.processor.flushWithCompletions(alloc, &stream.formatted, completions);
        try stream.commitText(&stream.formatted);
        try applyProvisionalTail(&h, &stream.processor);
        try renderFrame(&h, &probe, &input, &approval, false);
        for (0..8) |_| {
            if (!h.shell.render_requests.hasPending()) break;
            try renderFrame(&h, &probe, &input, &approval, false);
        }

        try expectMarkersOnceInOrder(alloc, &h, &probe, "CLN", 60);
        if (close_fence) _ = try findRowContaining(&h, "AFTER-BLOCK");
    }
}

test "dropped stream during held table at 40x12 with wrapped retry banner commits received rows without blank scrollback" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(alloc);

    const renderFrame = struct {
        fn call(
            harness: *Harness,
            p: *PhysicalHistoryProbe,
            inp: *const InputRuntime,
            app: *const approval_prompt.ApprovalPrompt,
            generating: bool,
            label: ?[]const u8,
            tone: activity_runtime.ActivityProjection.Tone,
        ) !void {
            var ctx = defaultFooterContext(inp);
            ctx.transcript_depth = harness.shell.transcriptPresentationDepth();
            ctx.stream.active = generating;
            if (label) |text| ctx.activity = .{ .turn_thinking = .{ .label = text, .tone = tone } };
            harness.frame_redraw = true;
            try renderTestFooterWithContext(harness, app, &harness.frame_redraw, ctx);
            try capturePhysicalFrame(harness, p);
        }
    }.call;

    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "banner\n\n", .unknown_raw);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "┃ first turn please\n\n", .unknown_raw);
    try renderFrame(&h, &probe, &input, &approval, true, "Generating", .thinking);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();
    var table_cb = assistant_presentation.TableCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverTable };
    var code_cb = assistant_presentation.CodeBlockCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverCode };
    const completions = assistant_presentation.MarkdownCompletions{ .table = &table_cb, .code = &code_cb };

    try stream.processor.pushWithCompletions(alloc, "Intro text BEFORE-BLOCK.\n\n| Key | Value |\n| --- | --- |\n", &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    try renderFrame(&h, &probe, &input, &approval, true, "Generating", .thinking);

    for (1..41) |i| {
        var row_buf: [64]u8 = undefined;
        const row = try std.mem.print(&row_buf, "| DRP{d:0>2} | alpha {d:0>2} |\n", .{ i, i });
        try stream.processor.pushWithCompletions(alloc, row, &stream.formatted, completions);
        try stream.commitText(&stream.formatted);
        try applyProvisionalTail(&h, &stream.processor);
        try renderFrame(&h, &probe, &input, &approval, true, "Generating", .thinking);
    }
    try std.testing.expect(!try gridHasText(&h, "DRP01"));

    // At 40x12, the wrapped warning retry notice shrinks the reply area while the table is held.
    try renderFrame(&h, &probe, &input, &approval, true, "⚠ Connection lost · retrying in 1s (try 2)", .warning);
    try std.testing.expect(!try gridHasText(&h, "DRP01"));

    // Flush the held table and append the restart notice (verifying clean commit without blank scrollback).
    try stream.processor.flushWithCompletions(alloc, &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "↻ Restarted the answer\n", .unknown_raw);
    try renderFrame(&h, &probe, &input, &approval, true, "Connection lost · retrying (try 2)", .thinking);
    for (0..8) |_| {
        if (!h.shell.render_requests.hasPending()) break;
        try renderFrame(&h, &probe, &input, &approval, true, "Connection lost · retrying (try 2)", .thinking);
    }

    try expectMarkersOnceInOrder(alloc, &h, &probe, "DRP", 40);
    _ = try findRowContaining(&h, "Restarted the answer");
}

test "empty-view anchor with history_slice_bytes cap settles multi-slice held code block without losing lines" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    h.shell.history_slice_bytes = 512;
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(alloc);

    const renderFrame = struct {
        fn call(
            harness: *Harness,
            p: *PhysicalHistoryProbe,
            inp: *const InputRuntime,
            app: *const approval_prompt.ApprovalPrompt,
            generating: bool,
        ) !void {
            var ctx = defaultFooterContext(inp);
            ctx.transcript_depth = harness.shell.transcriptPresentationDepth();
            ctx.stream.active = generating;
            if (generating) ctx.activity = .{ .turn_thinking = .{ .label = "Generating" } };
            harness.frame_redraw = true;
            try renderTestFooterWithContext(harness, app, &harness.frame_redraw, ctx);
            try capturePhysicalFrame(harness, p);
        }
    }.call;

    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "banner\n\n", .unknown_raw);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "┃ go\n\n", .unknown_raw);
    try renderFrame(&h, &probe, &input, &approval, true);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();
    var table_cb = assistant_presentation.TableCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverTable };
    var code_cb = assistant_presentation.CodeBlockCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverCode };
    const completions = assistant_presentation.MarkdownCompletions{ .table = &table_cb, .code = &code_cb };

    // Push intro + 15 code lines to scroll the intro rows into scrollback, then clear the tail
    // so the anchor has zero visible rows on screen while anchor.flow.len > 0.
    try stream.processor.pushWithCompletions(alloc, "Intro prose.\n\n```python\n", &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    for (1..16) |i| {
        var buf: [32]u8 = undefined;
        try stream.processor.pushWithCompletions(alloc, try std.mem.print(&buf, "MSC{d:0>2} code line\n", .{i}), &stream.formatted, completions);
        try stream.commitText(&stream.formatted);
        try applyProvisionalTail(&h, &stream.processor);
        try renderFrame(&h, &probe, &input, &approval, true);
    }
    h.shell.clearAssistantTail(alloc);
    try renderFrame(&h, &probe, &input, &approval, true);
    try std.testing.expect(!try gridHasText(&h, "MSC01"));

    // Now commit the full 60-line code block and settle across multiple history slices.
    for (16..61) |i| {
        var buf: [32]u8 = undefined;
        try stream.processor.pushWithCompletions(alloc, try std.mem.print(&buf, "MSC{d:0>2} code line\n", .{i}), &stream.formatted, completions);
        try stream.commitText(&stream.formatted);
    }
    try stream.processor.pushWithCompletions(alloc, "```\n\nDONE_MULTI\n", &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try stream.processor.flushWithCompletions(alloc, &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    try renderFrame(&h, &probe, &input, &approval, false);
    for (0..32) |_| {
        if (!h.shell.render_requests.hasPending()) break;
        try renderFrame(&h, &probe, &input, &approval, false);
    }

    try expectMarkersOnceInOrder(alloc, &h, &probe, "MSC", 60);
    _ = try findRowContaining(&h, "DONE_MULTI");
}

const s4_chunks = blk: {
    @setEvalBranchQuota(2000000);
    var chunks: [105][]const u8 = undefined;
    var n: usize = 0;
    chunks[n] = "| name | value |\n";
    n += 1;
    chunks[n] = "| --- | --- |\n";
    n += 1;
    for (1..51) |i| {
        chunks[n] = std.fmt.comptimePrint("| row {d} | {d} |\n", .{ i, i });
        n += 1;
    }
    chunks[n] = "```zig\n";
    n += 1;
    for (1..51) |i| {
        chunks[n] = std.fmt.comptimePrint("const v_{d} = {d};\n", .{ i, i });
        n += 1;
    }
    chunks[n] = "```\n";
    n += 1;
    chunks[n] = "Done.\n";
    n += 1;
    break :blk chunks;
};
const s4_text = blk: {
    @setEvalBranchQuota(2000000);
    var text: []const u8 = "";
    for (s4_chunks) |chunk| text = text ++ chunk;
    break :blk text;
};

test "a streamed table and code block match their one-push commit with no extra blank rows" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    var live = DocumentStream{ .h = &h };
    defer live.deinit();
    for (s4_chunks) |chunk| try live.push(chunk);
    try live.finish();

    var reference = try Harness.init(alloc, 120, 40, 4);
    defer reference.deinit();
    try reference.shell.initViewport(&reference.metrics, 1);
    var whole = DocumentStream{ .h = &reference };
    defer whole.deinit();
    try whole.push(s4_text);
    try whole.finish();

    try std.testing.expect(historyOffset(&reference) > 0);
    try std.testing.expect(historyOffset(&h) > 0);
    try std.testing.expectEqual(historyOffset(&reference), historyOffset(&h));
    var live_text: std.ArrayList(u8) = .empty;
    defer live_text.deinit(alloc);
    var reference_text: std.ArrayList(u8) = .empty;
    defer reference_text.deinit(alloc);
    try appendScreenText(&h, &live_text);
    try appendScreenText(&reference, &reference_text);
    try std.testing.expectEqualStrings(reference_text.items, live_text.items);
}

fn countPresentTableRows(
    alloc: Allocator,
    h: *Harness,
    probe: *PhysicalHistoryProbe,
    row_count: usize,
) !usize {
    const screen = try captureTrimmedGrid(h, alloc);
    defer alloc.free(screen);
    var present: usize = 0;
    for (1..row_count + 1) |i| {
        var marker_buf: [16]u8 = undefined;
        const marker = try std.mem.print(&marker_buf, "row {d:0>2}", .{i});
        if (std.mem.find(u8, probe.history.items, marker) != null or
            std.mem.find(u8, screen, marker) != null)
        {
            present += 1;
        }
    }
    return present;
}

test "a 49-row open table never loses visible rows when it commits" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 40, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);

    const renderFrame = struct {
        fn call(
            harness: *Harness,
            p: *PhysicalHistoryProbe,
            inp: *const InputRuntime,
            app: *const approval_prompt.ApprovalPrompt,
            generating: bool,
        ) !void {
            var ctx = defaultFooterContext(inp);
            ctx.transcript_depth = harness.shell.transcriptPresentationDepth();
            if (generating) ctx.activity = .{ .turn_thinking = .{ .label = "Generating" } };
            harness.frame_redraw = true;
            try renderTestFooterWithContext(harness, app, &harness.frame_redraw, ctx);
            try capturePhysicalFrame(harness, p);
        }
    }.call;

    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try capturePhysicalFrame(&h, &probe);

    for (1..42) |i| {
        var buf: [32]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "intro {d:0>2}\n", .{i}), .unknown_raw);
        if (i % 4 == 0 or i == 41) try renderFrame(&h, &probe, &input, &approval, false);
    }
    try renderFrame(&h, &probe, &input, &approval, false);
    try std.testing.expect(historyOffset(&h) > 0);
    try std.testing.expect(probe.history.items.len > 0);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();
    var table_cb = assistant_presentation.TableCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverTable };
    var code_cb = assistant_presentation.CodeBlockCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverCode };
    const completions = assistant_presentation.MarkdownCompletions{ .table = &table_cb, .code = &code_cb };

    try stream.processor.pushWithCompletions(alloc, "| name | value |\n| --- | --- |\n", &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    try renderFrame(&h, &probe, &input, &approval, true);

    for (1..49) |i| {
        var row_buf: [32]u8 = undefined;
        const chunk = try std.mem.print(&row_buf, "| row {d:0>2} | {d} |\n", .{ i, i });
        try stream.processor.pushWithCompletions(alloc, chunk, &stream.formatted, completions);
        try stream.commitText(&stream.formatted);
        try applyProvisionalTail(&h, &stream.processor);
        try renderFrame(&h, &probe, &input, &approval, true);
        // Open table rows stay held until closure (UI-3.6).
        try std.testing.expectEqual(@as(usize, 0), try countPresentTableRows(alloc, &h, &probe, 49));
    }

    try stream.processor.pushWithCompletions(alloc, "| row 49 | 49 |\n\nDone.\n", &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    try renderFrame(&h, &probe, &input, &approval, true);
    const at_commit = try countPresentTableRows(alloc, &h, &probe, 49);
    try std.testing.expectEqual(@as(usize, 49), at_commit);

    try stream.processor.flushWithCompletions(alloc, &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    try renderFrame(&h, &probe, &input, &approval, false);
    const after_finish = try countPresentTableRows(alloc, &h, &probe, 49);
    try std.testing.expectEqual(@as(usize, 49), after_finish);
}

test "a 49-row open table committing mid-growth into a code block never loses visible rows" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 40, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);

    const renderFrame = struct {
        fn call(
            harness: *Harness,
            p: *PhysicalHistoryProbe,
            inp: *const InputRuntime,
            app: *const approval_prompt.ApprovalPrompt,
            generating: bool,
        ) !void {
            var ctx = defaultFooterContext(inp);
            ctx.transcript_depth = harness.shell.transcriptPresentationDepth();
            if (generating) ctx.activity = .{ .turn_thinking = .{ .label = "Generating" } };
            harness.frame_redraw = true;
            try renderTestFooterWithContext(harness, app, &harness.frame_redraw, ctx);
            try capturePhysicalFrame(harness, p);
        }
    }.call;

    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try capturePhysicalFrame(&h, &probe);

    for (1..42) |i| {
        var buf: [32]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "intro {d:0>2}\n", .{i}), .unknown_raw);
        if (i % 4 == 0 or i == 41) try renderFrame(&h, &probe, &input, &approval, false);
    }
    try renderFrame(&h, &probe, &input, &approval, false);

    var stream = DocumentStream{ .h = &h };
    defer stream.deinit();
    var table_cb = assistant_presentation.TableCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverTable };
    var code_cb = assistant_presentation.CodeBlockCompletion{ .ctx = &stream, .deliver = DocumentStream.deliverCode };
    const completions = assistant_presentation.MarkdownCompletions{ .table = &table_cb, .code = &code_cb };

    try stream.processor.pushWithCompletions(alloc, "| name | value |\n| --- | --- |\n", &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    try renderFrame(&h, &probe, &input, &approval, true);

    for (1..21) |i| {
        var row_buf: [32]u8 = undefined;
        const chunk = try std.mem.print(&row_buf, "| row {d:0>2} | {d} |\n", .{ i, i });
        try stream.processor.pushWithCompletions(alloc, chunk, &stream.formatted, completions);
        try stream.commitText(&stream.formatted);
        try applyProvisionalTail(&h, &stream.processor);
        try renderFrame(&h, &probe, &input, &approval, true);
        try std.testing.expectEqual(@as(usize, 0), try countPresentTableRows(alloc, &h, &probe, 49));
    }

    var rest: std.ArrayList(u8) = .empty;
    defer rest.deinit(alloc);
    for (21..50) |i| {
        var row_buf: [32]u8 = undefined;
        try rest.appendSlice(alloc, try std.mem.print(&row_buf, "| row {d:0>2} | {d} |\n", .{ i, i }));
    }
    try rest.appendSlice(alloc, "```zig\nconst v_1 = 1;\nconst v_2 = 2;\nconst v_3 = 3;\nconst v_4 = 4;\nconst v_5 = 5;\n");
    try stream.processor.pushWithCompletions(alloc, rest.items, &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    try renderFrame(&h, &probe, &input, &approval, true);
    const at_commit = try countPresentTableRows(alloc, &h, &probe, 49);
    try std.testing.expectEqual(@as(usize, 49), at_commit);
    const max_seen: usize = at_commit;

    try stream.processor.pushWithCompletions(alloc, "```\n\nDone.\n", &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    try renderFrame(&h, &probe, &input, &approval, false);
    try stream.processor.flushWithCompletions(alloc, &stream.formatted, completions);
    try stream.commitText(&stream.formatted);
    try applyProvisionalTail(&h, &stream.processor);
    try renderFrame(&h, &probe, &input, &approval, false);
    const after_finish = try countPresentTableRows(alloc, &h, &probe, 49);
    try std.testing.expect(after_finish >= max_seen);
    try std.testing.expectEqual(@as(usize, 49), after_finish);
}

test "entry-bound shimmer is suppressed when footer banner covers its row" {
    var h = try Harness.init(std.testing.allocator, 80, 12, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, h.shell.layout.content_bottom);
    _ = try appendCompletedToolStatus(&h, "bottom status row");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const status_row = try findRowContaining(&h, "bottom status row");
    try std.testing.expect(status_row < try findFirstDividerRowAfter(&h, status_row));

    var ctx = defaultFooterContext(&input);
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    try std.testing.expectEqual(status_row, try findRowContaining(&h, "bottom status row"));

    ctx.steering_messages = &.{"pending steering"};
    ctx.steering_waits_for_boundary = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    try expectGridContains(&h, "pending steering");
    try std.testing.expect(!h.shell.shimmer_active);
}

test "footer banner keeps a gap after entry-bound activity" {
    var h = try Harness.init(std.testing.allocator, 96, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 6);
    _ = try appendCompletedToolStatus(&h, "Opening file");
    try h.renderTranscriptFrame();

    var ctx = defaultFooterContext(&input);
    ctx.steering_messages = &.{"pending steering"};
    ctx.steering_waits_for_boundary = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const activity_row = try findRowContaining(&h, "Opening file");
    const banner_row = try findRowContaining(&h, "pending steering");
    try expectExactlyOneBlankRowBetween(&h, activity_row, banner_row);
    try std.testing.expect(!h.shell.shimmer_active);
}

test "footer banner reserves blank row after bottom entry-bound activity" {
    var h = try Harness.init(std.testing.allocator, 96, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    var filler: std.ArrayList(u8) = .empty;
    defer filler.deinit(h.alloc);
    var line: u16 = 0;
    while (line < h.shell.layout.content_bottom - 2) : (line += 1) {
        try filler.appendSlice(h.alloc, "paragraph line\n");
    }
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, filler.items, .subagent_status);
    _ = try appendCompletedToolStatus(&h, "Creating project");
    try h.renderTranscriptFrame();
    try h.flush();

    const bottom_activity_row = try findRowContaining(&h, "Creating project");
    try std.testing.expectEqual(h.shell.layout.content_bottom, bottom_activity_row);

    var ctx = defaultFooterContext(&input);
    ctx.steering_messages = &.{"pending steering"};
    ctx.steering_waits_for_boundary = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const activity_row = try findRowContaining(&h, "Creating project");
    const banner_row = try findRowContaining(&h, "pending steering");
    try expectExactlyOneBlankRowBetween(&h, activity_row, banner_row);
    try std.testing.expect(!h.shell.shimmer_active);

    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const activity_row_after = try findRowContaining(&h, "Creating project");
    const banner_row_after = try findRowContaining(&h, "pending steering");
    try expectExactlyOneBlankRowBetween(&h, activity_row_after, banner_row_after);
    try std.testing.expect(!h.shell.shimmer_active);
}

test "banner-suppressed overlay restore keeps reserved footer gap" {
    var h = try Harness.init(std.testing.allocator, 96, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    var filler: std.ArrayList(u8) = .empty;
    defer filler.deinit(h.alloc);
    var line: u16 = 0;
    while (line < h.shell.layout.content_bottom - 2) : (line += 1) {
        try filler.appendSlice(h.alloc, "paragraph line\n");
    }
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, filler.items, .subagent_status);
    _ = try appendCompletedToolStatus(&h, "Creating project");
    try h.renderTranscriptFrame();
    try h.flush();

    var ctx = defaultFooterContext(&input);
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    try std.testing.expect(!h.shell.shimmer_active);

    ctx.steering_messages = &.{"pending steering"};
    ctx.steering_waits_for_boundary = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const activity_row = try findRowContaining(&h, "Creating project");
    const banner_row = try findRowContaining(&h, "pending steering");
    try expectExactlyOneBlankRowBetween(&h, activity_row, banner_row);
    try std.testing.expect(!h.shell.shimmer_active);
}

test "thinking shimmer reserves assistant-gap rows and clears back to stable footer" {
    var h = try Harness.init(std.testing.allocator, 80, 22, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 12);
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, "prompt\n", true, .subagent_status);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const footer_idle = try findFirstDividerRowAfter(&h, 1);

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    const footer_thinking = try findFirstDividerRowAfter(&h, 1);
    const thinking_row = try findRowContaining(&h, "Working");
    try std.testing.expect(footer_thinking > footer_idle);
    try expectExactlyOneBlankRowBetween(&h, thinking_row, footer_thinking);

    ctx.stream.active = false;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    const footer_after = try findFirstDividerRowAfter(&h, 1);
    try std.testing.expectEqual(footer_idle, footer_after);
}

test "completed presentation tail keeps activity slot until turn summary" {
    var h = try Harness.init(std.testing.allocator, 80, 22, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 4);
    const prompt = try h.alloc.dupe(u8, "explain the renderer");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = prompt, .images = &.{} });
    try h.renderTranscriptFrame();

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    ctx.stream.turn_started_ms = 1_000;
    ctx.stream.token_progress = .{ .input_tokens = 200, .output_tokens = 118 };
    ctx.now_ms = 5_000;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const user_row = try findRowContaining(&h, "explain the renderer");
    const thinking_row = try findRowContaining(&h, "Working");
    try expectOnlyBlankRowsBetween(&h, user_row, thinking_row);
    const footer_during_thinking = try findFirstDividerRowAfter(&h, thinking_row);
    try expectExactlyOneBlankRowBetween(&h, thinking_row, footer_during_thinking);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, "assistant starts here");
    try h.renderTranscriptFrame();
    ctx.stream.active = false;
    ctx.completed_assistant_presentation_tail = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const assistant_row = try findRowContaining(&h, "assistant starts here");
    try expectGridNotContains(&h, "Working");
    try expectGridContains(&h, "• Generating (4s) (↑200 ↓118)");
    const generating_row = try findRowContaining(&h, "• Generating (4s) (↑200 ↓118)");
    try expectOnlyBlankRowsBetween(&h, assistant_row, generating_row);
    const footer_after_assistant = try findFirstDividerRowAfter(&h, generating_row);
    try expectExactlyOneBlankRowBetween(&h, generating_row, footer_after_assistant);

    try std.testing.expect(!h.shell.transcript_band_dirty);
    try std.testing.expect(!h.shell.render_requests.hasPending());
    _ = try h.shell.appendTurnSummaryEntry(h.alloc, .{
        .thinking_duration_ms = 1_000,
        .turn_duration_ms = 4_000,
        .token_progress = .{ .input_tokens = 200, .output_tokens = 118 },
    });
    try h.renderTranscriptFrameIfDirty();
    try h.flush();
    try expectGridContains(&h, "  4s (↑200 ↓118)");
    ctx.completed_assistant_presentation_tail = false;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    try expectGridNotContains(&h, "Working");
    try expectGridNotContains(&h, "Generating");
    const summary_row = try findRowContaining(&h, "  4s (↑200 ↓118)");
    const footer_after_summary = try findFirstDividerRowAfter(&h, summary_row);
    try expectExactlyOneBlankRowBetween(&h, summary_row, footer_after_summary);
}

test "thinking shimmer keeps a gap after completed tool status" {
    var h = try Harness.init(std.testing.allocator, 96, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 6);
    _ = try appendCompletedToolStatus(&h, "Listed src");
    try h.renderTranscriptFrame();

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const status_row = try findRowContaining(&h, "Listed src");
    const thinking_row = try findRowContaining(&h, "Working");
    try expectExactlyOneBlankRowBetween(&h, status_row, thinking_row);
}

test "active tool status stays above the thinking slot" {
    var h = try Harness.init(std.testing.allocator, 96, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 6);
    _ = try appendCompletedToolStatus(&h, "Running read_file");
    try h.renderTranscriptFrame();

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const status_row = try findRowContaining(&h, "Running read_file");
    const thinking_row = try findRowContaining(&h, "Working");
    try std.testing.expect(status_row < thinking_row);
    try expectExactlyOneBlankRowBetween(&h, status_row, thinking_row);
    const footer_row = try findFirstDividerRowAfter(&h, thinking_row);
    try expectExactlyOneBlankRowBetween(&h, thinking_row, footer_row);
}

test "assistant paragraph keeps a gap after completed tool status" {
    var h = try Harness.init(std.testing.allocator, 96, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 6);
    _ = try appendCompletedToolStatus(&h, "Listed project");
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, "assistant paragraph");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const status_row = try findRowContaining(&h, "Listed project");
    const assistant_row = try findRowContaining(&h, "assistant paragraph");
    try expectExactlyOneBlankRowBetween(&h, status_row, assistant_row);
}

test "assistant paragraph replaces thinking gap after completed tool status" {
    var h = try Harness.init(std.testing.allocator, 96, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 6);
    _ = try appendCompletedToolStatus(&h, "Inspected file");
    try h.renderTranscriptFrame();

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const status_row = try findRowContaining(&h, "Inspected file");
    const thinking_row = try findRowContaining(&h, "Working");
    try expectExactlyOneBlankRowBetween(&h, status_row, thinking_row);

    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, "\nassistant paragraph after inspect");
    try h.renderTranscriptFrameIfDirty();

    ctx.stream.active = false;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const status_after = try findRowContaining(&h, "Inspected file");
    const assistant_row = try findRowContaining(&h, "assistant paragraph after inspect");
    try expectExactlyOneBlankRowBetween(&h, status_after, assistant_row);
    try expectGridNotContains(&h, "Working");
}

test "assistant paragraph and next tool keep one gap after inspected tool" {
    var h = try Harness.init(std.testing.allocator, 96, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 6);
    _ = try appendCompletedToolStatus(&h, "Inspected file");
    try h.renderTranscriptFrame();

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const inspected_row = try findRowContaining(&h, "Inspected file");
    const thinking_row = try findRowContaining(&h, "Working");
    try expectExactlyOneBlankRowBetween(&h, inspected_row, thinking_row);

    _ = try h.shell.streamAssistantChunk(
        h.alloc,
        &h.metrics,
        "\nassistant paragraph after inspect\nwith more detail\nand a final line",
    );
    _ = try appendCompletedToolStatus(&h, "Creating project");
    try h.renderTranscriptFrameIfDirty();

    ctx.stream.active = false;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const inspected_after = try findRowContaining(&h, "Inspected file");
    const assistant_row = try findRowContaining(&h, "assistant paragraph after inspect");
    const creating_row = try findRowContaining(&h, "Creating project");
    try expectExactlyOneBlankRowBetween(&h, inspected_after, assistant_row);
    try expectRowEmpty(&h, assistant_row + 3);
    // The group's only row is its header, one blank row after the paragraph.
    try expectRowTrimmedEquals(&h, assistant_row + 4, "● Creating project");
    try std.testing.expectEqual(assistant_row + 4, creating_row);
    try expectGridNotContains(&h, "Working");
}

test "thinking shimmer keeps a gap after assistant text" {
    var h = try Harness.init(std.testing.allocator, 96, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 6);
    const assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&h.shell, h.alloc);
    const segs = transcript_store.lookupAssistantSegments(&h.shell, assistant_id) orelse unreachable;
    try segs.text.appendSlice(h.alloc, "assistant text\n");
    try h.renderTranscriptFrame();

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const assistant_row = try findRowContaining(&h, "assistant text");
    const thinking_row = try findRowContaining(&h, "Working");
    try expectExactlyOneBlankRowBetween(&h, assistant_row, thinking_row);
}

test "thinking shimmer appears after bottom assistant text ending mid-row" {
    var h = try Harness.init(std.testing.allocator, 80, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(h.alloc);
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const line = try h.alloc.print("filler line {d}\n", .{i});
        defer h.alloc.free(line);
        try body.appendSlice(h.alloc, line);
    }
    try body.appendSlice(h.alloc, "final assistant tail");
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, body.items);
    try h.renderTranscriptFrame();

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const final_row = try findRowContaining(&h, "final assistant tail");
    const thinking_row = try findRowContaining(&h, "Working");
    try expectOnlyBlankRowsBetween(&h, final_row, thinking_row);
    const footer_row = try findFirstDividerRowAfter(&h, thinking_row);
    try expectExactlyOneBlankRowBetween(&h, thinking_row, footer_row);
}

test "thinking shimmer does not erase user row reclaimed from stale footer" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 6);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const prompt = try h.alloc.dupe(u8, "stale footer row repro");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = prompt, .images = &.{} });
    try h.renderTranscriptFrame();
    try h.flush();
    const user_row_before = try findRowContaining(&h, "stale footer row repro");

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const user_row_after = try findRowContaining(&h, "stale footer row repro");
    try std.testing.expectEqual(user_row_before, user_row_after);
    const thinking_row = try findRowContaining(&h, "Working");
    try std.testing.expect(thinking_row > user_row_after);
}

test "thinking shimmer reserves space when submitted user card ends at viewport bottom" {
    var h = try Harness.init(std.testing.allocator, 80, 14, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(
        h.alloc,
        "history 1\nhistory 2\nhistory 3\nhistory 4\nhistory 5\nhistory 6\nhistory 7\nhistory 8\n",
        .subagent_status,
    );
    const prompt = try h.alloc.dupe(u8, "bottom prompt");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = prompt, .images = &.{} });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const user_row_before = try findRowContaining(&h, "bottom prompt");
    try std.testing.expectEqual(h.shell.layout.content_bottom, user_row_before);

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const user_row_after = try findRowContaining(&h, "bottom prompt");
    const thinking_row = try findRowContaining(&h, "Working");
    try std.testing.expectEqual(user_row_after + 2, thinking_row);
    try expectRowEmpty(&h, user_row_after + 1);
}

test "footer repaint is not skipped after transcript repaint clears footer rows" {
    var h = try Harness.init(std.testing.allocator, 80, 22, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 12);
    const body_id = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "body\n", .subagent_status);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const first_footer_row = try findFirstDividerRowAfter(&h, 1);
    try expectGridContains(&h, "test-model");

    try std.testing.expect(try h.shell.updateRawBytesEntry(h.alloc, body_id, "copy\n"));
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const second_footer_row = try findFirstDividerRowAfter(&h, 1);
    try std.testing.expectEqual(first_footer_row, second_footer_row);
    try expectGridContains(&h, "test-model");
    try std.testing.expect(!h.shell.footer_viewport.externally_invalidated);
}

test "footer clean path repaints when external invalidation is set" {
    var h = try Harness.init(std.testing.allocator, 80, 22, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 12);
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, "body\n", true, .subagent_status);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    h.shell.footer_viewport.invalidateAfterExternalClear();
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(!h.shell.footer_viewport.externally_invalidated);
    try expectGridContains(&h, "test-model");
}

test "image badge stays inside user card block without extra gap" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    const text = try h.alloc.dupe(u8, "describe this [Image #1]");
    var turn_handed_off = false;
    errdefer if (!turn_handed_off) h.alloc.free(text);

    const images = try h.alloc.alloc(types.ImageAttachment, 1);
    errdefer if (!turn_handed_off) h.alloc.free(images);
    images[0] = .{
        .id = 1,
        .path = try h.alloc.dupe(u8, "/tmp/test-image.png"),
        .media_type = try h.alloc.dupe(u8, "image/png"),
    };
    errdefer if (!turn_handed_off) h.alloc.free(images[0].path);
    errdefer if (!turn_handed_off) h.alloc.free(images[0].media_type);

    const turn: types.UserTurn = .{
        .text = text,
        .images = images,
    };

    try h.shell.initViewport(&h.metrics, 10);
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, turn);
    turn_handed_off = true;
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "assistant follows\n", .subagent_status);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const prompt_row = try findRowContaining(&h, "describe this");
    const image_row = try findRowContaining(&h, "[Image 1]");
    const assistant_row = try findRowContaining(&h, "assistant follows");
    try std.testing.expectEqual(prompt_row, image_row);
    try std.testing.expect(assistant_row > prompt_row);
    try std.testing.expectEqual(prompt_row + 2, assistant_row);
    try expectRowEmpty(&h, prompt_row + 1);
    const footer_row = try findFirstDividerRowAfter(&h, assistant_row);
    try std.testing.expect(footer_row == assistant_row + 1 or footer_row == assistant_row + 2);
    if (footer_row == assistant_row + 2) try expectRowEmpty(&h, assistant_row + 1);
}

fn appendImageTurn(h: *Harness, id: usize, path: []const u8, label: []const u8) !void {
    const text = try h.alloc.print("[Image #{d}] {s}", .{ id, label });
    errdefer h.alloc.free(text);
    const images = try h.alloc.alloc(types.ImageAttachment, 1);
    errdefer h.alloc.free(images);
    const image_path = try h.alloc.dupe(u8, path);
    errdefer h.alloc.free(image_path);
    const media_type = try h.alloc.dupe(u8, "image/png");
    errdefer h.alloc.free(media_type);
    images[0] = .{ .id = id, .path = image_path, .media_type = media_type };
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = text, .images = images });
}

test "user card image badges keep their ids across a resize" {
    var h = try Harness.init(std.testing.allocator, 120, 36, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 10);
    try appendImageTurn(&h, 1, "/tmp/one.png", "first turn");
    try appendImageTurn(&h, 2, "/tmp/two.png", "second turn");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridContains(&h, "[Image 1] first turn");
    try expectGridContains(&h, "[Image 2] second turn");

    try h.driveResize(88, 24, 4, true);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridContains(&h, "[Image 1] first turn");
    try expectGridContains(&h, "[Image 2] second turn");
}

test "subagent background and error notices use one normalized gap each" {
    var h = try Harness.init(std.testing.allocator, 80, 26, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 8);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "subagent started\n", .subagent_status);
    _ = try h.shell.appendSemanticNotice(h.alloc, .{
        .topic = "background",
        .tone = .success,
        .body = "background task ready",
    });
    _ = try h.shell.appendSemanticNotice(h.alloc, .{
        .topic = "system",
        .tone = .@"error",
        .body = "HTTP 500: failed",
    });
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, "assistant recovered");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const subagent = try findRowContaining(&h, "subagent started");
    const background = try findRowContaining(&h, "background task ready");
    const error_row = try findRowContaining(&h, "HTTP 500");
    const assistant = try findRowContaining(&h, "assistant recovered");

    try expectExactlyOneBlankRowBetween(&h, subagent, background);
    try expectExactlyOneBlankRowBetween(&h, background, error_row);
    try expectExactlyOneBlankRowBetween(&h, error_row, assistant);
}

test "subagent result keeps one blank row before idle footer" {
    var h = try Harness.init(std.testing.allocator, 80, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 4);
    _ = try h.shell.appendRawTranscriptEntryClassified(
        h.alloc,
        "\x1b[2m  │ subagent done | reviewed files\n\x1b[0m",
        .subagent_status,
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const result_row = try findRowContaining(&h, "subagent done");
    const footer_row = try findFirstDividerRowAfter(&h, result_row);
    try expectExactlyOneBlankRowBetween(&h, result_row, footer_row);
}

test "completed subagent tool status keeps one blank row before idle footer" {
    var h = try Harness.init(std.testing.allocator, 96, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 4);
    _ = try appendCompletedToolStatus(&h, "Ran subagent: Verify 3d-world-10 code correctness");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const result_row = try findRowContaining(&h, "Ran subagent:");
    const footer_row = try findFirstDividerRowAfter(&h, result_row);
    try expectExactlyOneBlankRowBetween(&h, result_row, footer_row);
}

test "subagent status sequence stays contiguous before idle footer" {
    var h = try Harness.init(std.testing.allocator, 80, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 4);
    _ = try h.shell.appendRawTranscriptEntryClassified(
        h.alloc,
        "\x1b[2m  │ subagent started | Explore existing 3d-world projects\n\x1b[0m",
        .subagent_status,
    );
    _ = try h.shell.appendRawTranscriptEntryClassified(
        h.alloc,
        "\x1b[2m  │ subagent | 1 tools | Listing 3d-world\n\x1b[0m",
        .subagent_status,
    );
    _ = try h.shell.appendRawTranscriptEntryClassified(
        h.alloc,
        "\x1b[2m  │ subagent done | 3 tools | 4s | Found existing examples.\n\x1b[0m",
        .subagent_status,
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const started_row = try findRowContaining(&h, "subagent started");
    const progress_row = try findRowContaining(&h, "Listing 3d-world");
    const done_row = try findRowContaining(&h, "subagent done");
    const footer_row = try findFirstDividerRowAfter(&h, done_row);

    try std.testing.expectEqual(started_row + 1, progress_row);
    try std.testing.expectEqual(progress_row + 1, done_row);
    try expectExactlyOneBlankRowBetween(&h, done_row, footer_row);
}

test "cancel notice keeps one blank row before idle footer" {
    var h = try Harness.init(std.testing.allocator, 80, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 4);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "before cancel\n", .subagent_status);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "\x1b[2mcancelled\x1b[0m\n", .question_resolution);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const before_row = try findRowContaining(&h, "before cancel");
    const cancel_row = try findRowContaining(&h, "cancelled");
    const footer_row = try findFirstDividerRowAfter(&h, cancel_row);
    try expectExactlyOneBlankRowBetween(&h, before_row, cancel_row);
    try expectExactlyOneBlankRowBetween(&h, cancel_row, footer_row);
}

const answered_question = "Should the whole monitor tool stay behind the experimental flag until the 日本語の team approves it, or only the new indicator?";
const answered_answer = "Whole tool behind the flag for now, and remove the flag once the team approves the functionality in a later café review";

/// Reads the answered question block on the grid: its first row opens with
/// the ordinal, every later row hangs under the question text, and the words
/// read in order, so no word was split across rows. Returns its row count.
fn expectAnsweredBlockRows(h: *Harness) !usize {
    var expected: std.ArrayList([]const u8) = .empty;
    defer expected.deinit(h.alloc);
    var expected_words = std.mem.tokenizeScalar(u8, answered_question ++ " " ++ answered_answer, ' ');
    while (expected_words.next()) |word| try expected.append(h.alloc, word);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(h.alloc);
    var row = try findRowContaining(h, "  1) ");
    var rows: usize = 0;
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(h.alloc);
    while (row <= h.vt.rows) : (row += 1) {
        row_text.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(row, &row_text);
        if (row_text.items.len == 0) break;
        if (rows == 0) {
            try std.testing.expect(std.mem.startsWith(u8, row_text.items, "  1) "));
            try text.appendSlice(h.alloc, row_text.items["  1) ".len..]);
        } else {
            if (!std.mem.startsWith(u8, row_text.items, "     ") or row_text.items[5] == ' ') {
                std.debug.print("row {d} does not hang under the question: '{s}'\n", .{ row, row_text.items });
                return error.TestExpectedHangingRow;
            }
            try text.append(h.alloc, ' ');
            try text.appendSlice(h.alloc, row_text.items);
        }
        rows += 1;
    }

    var words = std.mem.tokenizeScalar(u8, text.items, ' ');
    for (expected.items) |want| {
        const got = words.next() orelse return error.TestExpectedMoreWords;
        try std.testing.expectEqualStrings(want, got);
    }
    try std.testing.expect(words.next() == null);
    return rows;
}

test "answered question block re-wraps at word boundaries when the terminal resizes" {
    var h = try Harness.init(std.testing.allocator, 72, 30, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    const answers = [_]types.QuestionAnswer{.{ .question = answered_question, .answer = answered_answer }};
    _ = try h.shell.appendQuestionAnswers(h.alloc, &answers);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "after the answer\n", .subagent_status);
    try h.renderTranscriptFrame();
    try h.flush();
    const wide_rows = try expectAnsweredBlockRows(&h);

    try h.driveResize(40, 30, 4, true);
    const narrow_rows = try expectAnsweredBlockRows(&h);
    try std.testing.expect(narrow_rows > wide_rows);

    try h.driveResize(72, 30, 4, true);
    try std.testing.expectEqual(wide_rows, try expectAnsweredBlockRows(&h));
}

/// Resizes to `cols` and back to 80: each frame commits, the narrow one draws
/// `?` where no row holds a character, and `row_text` reads whole again.
fn expectNarrowResizeRoundTrip(h: *Harness, cols: u16, row_text: []const u8) !void {
    errdefer std.debug.print("cols {d}\n", .{cols});
    try h.driveResize(cols, 160, 4, true);
    try std.testing.expect(h.shell.terminalHoldsCommittedFrame());
    if (cols == 1) _ = try findRowContaining(h, "?");

    try h.driveResize(80, 24, 4, true);
    try std.testing.expect(h.shell.terminalHoldsCommittedFrame());
    _ = try findRowContaining(h, row_text);
}

// At one column no row holds `日`, and a
// resize there must not end fx with AnsiBandOverflow. Nor does a row hold
// a keycap, which starts with an ASCII byte.
const one_column_wide_texts = .{ "日本", "1\u{fe0f}\u{20e3}#\u{fe0f}\u{20e3}" };

test "an answered question with a wide character survives a resize to one column" {
    inline for (one_column_wide_texts) |wide| {
        var cols: u16 = 1;
        while (cols <= 3) : (cols += 1) {
            var h = try Harness.init(std.testing.allocator, 80, 24, 4);
            defer h.deinit();
            try h.shell.initViewport(&h.metrics, 1);

            const answers = [_]types.QuestionAnswer{.{ .question = "Pick " ++ wide, .answer = wide }};
            _ = try h.shell.appendQuestionAnswers(h.alloc, &answers);
            try h.renderTranscriptFrame();
            try h.flush();

            try expectNarrowResizeRoundTrip(&h, cols, "  1) Pick " ++ wide);
        }
    }
}

test "a raw row with a wide character survives a resize to one column" {
    inline for (one_column_wide_texts) |wide| {
        var h = try Harness.init(std.testing.allocator, 80, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "  ab " ++ wide ++ "\n", .unknown_raw);
        try h.renderTranscriptFrame();
        try h.flush();

        try expectNarrowResizeRoundTrip(&h, 1, "  ab " ++ wide);
    }
}

test "a notice with a wide character survives a resize to one column" {
    inline for (one_column_wide_texts) |wide| {
        var h = try Harness.init(std.testing.allocator, 80, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        _ = try h.shell.appendSemanticNotice(h.alloc, .{ .topic = "system", .tone = .warning, .body = "Saved " ++ wide ++ ".txt" });
        try h.renderTranscriptFrame();
        try h.flush();

        try expectNarrowResizeRoundTrip(&h, 1, "Saved " ++ wide ++ ".txt");
    }
}

/// The grid's rows, one per line, after fx streams `reply` at `cols` columns
/// in two pieces cut at `cut`, or in one when `cut` is its length. Caller
/// owns the result.
fn streamedReplyGrid(alloc: Allocator, reply: []const u8, cut: usize, cols: u16) ![]u8 {
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try h.driveResize(cols, 24, 4, true);
    var start: usize = 0;
    for ([_]usize{ cut, reply.len }) |end| {
        if (end <= start) continue;
        _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, reply[start..end]);
        try h.renderTranscriptFrame();
        try h.flush();
        start = end;
    }
    var grid: std.ArrayList(u8) = .empty;
    errdefer grid.deinit(alloc);
    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        try h.vt.rowText(row, &grid);
        try grid.append(alloc, '\n');
    }
    return grid.toOwnedSlice(alloc);
}

test "an assistant row with one column for text draws a wide character's marks with its ?, in one piece or cut after it" {
    const alloc = std.testing.allocator;
    // A tab between the character and its marks moves no column
    // there, so the marks go with the `?` too.
    for ([_][]const u8{ "", "\t" }) |tab| for ([_]usize{ 1, 30 }) |mark_count| {
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(alloc);
        try reply.appendSlice(alloc, "\u{65e5}");
        try reply.appendSlice(alloc, tab);
        for (0..mark_count) |_| try reply.appendSlice(alloc, "\u{301}");
        try reply.appendSlice(alloc, "e\u{301}\n");
        const after_character = "\u{65e5}".len;
        const after_tab = after_character + tab.len;
        const cuts = [_]usize{ after_character, after_tab, after_tab + "\u{301}".len * (mark_count / 2) };

        var cols: u16 = 1;
        while (cols <= 3) : (cols += 1) {
            errdefer std.debug.print("{d} marks at {d} columns, tab {}\n", .{ mark_count, cols, tab.len > 0 });
            const whole = try streamedReplyGrid(alloc, reply.items, reply.items.len, cols);
            defer alloc.free(whole);
            try std.testing.expect(std.mem.find(u8, whole, "?") != null);
            try std.testing.expect(std.mem.find(u8, whole, "?\u{301}") == null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, whole, "\u{301}"));
            for (cuts) |cut| {
                const streamed = try streamedReplyGrid(alloc, reply.items, cut, cols);
                defer alloc.free(streamed);
                try std.testing.expectEqualStrings(whole, streamed);
            }
        }
    };
}

test "a diff with a wide character in Ctrl+O survives a resize to one column" {
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    const alloc = std.testing.allocator;
    inline for (one_column_wide_texts) |wide| {
        var h = try Harness.init(alloc, 80, 24, 4);
        defer h.deinit();
        var terminal = shell_runtime.TerminalState{};
        try h.shell.initViewport(&h.metrics, 1);

        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "● Wrote note.txt +2\n", .tool_status);
        const diff = try diff_mod.wrapWithMarkers(
            alloc,
            1,
            "\x1b[38;5;252m  │ \x1b[38;5;77m1 +\x1b[38;5;252m " ++ wide ++ "\x1b[0m\n" ++
                "\x1b[38;5;252m  │ \x1b[38;5;77m2 +\x1b[38;5;252m ab " ++ wide ++ "\x1b[0m\n",
        );
        defer alloc.free(diff);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, diff, .diff_block);
        try h.renderTranscriptFrame();
        try h.flush();

        try app_lifecycle.openFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
        try h.renderTranscriptFrame();
        try h.flush();
        try std.testing.expect(h.shell.fullTranscriptActive());

        try expectNarrowResizeRoundTrip(&h, 1, "2 + ab " ++ wide);
        try app_lifecycle.closeFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
    }
}

/// Appends a two-column table: `first` starts both rows, the header's second
/// cell is `k`, and the body's is `second`.
fn appendTwoColumnTable(h: *Harness, first: []const u8, second: []const u8) !void {
    const rows = try h.alloc.alloc(assistant_presentation.TableRow, 2);
    for (rows, [_][]const u8{ "k", second }) |*row, last| {
        const cells = try h.alloc.alloc([]u8, 2);
        cells[0] = try h.alloc.dupe(u8, first);
        cells[1] = try h.alloc.dupe(u8, last);
        row.* = .{ .cells = cells };
    }
    const alignments = try h.alloc.dupe(assistant_presentation.TableColumnAlign, &.{ .left, .right });
    _ = try h.shell.appendAssistantTableOwned(h.alloc, .{ .rows = rows, .alignments = alignments, .column_count = 2 });
}

/// The rows of the table on the grid, from its top border on.
fn appendTableRows(h: *Harness, out: *std.ArrayList(u8)) !void {
    const top = try findRowContaining(h, "┌");
    try appendRows(h, top, try nonBlankRunLength(h, top), out);
}

/// Draws the table at 80 columns with `drawn` on a row, then resizes to each
/// width in `narrow` and back: the table's rows read as they did before.
fn expectTableRoundTrips(first: []const u8, second: []const u8, drawn: []const u8, narrow: []const u16) !void {
    for (narrow) |cols| {
        errdefer std.debug.print("cell {f} at {d} columns\n", .{ std.zig.fmtString(first), cols });
        var h = try Harness.init(std.testing.allocator, 80, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);
        try appendTwoColumnTable(&h, first, second);
        try h.renderTranscriptFrame();
        try h.flush();
        _ = try findRowContaining(&h, drawn);
        var before: std.ArrayList(u8) = .empty;
        defer before.deinit(h.alloc);
        try appendTableRows(&h, &before);

        try h.driveResize(cols, 160, 4, true);
        try std.testing.expect(h.shell.terminalHoldsCommittedFrame());
        try h.driveResize(80, 24, 4, true);
        var after: std.ArrayList(u8) = .empty;
        defer after.deinit(h.alloc);
        try appendTableRows(&h, &after);
        try std.testing.expectEqualStrings(before.items, after.items);
    }
}

test "a table cell with a carriage return keeps its text through a resize to one, two or three columns" {
    try expectTableRoundTrips("MK 日\r", "日\r", "│ MK 日\\x0d │", &.{ 1, 2, 3 });
}

test "a table cell draws a control in any place as text, the same before and after a narrow resize" {
    const Case = struct { cell: []const u8, drawn: []const u8 };
    const cases = [_]Case{
        .{ .cell = "\rMK 日", .drawn = "\\x0dMK 日" },
        .{ .cell = "MK\r日", .drawn = "MK\\x0d日" },
        .{ .cell = "\r", .drawn = "\\x0d" },
        // A line break is the cell's own, from a `<br>` (`table_cell_line_break`):
        // the cell starts a new line there, inside its column.
        .{ .cell = "MK 日\r\n", .drawn = "│ MK 日\\x0d │" },
        .{ .cell = "MK\n日", .drawn = "│ MK │ MK │" },
        .{ .cell = "MK\t日", .drawn = "MK 日" },
        .{ .cell = "MK\x00\x07\x08日", .drawn = "MK\\x00\\x07\\x08日" },
        .{ .cell = "MK\x0b\x0c\x7f日", .drawn = "MK\\x0b\\x0c\\x7f日" },
        .{ .cell = "MK\x1bc日", .drawn = "MK\\x1bc日" },
        .{ .cell = "MK\u{85}\u{9b}2J日", .drawn = "MK\\u{0085}\\u{009b}2J日" },
        // A control inside what would be a style or a link.
        .{ .cell = "\x1b[1\rmK", .drawn = "\\x1b[1\\x0dmK" },
        .{ .cell = "\x1b[1\tmK", .drawn = "\\x1b[1 mK" },
        .{ .cell = "\x1b[1\x07mK", .drawn = "\\x1b[1\\x07mK" },
        .{ .cell = "\x1b[1\x1bmK", .drawn = "\\x1b[1\\x1bmK" },
        .{ .cell = "\x1b[1\x7fmK", .drawn = "\\x1b[1\\x7fmK" },
        .{ .cell = "\x1b]8;;https://a\rb\x07K", .drawn = "\\x1b]8;;https://a\\x0db\\x07K" },
        .{ .cell = "\x1b]8;;https://a\tb\x1b\\K", .drawn = "\\x1b]8;;https://a b\\x1b\\K" },
        .{ .cell = "\x1b]8;;https://a\x1bcb\x07K", .drawn = "\\x1b]8;;https://a\\x1bcb\\x07K" },
        .{ .cell = "\x1b]8;;https://a\x00b\x1b\\K", .drawn = "\\x1b]8;;https://a\\x00b\\x1b\\K" },
        .{ .cell = "\x1b]8;;https://a\x7fb\x1b\\K", .drawn = "\\x1b]8;;https://a\\x7fb\\x1b\\K" },
        .{ .cell = "\x1b[1\u{85}mK", .drawn = "\\x1b[1\\u{0085}mK" },
        .{ .cell = "\x1b[1\u{e4}mK", .drawn = "\\x1b[1\u{e4}mK" },
        .{ .cell = "\x1b]8;;https://a\u{9b}b\x1b\\K", .drawn = "\\x1b]8;;https://a\\u{009b}b\\x1b\\K" },
        .{ .cell = "\x1b]8;;https://a\x9cb\x1b\\K", .drawn = "\\x1b]8;;https://a\\x9cb\\x1b\\K" },
        // A link whose address holds UTF-8 text stays a link.
        .{ .cell = "\x1b]8;;https://de.wikipedia.org/wiki/Zürich\x1b\\Zürich\x1b]8;;\x1b\\", .drawn = "│ Zürich │" },
        .{ .cell = "\x1b]8;;https://例え.jp\x07例え\x1b]8;;\x07", .drawn = "│ 例え │" },
    };
    for (cases) |case| try expectTableRoundTrips(case.cell, case.cell, case.drawn, &.{ 1, 2, 3, 4, 5, 6 });
}

test "a tab in a table cell keeps the table's borders in their columns" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    var doc = DocumentStream{ .h = &h };
    defer doc.deinit();
    try doc.push("| name | value |\n| --- | --- |\n| tab\there | x |\n\nDone.\n");
    try doc.finish();

    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(h.alloc);
    try appendTableRows(&h, &rows);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rows.items, "\n"), '\n');
    const top = try borderColumns(h.alloc, lines.next().?);
    defer h.alloc.free(top);
    while (lines.next()) |line| {
        errdefer std.debug.print("row '{s}'\n", .{line});
        const columns = try borderColumns(h.alloc, line);
        defer h.alloc.free(columns);
        try std.testing.expectEqualSlices(usize, top, columns);
    }
}

/// The columns of the box-drawing glyphs that divide a table row.
fn borderColumns(alloc: std.mem.Allocator, row: []const u8) ![]usize {
    var columns: std.ArrayList(usize) = .empty;
    errdefer columns.deinit(alloc);
    var view = (try std.unicode.Utf8View.init(row)).iterator();
    var column: usize = 0;
    while (view.nextCodepoint()) |codepoint| : (column += 1) {
        switch (codepoint) {
            '│', '┌', '┐', '└', '┘', '├', '┤', '┬', '┴', '┼' => try columns.append(alloc, column),
            else => {},
        }
    }
    return columns.toOwnedSlice(alloc);
}

test "settled cancel projection keeps the retained transcript aligned with the footer" {
    var h = try Harness.init(std.testing.allocator, 125, 37, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(
        h.alloc,
        "line 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\n" ++
            "line 08\nline 09\nline 10\nline 11\nline 12\nline 13\nline 14\n" ++
            "line 15\nline 16\nline 17\nline 18\nline 19\nline 20\nline 21\n" ++
            "line 22\nline 23\nline 24\nline 25\nline 26\nline 27\nline 28\n" ++
            "line 29\nline 30\nline 31\nline 32\nline 33\nline 34\n",
        .subagent_status,
    );
    try input.textReplacementState().replace(h.alloc, "/");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    // The first frame owes the rows above its view; later frames write them.
    while (h.shell.historyCatchupPending()) try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    _ = try h.shell.appendRawTranscriptEntryClassified(
        h.alloc,
        "cancelled\n",
        .question_resolution,
    );
    const close_offset = try h.file.length(io_mod.getIo());
    input.picker.dismissInlinePicker(&input.edit_state, .slash);
    input.inputResetState().clearCurrent(h.alloc);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const close_bytes = try readEmittedSince(&h, close_offset);
    defer h.alloc.free(close_bytes);
    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try expectFooterBottomRow(&h, 37);
    try expectGridRowCount(&h, "cancelled", 1);

    const cancel_row = try findRowContaining(&h, "cancelled");
    const initial_footer_row = try findFirstDividerRowAfter(&h, cancel_row);
    try expectExactlyOneBlankRowBetween(&h, cancel_row, initial_footer_row);

    h.shell.render_requests.request(.footer);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const settled_footer_row = try findFirstDividerRowAfter(&h, cancel_row);
    // The close's reset painted its own reanchor, so the next frame keeps the
    // body it shows.
    try std.testing.expectEqual(TestBodyDisposition.retain, h.last_frame.body_disposition);
    try std.testing.expectEqual(initial_footer_row, settled_footer_row);
    try expectExactlyOneBlankRowBetween(&h, cancel_row, settled_footer_row);
}

test "question prompt footer state does not mutate transcript gaps" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 10);
    _ = try h.shell.appendSemanticNotice(h.alloc, .{
        .topic = "system",
        .tone = .information,
        .body = "before question",
    });
    _ = try h.shell.appendSemanticNotice(h.alloc, .{
        .topic = "system",
        .tone = .information,
        .body = "after question",
    });
    try h.renderTranscriptFrame();

    var ctx = defaultFooterContext(&input);
    ctx.question = .{
        .current_entry = null,
        .current_index = 0,
        .entry_count = 0,
    };
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const before = try findRowContaining(&h, "before question");
    const after = try findRowContaining(&h, "after question");
    try expectExactlyOneBlankRowBetween(&h, before, after);

    ctx.question = null;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const before_after_clear = try findRowContaining(&h, "before question");
    const after_after_clear = try findRowContaining(&h, "after question");
    try expectExactlyOneBlankRowBetween(&h, before_after_clear, after_after_clear);
}

test "question modal replays displaced transcript rows into history" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var question = question_prompt.QuestionPrompt{};
    defer question.deinit(alloc);

    const options = [_]types.QuestionOption{
        .{ .label = "Stop here", .description = "End the inspection." },
        .{ .label = "Trace deeper", .description = "Read the surrounding runtime." },
        .{ .label = "Run tests", .description = "Exercise the focused regressions." },
        .{ .label = "Summarize", .description = "Report the findings." },
    };
    const entries = [_]types.QuestionBatchEntry{.{
        .question = "How should the inspection proceed?",
        .options = &options,
    }};
    try question.syncFrom(alloc, &entries);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        "question context 01\nquestion context 02\nquestion context 03\nquestion context 04\n" ++
            "question context 05\nquestion context 06\nquestion context 07\nquestion context 08\n" ++
            "question context 09\nquestion context 10\nquestion context 11\nquestion context 12\n" ++
            "question context 13\nquestion context 14\nquestion context 15\nquestion context 16\n" ++
            "question context 17\nquestion context 18\nquestion context 19\nquestion context 20\n" ++
            "question context 21\nquestion context 22\nquestion context 23\nquestion context 24\n",
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    var ctx = defaultFooterContext(&input);
    ctx.question = question.projection();
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const displaced_rows = h.last_frame.planned_scroll_rows;
    try std.testing.expect(displaced_rows > 0);
    try std.testing.expectEqual(displaced_rows, h.last_frame.committed_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expect(h.last_frame.document_append_bytes > 0);
    try std.testing.expectEqual(
        @as(?u16, displaced_rows),
        h.last_frame.document_append_clear_rows,
    );
    try expectGridContains(&h, "question context 24");
    try expectGridContains(&h, "How should the inspection proceed?");
}

/// The wait a subagent's failed request leaves, as the view's card copies it.
fn testWaitCardStatus(need: @FieldType(types.RouteRecoveryStatus, "need"), comptime text: []const u8) types.RouteRecoveryStatus {
    var status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = need };
    @memcpy(status.text.bytes[0..text.len], text);
    status.text.len = text.len;
    return status;
}

// A card lent while main's turn is still writing takes the footer block the
// question panel takes, and main's next report rows must not push it out of
// the pane: the person answers it from the view they are on.
test "a lent wait card stays in the visible pane while main's turn streams" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 40, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var card: wait_card.WaitCardPrompt = .{};

    try h.shell.initViewport(&h.metrics, 1);
    try h.renderTranscriptFrame();
    try h.flush();

    var ctx = defaultFooterContext(&input);
    ctx.stream = .{ .active = true, .turn_started_ms = 1 };

    // Main's turn has filled the pane with its report.
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        "report context 01\nreport context 02\nreport context 03\n" ++
            "report context 04\nreport context 05\nreport context 06\n" ++
            "report context 07\nreport context 08\nreport context 09\n" ++
            "report context 10\nreport context 11\nreport context 12\n" ++
            "report context 13\nreport context 14\nreport context 15\n" ++
            "report context 16\nreport context 17\nreport context 18\n" ++
            "report context 19\nreport context 20\nreport context 21\n" ++
            "report context 22\nreport context 23\nreport context 24\n" ++
            "report context 25\nreport context 26\nreport context 27\n" ++
            "report context 28\nreport context 29\nreport context 30\n",
    );
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    // ship's request was rejected, so the card is lent mid-turn.
    _ = card.sync(
        1,
        testWaitCardStatus(.rejected, "The provider rejected this request \u{b7} press Esc"),
        "ship",
    );
    ctx.wait_card = &card;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    try expectGridContains(&h, "Open ship's screen");

    // Main's turn keeps taking in its reports under the card.
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        "report noted 1\nship failure noted\ncards done\nreport tail 04\n" ++
            "report tail 05\nreport tail 06\nreport tail 07\n" ++
            "report tail 08\nreport tail 09\nreport tail 10\n" ++
            "report tail 11\nreport tail 12\n",
    );
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    try expectGridContains(&h, "The provider rejected this request. What should fx do?");
    try expectGridContains(&h, "Open ship's screen");
    try expectGridContains(&h, "1\u{2013}5 choose now    \u{2191}\u{2193} options    enter answer    esc cancel");
    try expectGridContains(&h, "ship asks");
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
}

fn cardWaitStatus(
    need: @FieldType(types.RouteRecoveryStatus, "need"),
    comptime text: []const u8,
    comptime model_missing: []const u8,
) types.RouteRecoveryStatus {
    var status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = need };
    @memcpy(status.text.bytes[0..text.len], text);
    status.text.len = text.len;
    if (model_missing.len > 0) {
        @memcpy(status.model_missing.bytes[0..model_missing.len], model_missing);
        status.model_missing.len = model_missing.len;
    }
    return status;
}

const WaitCardScreenCase = struct {
    name: []const u8,
    status: types.RouteRecoveryStatus,
    heading: []const u8,
    labels: []const []const u8,
    description: ?[]const u8 = null,
};

fn waitCardScreenCases() [8]WaitCardScreenCase {
    return .{
        .{
            .name = "watch-build-queue",
            .status = cardWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc", ""),
            .heading = "The provider rejected this request. What should fx do?",
            .labels = &.{ "Retry", "Sign in", "Change model", "Open watch-build-queue's screen", "Stop watch-build-queue" },
        },
        .{
            .name = "watch-build-queue",
            .status = cardWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc", "google/gemini-4-neon-unknown"),
            .heading = "Model 'google/gemini-4-neon-unknown' not found. What should fx do?",
            .labels = &.{ "Change model", "Open watch-build-queue's screen", "Stop watch-build-queue" },
        },
        .{
            .name = "watch-build-queue",
            .status = cardWaitStatus(.sign_in, "Sign-in expired \u{b7} waiting 0s \u{b7} next try in 3m 00s", ""),
            .heading = "Sign-in expired. What should fx do?",
            .labels = &.{ "Retry", "Sign in", "Change model", "Open watch-build-queue's screen", "Stop watch-build-queue" },
            .description = "waiting 0s \u{b7} next try in 3m 00s",
        },
        .{
            .name = "watch-build-queue",
            .status = cardWaitStatus(.quota, "Out of credits", ""),
            .heading = "Out of credits. What should fx do?",
            .labels = &.{ "Retry", "Change model", "Open watch-build-queue's screen", "Stop watch-build-queue" },
        },
        .{
            .name = "watch-build-queue",
            .status = cardWaitStatus(.daily_limit, "Usage limit reached \u{b7} resets in 1 h 30 min", ""),
            .heading = "Usage limit reached. What should fx do?",
            .labels = &.{ "Change model", "Open watch-build-queue's screen", "Stop watch-build-queue" },
        },
        .{
            .name = "watch-build-queue",
            .status = cardWaitStatus(.too_long, "Still too long after compacting \u{b7} press Esc and shorten your message", ""),
            .heading = "Still too long after compacting. What should fx do?",
            .labels = &.{ "Retry", "Change model", "Open watch-build-queue's screen", "Stop watch-build-queue" },
        },
        .{
            .name = "watch-build-queue",
            .status = cardWaitStatus(.content_filter, "Blocked by the content filter \u{b7} press Esc and rephrase", ""),
            .heading = "Blocked by the content filter. What should fx do?",
            .labels = &.{ "Retry", "Open watch-build-queue's screen", "Stop watch-build-queue" },
        },
        .{
            .name = "watch-build-queue",
            .status = cardWaitStatus(.rejected, "Not sent: network down \u{b7} Enter to send again, \u{2191} to edit, Esc to stop", ""),
            .heading = "Not sent: network down. What should fx do?",
            .labels = &.{ "Retry", "Sign in", "Change model", "Open watch-build-queue's screen", "Stop watch-build-queue" },
        },
    };
}

fn waitCardStyleFromEscape(alloc: Allocator, escape: []const u8) !vt_emulator.Style {
    var grid = try vt_emulator.Grid.init(alloc, 1, 1);
    defer grid.deinit();
    try grid.feed(escape);
    try grid.feed("x");
    return grid.cellAt(1, 1).?.style;
}

fn expectWaitCardOptionStyle(h: *Harness, row: u16, selected: bool) !void {
    const cell = h.vt.cellAt(row, 5) orelse return error.TestUnexpectedResult;
    const expected = try waitCardStyleFromEscape(h.alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try std.testing.expect(cell.style.eql(expected));
}

fn expectWaitCardDivider(h: *Harness, row: u16) !void {
    var col: u16 = 1;
    while (col <= h.vt.cols) : (col += 1) {
        try std.testing.expectEqual(@as(u21, 0x2500), h.vt.cellAt(row, col).?.codepoint);
    }
}

fn hintThatFits(widest: []const u8, variants: []const []const u8, width: usize) ?[]const u8 {
    if (widest.len > 0 and display_width.visibleWidth(widest) <= width) return widest;
    for (variants) |variant| {
        if (display_width.visibleWidth(variant) <= width) return variant;
    }
    return null;
}

/// The exact footer hint row for a wait card with `option_count` options,
/// named `asker`, as the existing question hint code draws it.
fn expectedWaitCardHintRow(alloc: Allocator, cols: u16, option_count: usize, asker: []const u8) ![]u8 {
    var widest_buf: [128]u8 = undefined;
    const widest_text = try std.mem.print(&widest_buf, "1\u{2013}{d} choose now    \u{2191}\u{2193} options    enter answer    esc cancel", .{option_count});
    const variants = [_][]const u8{
        "\u{2191}\u{2193} options · enter answer · esc cancel",
        "enter answer · esc cancel",
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (asker.len > 0) {
        var counter_buf: [96]u8 = undefined;
        const counter = try std.mem.print(&counter_buf, "{s} asks", .{asker});
        const counter_width = display_width.visibleWidth(counter);
        const room = @as(usize, cols) -| (counter_width + 2);
        if (hintThatFits(widest_text, &variants, room)) |hint| {
            try out.appendSlice(alloc, hint);
            try out.appendNTimes(alloc, ' ', cols - display_width.visibleWidth(hint) - counter_width);
            try out.appendSlice(alloc, counter);
            return out.toOwnedSlice(alloc);
        }
    }
    const hint = hintThatFits(widest_text, &variants, cols) orelse variants[variants.len - 1];
    try out.appendSlice(alloc, hint);
    return out.toOwnedSlice(alloc);
}

fn expectWaitCardOptionRow(
    h: *Harness,
    row: u16,
    index: usize,
    label: []const u8,
    selected: bool,
    description: ?[]const u8,
) !void {
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(h.alloc);
    try expected.print(h.alloc, "    {d}) {s}", .{ index + 1, label });
    if (description) |desc| {
        try std.testing.expect(h.vt.cols >= 72);
        const indent: usize = 38 - 1;
        const visible = display_width.visibleWidth(expected.items);
        if (visible < indent) try expected.appendNTimes(h.alloc, ' ', indent - visible);
        try expected.appendSlice(h.alloc, desc);
    }
    try expectRowTrimmedEquals(h, row, expected.items);
    try expectWaitCardOptionStyle(h, row, selected);
}

fn renderWaitCardFooter(
    h: *Harness,
    approval: *const approval_prompt.ApprovalPrompt,
    ctx: render_input.RenderContext,
) !void {
    h.frame_redraw = true;
    try renderTestFooterWithContext(h, approval, &h.frame_redraw, ctx);
    try h.flush();
}

/// Every non-empty grid row, trimmed at both ends and joined with one space.
fn gridRowsJoinedTrimmed(alloc: Allocator, h: *Harness) ![]u8 {
    var joined: std.ArrayList(u8) = .empty;
    errdefer joined.deinit(alloc);
    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(alloc);
    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        row_buf.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(row, &row_buf);
        const text = std.mem.trim(u8, row_buf.items, " ");
        if (text.len == 0) continue;
        if (joined.items.len > 0) try joined.append(alloc, ' ');
        try joined.appendSlice(alloc, text);
    }
    return joined.toOwnedSlice(alloc);
}

test "each wait card kind draws through the question panel at 153x39 and 80 columns" {
    const alloc = std.testing.allocator;
    for (waitCardScreenCases()) |case| {
        for ([_]u16{ 153, 80 }) |cols| {
            var h = try Harness.init(alloc, cols, 39, 4);
            defer h.deinit();
            var input = InputRuntime{};
            defer input.deinit(alloc);
            var approval = approval_prompt.ApprovalPrompt{};
            defer approval.deinit(alloc);
            var card: wait_card.WaitCardPrompt = .{};
            try h.shell.initViewport(&h.metrics, 1);
            try h.renderTranscriptFrame();
            try h.flush();

            _ = card.sync(1, case.status, case.name);
            var ctx = defaultFooterContext(&input);
            ctx.wait_card = &card;
            try renderWaitCardFooter(&h, &approval, ctx);

            const panel_rows: u16 = @intCast(2 + 1 + case.labels.len);
            const footer = h.shell.committed_frame_layout.footer_area;
            try std.testing.expectEqual(footer.bottom, footer.top + panel_rows + 2);

            var row = footer.top;
            try expectWaitCardDivider(&h, row);
            row += 1;
            const heading = try std.mem.concat(alloc, u8, &.{ "  ", case.heading });
            defer alloc.free(heading);
            try expectRowTrimmedEquals(&h, row, heading);
            const bold_cell = h.vt.cellAt(row, 3).?.style;
            try std.testing.expect(bold_cell.eql(try waitCardStyleFromEscape(alloc, ui_render.bold_style)));
            row += 1;
            try expectRowEmpty(&h, row);
            row += 1;
            for (case.labels, 0..) |label, index| {
                try expectWaitCardOptionRow(&h, row, index, label, index == 0, if (index == 0) case.description else null);
                row += 1;
            }
            try expectRowEmpty(&h, row);
            row += 1;
            try expectWaitCardDivider(&h, row);
            row += 1;
            const hint = try expectedWaitCardHintRow(alloc, cols, case.labels.len, case.name);
            defer alloc.free(hint);
            try expectRowTrimmedEquals(&h, row, hint);
        }
    }
}

test "wait card: the missing-model and five-option cards fit 40 columns, and 60x12 keeps every option reachable" {
    const alloc = std.testing.allocator;
    const cases = waitCardScreenCases();
    // At 40 columns the missing-model and five-option cards keep every option.
    for ([_]usize{ 0, 1 }) |case_index| {
        const case = cases[case_index];
        var h = try Harness.init(alloc, 40, 39, 4);
        defer h.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        var card: wait_card.WaitCardPrompt = .{};
        try h.shell.initViewport(&h.metrics, 1);
        try h.renderTranscriptFrame();
        try h.flush();
        _ = card.sync(1, case.status, case.name);
        var ctx = defaultFooterContext(&input);
        ctx.wait_card = &card;
        try renderWaitCardFooter(&h, &approval, ctx);

        const heading_rows: u16 = 2;
        const panel_rows = 2 + heading_rows + @as(u16, @intCast(case.labels.len));
        const footer = h.shell.committed_frame_layout.footer_area;
        try std.testing.expectEqual(footer.bottom, footer.top + panel_rows + 2);
        var row = footer.top;
        try expectWaitCardDivider(&h, row);
        row += 1;
        if (case_index == 1) {
            try expectRowTrimmedEquals(&h, row, "  Model 'google/gemini-4-neon-unknown'");
            row += 1;
            try expectRowTrimmedEquals(&h, row, "  not found. What should fx do?");
            row += 1;
        } else {
            try expectRowTrimmedEquals(&h, row, "  The provider rejected this request.");
            row += 1;
            try expectRowTrimmedEquals(&h, row, "  What should fx do?");
            row += 1;
        }
        try expectRowEmpty(&h, row);
        row += 1;
        for (case.labels, 0..) |label, index| {
            try expectWaitCardOptionRow(&h, row, index, label, index == 0, null);
            row += 1;
        }
        try expectRowEmpty(&h, row);
        row += 1;
        try expectWaitCardDivider(&h, row);
        row += 1;
        const hint = try expectedWaitCardHintRow(alloc, 40, case.labels.len, case.name);
        defer alloc.free(hint);
        try expectRowTrimmedEquals(&h, row, hint);
        try expectGridNotContains(&h, "watch-build-queue asks");
    }

    // At 60x12 every option is reachable: stepping the selection shows each
    // option highlighted, and the card keeps 60 columns wide.
    for ([_]usize{ 0, 1 }) |case_index| {
        const case = cases[case_index];
        var h = try Harness.init(alloc, 60, 12, 4);
        defer h.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        var card: wait_card.WaitCardPrompt = .{};
        try h.shell.initViewport(&h.metrics, 1);
        try h.renderTranscriptFrame();
        try h.flush();
        _ = card.sync(1, case.status, case.name);
        var ctx = defaultFooterContext(&input);
        ctx.wait_card = &card;
        for (0..case.labels.len) |step| {
            try renderWaitCardFooter(&h, &approval, ctx);
            const selected_label = case.labels[step];
            const label_row = try findRowContaining(&h, selected_label);
            try expectWaitCardOptionStyle(&h, label_row, true);
            const hint = try expectedWaitCardHintRow(alloc, 60, case.labels.len, case.name);
            defer alloc.free(hint);
            try expectRowTrimmedEquals(&h, h.shell.committed_frame_layout.footer_area.bottom, hint);
            card.moveChoice(1);
        }
        // Every option's label shows somewhere on the 60x12 screen.
        try renderWaitCardFooter(&h, &approval, ctx);
        for (case.labels) |label| {
            try expectGridContains(&h, label);
        }
        try expectGridNotContains(&h, "more");
    }
}

test "wait card: the sign-in card shows the countdown beside Retry and updates it" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 39, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var card: wait_card.WaitCardPrompt = .{};
    try h.shell.initViewport(&h.metrics, 1);
    try h.renderTranscriptFrame();
    try h.flush();

    var status = cardWaitStatus(.sign_in, "Sign-in expired \u{b7} waiting 0s \u{b7} next try in 3m 00s", "");
    _ = card.sync(3, status, "watch-build-queue");
    var ctx = defaultFooterContext(&input);
    ctx.wait_card = &card;
    try renderWaitCardFooter(&h, &approval, ctx);

    const top = h.shell.committed_frame_layout.footer_area.top;
    const option_row = top + 3;
    try expectWaitCardOptionRow(&h, option_row, 0, "Retry", true, "waiting 0s \u{b7} next try in 3m 00s");
    const desc_cell = h.vt.cellAt(option_row, 38).?;
    try std.testing.expectEqual(@as(u21, 'w'), desc_cell.codepoint);
    try std.testing.expect(desc_cell.style.eql(try waitCardStyleFromEscape(alloc, ui_render.dim_style)));

    status = cardWaitStatus(.sign_in, "Sign-in expired \u{b7} waiting 3s \u{b7} next try in 2m 57s", "");
    try std.testing.expect(card.sync(3, status, "watch-build-queue"));
    try renderWaitCardFooter(&h, &approval, ctx);
    try expectWaitCardOptionRow(&h, option_row, 0, "Retry", true, "waiting 3s \u{b7} next try in 2m 57s");
    try expectGridNotContains(&h, "waiting 0s");
}

test "a wait card survives a resize while open, and closes leaving no card and the draft back" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 30, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var card: wait_card.WaitCardPrompt = .{};
    try input.edit_state.input.appendSlice(alloc, "DRAFT_KEEP_42");
    input.edit_state.cursor = input.edit_state.input.items.len;

    try h.shell.initViewport(&h.metrics, 1);
    try h.renderTranscriptFrame();
    try h.flush();

    _ = card.sync(1, cardWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc", "google/gemini-4-neon-unknown"), "worker");
    var ctx = defaultFooterContext(&input);
    ctx.wait_card = &card;
    try renderWaitCardFooter(&h, &approval, ctx);
    try expectGridContains(&h, "Model 'google/gemini-4-neon-unknown' not found. What should fx do?");
    try expectGridNotContains(&h, "DRAFT_KEEP_42");

    // Resize while the card is open: the card redraws at the new size.
    try h.driveResize(70, 20, 4, true);
    try renderWaitCardFooter(&h, &approval, ctx);
    const footer = h.shell.committed_frame_layout.footer_area;
    try expectGridContains(&h, "Model 'google/gemini-4-neon-unknown' not found. What should fx do?");
    try expectGridContains(&h, "1) Change model");
    try expectGridContains(&h, "3) Stop worker");
    const hint = try expectedWaitCardHintRow(alloc, 70, 3, "worker");
    defer alloc.free(hint);
    try expectRowTrimmedEquals(&h, footer.bottom, hint);
    try expectGridNotContains(&h, "DRAFT_KEEP_42");

    // Close the card: nothing of it is left, and the draft returns.
    card.clear();
    ctx.wait_card = null;
    try renderWaitCardFooter(&h, &approval, ctx);
    try expectGridNotContains(&h, "What should fx do?");
    try expectGridNotContains(&h, "Change model");
    try expectGridNotContains(&h, "Stop worker");
    try expectGridNotContains(&h, "Open worker's screen");
    try expectGridNotContains(&h, "worker asks");
    try expectGridNotContains(&h, "enter answer");
    try expectGridContains(&h, "DRAFT_KEEP_42");
}

test "wait card: the selection survives a status update that changes nothing and resets when the choices change" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 39, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var card: wait_card.WaitCardPrompt = .{};
    try h.shell.initViewport(&h.metrics, 1);
    try h.renderTranscriptFrame();
    try h.flush();

    // A sign-in card, with the second option (Sign in) selected.
    const sign_in = cardWaitStatus(.sign_in, "Sign-in expired \u{b7} waiting 0s \u{b7} next try in 3m 00s", "");
    _ = card.sync(5, sign_in, "worker");
    card.moveChoice(1);
    try std.testing.expectEqual(wait_card.Choice.sign_in, card.highlighted().?);
    var ctx = defaultFooterContext(&input);
    ctx.wait_card = &card;
    try renderWaitCardFooter(&h, &approval, ctx);
    var top = h.shell.committed_frame_layout.footer_area.top;
    try expectWaitCardOptionRow(&h, top + 3, 0, "Retry", false, "waiting 0s \u{b7} next try in 3m 00s");
    try expectWaitCardOptionRow(&h, top + 4, 1, "Sign in", true, null);

    // The same status again changes nothing and keeps the selection.
    try std.testing.expect(!card.sync(5, sign_in, "worker"));
    try renderWaitCardFooter(&h, &approval, ctx);
    top = h.shell.committed_frame_layout.footer_area.top;
    try expectWaitCardOptionRow(&h, top + 4, 1, "Sign in", true, null);

    // The sign-in wait's own retry gets a 404: the choices change to the
    // three-option missing-model list, and the first option is selected.
    const missing = cardWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc", "google/gemini-4-neon-unknown");
    try std.testing.expect(card.sync(5, missing, "worker"));
    try std.testing.expectEqual(@as(usize, 0), card.selected);
    try renderWaitCardFooter(&h, &approval, ctx);
    top = h.shell.committed_frame_layout.footer_area.top;
    try expectWaitCardOptionRow(&h, top + 3, 0, "Change model", true, null);
    try expectWaitCardOptionRow(&h, top + 4, 1, "Open worker's screen", false, null);
    try expectWaitCardOptionRow(&h, top + 5, 2, "Stop worker", false, null);
    try expectGridNotContains(&h, "1) Retry");
    try expectGridNotContains(&h, "2) Sign in");
}

test "wait card: long, multi-byte, and hostile agent names and model IDs draw safe text in the terminal" {
    const alloc = std.testing.allocator;
    var long_name: [64]u8 = @splat('n');
    var long_model: [85 * 3]u8 = undefined;
    for (0..85) |index| @memcpy(long_model[index * 3 ..][0..3], "日");
    var multi_name: [30 * 3]u8 = undefined;
    for (0..30) |index| @memcpy(multi_name[index * 3 ..][0..3], "日");
    const cases = [_]struct { name: []const u8, model: []const u8 }{
        .{ .name = "evil\x1b[2Jname\nEND", .model = "plain-model" },
        .{ .name = "plain-model", .model = "evil\x1b[31mModel\nX" },
        .{ .name = "模型名前-é", .model = "模型名前-é" },
        .{ .name = long_name[0..], .model = long_model[0..] },
        .{ .name = multi_name[0..], .model = "provider/model." },
    };
    for (cases) |case| {
        for ([_]u16{ 80, 40 }) |cols| {
            var h = try Harness.init(alloc, cols, 39, 4);
            defer h.deinit();
            var input = InputRuntime{};
            defer input.deinit(alloc);
            var approval = approval_prompt.ApprovalPrompt{};
            defer approval.deinit(alloc);
            var card: wait_card.WaitCardPrompt = .{};
            try h.shell.initViewport(&h.metrics, 1);
            try h.renderTranscriptFrame();
            try h.flush();
            var status = cardWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc", "");
            const mlen = @min(case.model.len, status.model_missing.bytes.len);
            @memcpy(status.model_missing.bytes[0..mlen], case.model[0..mlen]);
            status.model_missing.len = @intCast(mlen);
            _ = card.sync(1, status, case.name);
            var ctx = defaultFooterContext(&input);
            ctx.wait_card = &card;
            try renderWaitCardFooter(&h, &approval, ctx);

            // Every cell is visible text, every row is valid UTF-8 and holds
            // no cell past the terminal, and the selected row still shows.
            var selected_found = false;
            const selected_style = try waitCardStyleFromEscape(alloc, ui_render.selected_completion_style);
            var row: u16 = 1;
            while (row <= h.vt.rows) : (row += 1) {
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(alloc);
                try h.vt.rowTextTrimmed(row, &buf);
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(buf.items) <= cols);
                try std.testing.expect(std.unicode.utf8ValidateSlice(buf.items));
                var col: u16 = 1;
                while (col <= h.vt.cols) : (col += 1) {
                    const cell = h.vt.cellAt(row, col).?;
                    if (cell.codepoint != 0) try std.testing.expect(cell.codepoint >= 0x20);
                    if (cell.style.eql(selected_style)) selected_found = true;
                }
            }
            try std.testing.expect(selected_found);
            const joined = try gridRowsJoinedTrimmed(alloc, &h);
            defer alloc.free(joined);
            try std.testing.expect(std.mem.find(u8, joined, "What should fx do?") != null);
            try std.testing.expect(std.mem.find(u8, joined, ".. What should fx do?") == null);
            if (std.mem.find(u8, case.name, "\x1b") != null or std.mem.find(u8, case.model, "\x1b") != null) {
                try expectGridContains(&h, "\\x1b");
            }
            if (std.mem.find(u8, case.model, "日") != null) {
                try expectGridContains(&h, "日");
                try expectGridNotContains(&h, "\\xe6");
                try expectGridNotContains(&h, "\\xe5");
            }
            if (std.mem.find(u8, case.name, "日") != null) {
                try expectGridContains(&h, "日");
                try expectGridNotContains(&h, "\\xe5");
                try expectGridNotContains(&h, "\\x97");
            }
            if (std.mem.find(u8, case.name, "é") != null) {
                try expectGridContains(&h, "é");
                try expectGridNotContains(&h, "\\xc3");
            }
        }
    }
}

test "wait card fuzz: random names, model IDs, kinds, and terminal sizes obey the card laws" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(20261228);
    const random = prng.random();
    const chunks = [_][]const u8{
        "a",      "Z",        " ",         "q",        "'",    ".",   "\"", "\\", "0",  "9",
        "\u{e9}", "\u{65e5}", "\u{1f600}", "\u{0301}", "\x1b", "[2J", "\n", "\r", "\t", "\xff",
        "\xc3",
    };
    var chunk_buf: [240]u8 = undefined;
    const cases = waitCardScreenCases();
    const selected_style = try waitCardStyleFromEscape(alloc, ui_render.selected_completion_style);
    for (0..24) |iteration| {
        var len: usize = 0;
        const want_len = random.intRangeAtMost(usize, 0, 120);
        while (len < want_len) {
            const chunk = chunks[random.uintLessThan(usize, chunks.len)];
            if (len + chunk.len > chunk_buf.len) break;
            @memcpy(chunk_buf[len..][0..chunk.len], chunk);
            len += chunk.len;
        }
        const raw = chunk_buf[0..len];
        const name = raw[0..random.intRangeAtMost(usize, 0, len)];
        const model_id = raw[0..random.intRangeAtMost(usize, 0, len)];
        const case = cases[random.uintLessThan(usize, cases.len)];
        var status = case.status;
        if (status.model_missing.len > 0) {
            const mlen = @min(model_id.len, status.model_missing.bytes.len);
            @memcpy(status.model_missing.bytes[0..mlen], model_id[0..mlen]);
            status.model_missing.len = @intCast(mlen);
        }
        const cols: u16 = @intCast(random.intRangeAtMost(usize, 40, 170));
        const rows: u16 = @intCast(random.intRangeAtMost(usize, 12, 50));
        var h = try Harness.init(alloc, cols, rows, 4);
        defer h.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        var card: wait_card.WaitCardPrompt = .{};
        try h.shell.initViewport(&h.metrics, 1);
        try h.renderTranscriptFrame();
        try h.flush();
        _ = card.sync(iteration + 1, status, name);
        var ctx = defaultFooterContext(&input);
        ctx.wait_card = &card;
        try renderWaitCardFooter(&h, &approval, ctx);
        const footer = h.shell.committed_frame_layout.footer_area;
        errdefer std.debug.print("iter {d} cols={d} rows={d} top={d} bottom={d}\n", .{ iteration, cols, rows, footer.top, footer.bottom });
        // Nothing of the card spills above its top divider.
        var row: u16 = 1;
        while (row < footer.top) : (row += 1) {
            try expectRowEmpty(&h, row);
        }
        var selected_found = false;
        while (row <= footer.bottom) : (row += 1) {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(alloc);
            try h.vt.rowTextTrimmed(row, &buf);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(buf.items) <= cols);
            try std.testing.expect(std.unicode.utf8ValidateSlice(buf.items));
            try std.testing.expect(std.mem.find(u8, buf.items, ".. What should fx do?") == null);
            var col: u16 = 1;
            while (col <= cols) : (col += 1) {
                const cell = h.vt.cellAt(row, col).?;
                if (cell.codepoint != 0) try std.testing.expect(cell.codepoint >= 0x20);
                if (cell.style.eql(selected_style)) selected_found = true;
            }
        }
        try std.testing.expect(selected_found);
        try expectWaitCardDivider(&h, footer.top);
        try expectWaitCardDivider(&h, footer.bottom - 1);
    }
}

test "resized question cancellation keeps the footer in place through a repaint and the first edit" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 36, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var question = question_prompt.QuestionPrompt{};
    defer question.deinit(alloc);

    const options = [_]types.QuestionOption{
        .{ .label = "Alpha" },
        .{ .label = "Beta" },
    };
    const entries = [_]types.QuestionBatchEntry{.{
        .question = "Which harmless label do you prefer?",
        .options = &options,
    }};
    try question.syncFrom(alloc, &entries);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "QUESTION_ANCHOR_01\nQUESTION_ANCHOR_02\nQUESTION_ANCHOR_03\n" ++
        "QUESTION_ANCHOR_04\nQUESTION_ANCHOR_05\nQUESTION_ANCHOR_06\n" ++
        "QUESTION_ANCHOR_07\nQUESTION_ANCHOR_08\nQUESTION_ANCHOR_09\n", .unknown_raw);

    var ctx = defaultFooterContext(&input);
    ctx.question = question.projection();
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    try h.vt.resize(60, 12);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(60, 12, 4), true, null);
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    _ = try h.shell.appendReplaceableTranscriptLineClassified(
        alloc,
        &h.metrics,
        "\x1b[2m▪ Cancelled\x1b[0m\n",
        .question_resolution,
    );
    question.discard(alloc, "test_cleanup");
    ctx.question = null;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    const cancelled_screen = try captureTrimmedGrid(&h, alloc);
    defer alloc.free(cancelled_screen);
    const footer_after_cancel = h.shell.committed_frame_layout.footer_area;

    h.shell.render_requests.requestInvalidation(.{
        .reason = .external_clear,
        .top = h.shell.committed_frame_layout.transcript_area.top,
        .bottom = h.shell.layout.rows,
    });
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    // The repaint keeps every row where the cancel frame put it.
    const repainted_screen = try captureTrimmedGrid(&h, alloc);
    defer alloc.free(repainted_screen);
    try std.testing.expectEqualStrings(cancelled_screen, repainted_screen);
    try std.testing.expectEqual(footer_after_cancel, h.shell.committed_frame_layout.footer_area);
    var top_row_text: std.ArrayList(u8) = .empty;
    defer top_row_text.deinit(alloc);
    try h.vt.rowTextTrimmed(1, &top_row_text);
    try std.testing.expect(top_row_text.items.len > 0);
    const cancelled_row = try findRowContaining(&h, "▪ Cancelled");
    const footer_row = try findFirstDividerRowAfter(&h, cancelled_row);
    try expectExactlyOneBlankRowBetween(&h, cancelled_row, footer_row);
    const footer_before_edit = h.shell.committed_frame_layout.footer_area;

    try input.insertionState().insertSlice(alloc, "x");
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    try std.testing.expectEqual(
        footer_before_edit,
        h.shell.committed_frame_layout.footer_area,
    );
    try std.testing.expect(h.last_frame.transcript_history_floor_respected);
}

/// Resizes the way a terminal reports it: a live size first, then the
/// settled one, each committed by a frame.
fn resizeLiveThenSettled(
    h: *Harness,
    approval: *const approval_prompt.ApprovalPrompt,
    ctx: render_input.RenderContext,
    cols: u16,
    rows: u16,
) !void {
    try h.vt.resize(cols, rows);
    for ([_]bool{ false, true }) |settled| {
        try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(cols, rows, 4), settled, null);
        h.frame_redraw = true;
        try renderTestFooterWithContext(h, approval, &h.frame_redraw, ctx);
        try h.flush();
    }
}

const QuestionCancelResize = enum { none, before_question, while_question_open };

/// A question tall enough to push transcript rows into scrollback, then
/// cancelled. The rows that stayed on screen must not move when the question
/// closes, with or without a resize: the freed rows go below the footer, and
/// a later repaint and the first edit move nothing.
fn checkQuestionCancelKeepsTranscriptInPlace(resize: QuestionCancelResize) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 30, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var question = question_prompt.QuestionPrompt{};
    defer question.deinit(alloc);

    const options = [_]types.QuestionOption{
        .{ .label = "Stop here", .description = "End the inspection." },
        .{ .label = "Trace deeper", .description = "Read the surrounding runtime." },
        .{ .label = "Run tests", .description = "Exercise the focused regressions." },
        .{ .label = "Summarize", .description = "Report the findings." },
    };
    const entries = [_]types.QuestionBatchEntry{.{
        .question = "How should the inspection proceed?",
        .options = &options,
    }};
    try question.syncFrom(alloc, &entries);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "EARLY_01\nEARLY_02\nEARLY_03\nEARLY_04\nEARLY_05\nEARLY_06\nEARLY_07\n" ++
        "EARLY_08\nEARLY_09\nEARLY_10\nEARLY_11\nEARLY_12\nEARLY_13\nEARLY_14\n" ++
        "EARLY_15\nEARLY_16\nEARLY_17\nEARLY_18\nEARLY_19\nEARLY_20\n", .unknown_raw);
    var ctx = defaultFooterContext(&input);
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    if (resize == .before_question) {
        try resizeLiveThenSettled(&h, &approval, ctx, 80, 30);
        try resizeLiveThenSettled(&h, &approval, ctx, 100, 30);
    }

    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "LATER_01\nLATER_02\nLATER_03\nLATER_04\nLATER_05\nLATER_06\nLATER_07\n" ++
        "LATER_08\nLATER_09\nLATER_10\nLATER_11\nLATER_12\nLATER_13\nLATER_14\n" ++
        "LATER_15\nLATER_16\nLATER_17\nLATER_18\nLATER_19\nLATER_20\n", .unknown_raw);
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    ctx.question = question.projection();
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    if (resize == .while_question_open) {
        try resizeLiveThenSettled(&h, &approval, ctx, 80, 30);
        try resizeLiveThenSettled(&h, &approval, ctx, 100, 30);
    }
    // The question displaced the rows above LATER_03 into scrollback.
    try std.testing.expectEqual(@as(u16, 1), try findRowContaining(&h, "LATER_03"));
    try expectGridContains(&h, "How should the inspection proceed?");

    _ = try h.shell.appendReplaceableTranscriptLineClassified(
        alloc,
        &h.metrics,
        "\x1b[2m▪ Cancelled\x1b[0m\n",
        .question_resolution,
    );
    const close_offset = try h.file.length(io_mod.getIo());
    question.discard(alloc, "test_cleanup");
    ctx.question = null;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);
    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);

    const expected_screen =
        "EARLY_18\nEARLY_19\nEARLY_20\n\n" ++
        "LATER_01\nLATER_02\nLATER_03\nLATER_04\nLATER_05\nLATER_06\nLATER_07\n" ++
        "LATER_08\nLATER_09\nLATER_10\nLATER_11\nLATER_12\nLATER_13\nLATER_14\n" ++
        "LATER_15\nLATER_16\nLATER_17\nLATER_18\nLATER_19\nLATER_20\n" ++
        "\n" ++
        "▪ Cancelled\n" ++
        "\n" ++
        "┃\n" ++
        "\n" ++
        "ask · test-model\n";
    const cancelled_screen = try captureTrimmedGrid(&h, alloc);
    defer alloc.free(cancelled_screen);
    try std.testing.expectEqualStrings(expected_screen, cancelled_screen);
    try std.testing.expect(h.last_frame.transcript_history_floor_respected);
    const footer_after_cancel = h.shell.committed_frame_layout.footer_area;

    h.shell.render_requests.requestInvalidation(.{
        .reason = .external_clear,
        .top = h.shell.committed_frame_layout.transcript_area.top,
        .bottom = h.shell.layout.rows,
    });
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    const repainted_screen = try captureTrimmedGrid(&h, alloc);
    defer alloc.free(repainted_screen);
    try std.testing.expectEqualStrings(expected_screen, repainted_screen);
    try std.testing.expectEqual(footer_after_cancel, h.shell.committed_frame_layout.footer_area);

    try input.insertionState().insertSlice(alloc, "x");
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    try std.testing.expectEqual(footer_after_cancel, h.shell.committed_frame_layout.footer_area);
    try std.testing.expectEqual(@as(u16, 7), try findRowContaining(&h, "LATER_03"));
    try std.testing.expectEqual(@as(u16, 26), try findRowContaining(&h, "▪ Cancelled"));
    try std.testing.expectEqual(@as(u16, 28), try findRowContaining(&h, "┃ x"));
}

test "question cancellation keeps the transcript in place through a repaint" {
    try checkQuestionCancelKeepsTranscriptInPlace(.none);
}

test "question cancellation after an earlier resize keeps the transcript in place" {
    try checkQuestionCancelKeepsTranscriptInPlace(.before_question);
}

test "question cancellation after a resize while the question is open keeps the transcript in place" {
    try checkQuestionCancelKeepsTranscriptInPlace(.while_question_open);
}

test "live command output chunks remain one block outside the compact transcript" {
    var h = try Harness.init(std.testing.allocator, 80, 26, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 8);
    try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputStyles(), .stdout, "one\n", true);
    try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputStyles(), .stdout, "two\n", true);
    try h.shell.flushCommandOutputSummary(h.alloc, &h.metrics, commandOutputStyles(), true);
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, "assistant after command");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    _ = try findRowContaining(&h, "assistant after command");
    try expectGridNotContains(&h, "│ one");
    try expectGridNotContains(&h, "│ two");
    try std.testing.expectEqual(@as(usize, 1), h.shell.notebook.command_output_blocks.items.len);
    try std.testing.expectEqualStrings("one", h.shell.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqualStrings("two", h.shell.notebook.command_output_blocks.items[0].lines.items[1].text);
}

test "a command's end that drops only its hidden output rows keeps the committed rows without a rebase" {
    var h = try Harness.init(std.testing.allocator, 80, 12, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 8);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "EARLY_01\nEARLY_02\nEARLY_03\nEARLY_04\nEARLY_05\nEARLY_06\nEARLY_07\n" ++
        "EARLY_08\nEARLY_09\nEARLY_10\nEARLY_11\nEARLY_12\n", .unknown_raw);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    for (0..400) |index| {
        var line_buf: [64]u8 = undefined;
        try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputStyles(), .stdout, try std.mem.print(&line_buf, "out-{d}\n", .{index}), true);
    }
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    // The command tool's end trims the block before the command's end folds it.
    try std.testing.expect(try @import("transcript/command_output_runtime.zig").trimFinishedCommandOutputBlock(&h.shell, h.alloc, 0));
    const applied = transcript_store.rebases_applied_for_test;
    const kept = transcript_store.rebases_kept_for_test;
    try h.shell.flushCommandOutputSummary(h.alloc, &h.metrics, commandOutputStyles(), true);
    try std.testing.expectEqual(applied, transcript_store.rebases_applied_for_test);
    try std.testing.expectEqual(kept + 1, transcript_store.rebases_kept_for_test);

    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    _ = try findRowContaining(&h, "EARLY_12");
}

test "each command's end in a long turn keeps the committed rows without a rebase, also after a resize" {
    var h = try Harness.init(std.testing.allocator, 80, 12, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);
    const command_output_runtime = @import("transcript/command_output_runtime.zig");

    try h.shell.initViewport(&h.metrics, 8);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "EARLY_01\nEARLY_02\nEARLY_03\nEARLY_04\n", .unknown_raw);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const kept = transcript_store.rebases_kept_for_test;
    for (0..6) |command| {
        for (0..120) |index| {
            var line_buf: [64]u8 = undefined;
            try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputStyles(), .stdout, try std.mem.print(&line_buf, "cmd-{d}-out-{d}\n", .{ command, index }), true);
        }
        h.frame_redraw = true;
        try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
        try h.flush();
        const block = h.shell.notebook.command_output_blocks.items.len - 1;
        try std.testing.expect(try command_output_runtime.trimFinishedCommandOutputBlock(&h.shell, h.alloc, block));
        try h.shell.flushCommandOutputSummary(h.alloc, &h.metrics, commandOutputStyles(), true);
        var line_buf: [64]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, try std.mem.print(&line_buf, "AFTER_{d}\n", .{command}), .unknown_raw);
        if (command == 2) try resizeLiveThenSettled(&h, &approval, defaultFooterContext(&input), 64, 14);
        h.frame_redraw = true;
        try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
        try h.flush();
        _ = try findRowContaining(&h, try std.mem.print(&line_buf, "AFTER_{d}", .{command}));
    }
    // Test builds run each skipped rebase and fail if it would move a row.
    try std.testing.expect(transcript_store.rebases_kept_for_test >= kept + 4);
}

/// Counts the committed rows that `entry_id` draws.
fn committedRowsOfEntryForTest(h: *Harness, entry_id: u32) !usize {
    const identity = committedRetentionIdentityForTest(h) orelse return error.TestExpectedCommittedIdentity;
    var rows: usize = 0;
    for (identity.lines) |line| {
        if (line == .entry and line.entry.entry_id == entry_id) rows += 1;
    }
    return rows;
}

test "a drop after a committed tool status took a line it does not draw keeps the committed rows without a rebase" {
    var h = try Harness.init(std.testing.allocator, 80, 12, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 8);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "EARLY_01\nEARLY_02\n", .unknown_raw);
    const status = try transcript_store.appendPinnedToolStatusAtomic(&h.shell, h.alloc, "● Ran make\n");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(@as(usize, 1), try committedRowsOfEntryForTest(&h, status));

    // The inline transcript draws a status as one row, so a line it gains
    // changes its text but none of its rows, as a command's end does.
    try std.testing.expect(try transcript_store.replacePinnedToolStatusAtomic(&h.shell, h.alloc, status, "● Ran make\n  └ built 3 targets\n"));
    const unpainted = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "LATER\n", .unknown_raw);
    const applied = transcript_store.rebases_applied_for_test;
    const kept = transcript_store.rebases_kept_for_test;
    try std.testing.expect(try transcript_store.dropEntriesAtomic(&h.shell, h.alloc, &.{unpainted}));
    // Test builds run the skipped rebase and fail if it would move a row.
    try std.testing.expectEqual(applied, transcript_store.rebases_applied_for_test);
    try std.testing.expectEqual(kept + 1, transcript_store.rebases_kept_for_test);
    try std.testing.expectEqual(@as(usize, 1), try committedRowsOfEntryForTest(&h, status));

    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    _ = try findRowContaining(&h, "Ran make");
}

test "a drop after a committed notice drew another line rebases, so the notice owns the new row" {
    var h = try Harness.init(std.testing.allocator, 80, 12, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 8);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "EARLY_01\nEARLY_02\n", .unknown_raw);
    const notice = try transcript_store.appendPinnedSemanticNoticeForTest(&h.shell, h.alloc, .{ .topic = "t", .tone = .information, .body = "NOTICE_BODY" });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const committed_rows = try committedRowsOfEntryForTest(&h, notice);
    try std.testing.expect(committed_rows > 0);

    // The notice gains a detail row under its committed rows, so the
    // committed flow stays a prefix of the transcript and no entry moves.
    try transcript_store.replacePinnedSemanticNoticeForTest(&h.shell, h.alloc, notice, .{ .topic = "t", .tone = .information, .body = "NOTICE_BODY", .detail = "NOTICE_DETAIL" });
    const unpainted = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "LATER\n", .unknown_raw);
    const applied = transcript_store.rebases_applied_for_test;
    const kept = transcript_store.rebases_kept_for_test;
    try std.testing.expect(try transcript_store.dropEntriesAtomic(&h.shell, h.alloc, &.{unpainted}));
    try std.testing.expectEqual(applied + 1, transcript_store.rebases_applied_for_test);
    try std.testing.expectEqual(kept, transcript_store.rebases_kept_for_test);
    try std.testing.expectEqual(committed_rows + 1, try committedRowsOfEntryForTest(&h, notice));

    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    _ = try findRowContaining(&h, "NOTICE_DETAIL");
}

test "a drop after a committed pinned line shrank rebases, so the rows it no longer draws leave its committed rows" {
    var h = try Harness.init(std.testing.allocator, 80, 12, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 8);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "EARLY_01\nEARLY_02\n", .unknown_raw);
    const pinned = try transcript_store.appendPinnedLineAtomic(&h.shell, h.alloc, "PINNED_01\nPINNED_02\n", .subagent_status);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(@as(usize, 2), try committedRowsOfEntryForTest(&h, pinned));

    // The pinned line settles shorter. A later row draws the text it no
    // longer draws, so the committed flow stays a prefix of the transcript.
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "PINNED_02\n", .subagent_status);
    try std.testing.expect(try transcript_store.settlePinnedLineAtomic(&h.shell, h.alloc, pinned, "PINNED_01\n"));
    const unpainted = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "LATER\n", .unknown_raw);
    const applied = transcript_store.rebases_applied_for_test;
    const kept = transcript_store.rebases_kept_for_test;
    try std.testing.expect(try transcript_store.dropEntriesAtomic(&h.shell, h.alloc, &.{unpainted}));
    try std.testing.expectEqual(applied + 1, transcript_store.rebases_applied_for_test);
    try std.testing.expectEqual(kept, transcript_store.rebases_kept_for_test);
    try std.testing.expectEqual(@as(usize, 1), try committedRowsOfEntryForTest(&h, pinned));

    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    _ = try findRowContaining(&h, "PINNED_02");
}

test "a command's end clones none of the rows the tool's end trimmed" {
    var h = try Harness.init(std.testing.allocator, 80, 12, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 8);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "EARLY_01\nEARLY_02\nEARLY_03\n", .unknown_raw);
    for (0..400) |index| {
        var line_buf: [64]u8 = undefined;
        try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputStyles(), .stdout, try std.mem.print(&line_buf, "out-{d}\n", .{index}), true);
    }
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expect(try @import("transcript/command_output_runtime.zig").trimFinishedCommandOutputBlock(&h.shell, h.alloc, 0));
    const entries_before = h.shell.notebook.entries.items.len;
    try std.testing.expect(entries_before > 400);

    const cloned = transcript_store.entries_cloned_for_test;
    try h.shell.flushCommandOutputSummary(h.alloc, &h.metrics, commandOutputStyles(), true);
    // The shadow copies the rows the fold keeps, not the trimmed ones it
    // drops, and the commit copies those few rows again to check the anchor.
    try std.testing.expect(h.shell.notebook.entries.items.len < 20);
    try std.testing.expect(transcript_store.entries_cloned_for_test - cloned < 50);

    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    _ = try findRowContaining(&h, "EARLY_03");
}

test "structured command-output rewrite materializes committed transcript scroll rows" {
    var h = try Harness.init(std.testing.allocator, 80, 12, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();

    try h.shell.initViewport(&h.metrics, 1);
    const prompt = try h.alloc.dupe(u8, "give me a table of my system information");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{
        .text = prompt,
        .images = &.{},
    });

    for (0..18) |index| {
        var line: [48]u8 = undefined;
        const text = try std.mem.print(&line, "SYSTEM OUTPUT {d:0>2}\\n", .{index + 1});
        const bytes = try h.alloc.dupe(u8, text);
        _ = try h.shell.appendRawBytesEntryClassified(
            h.alloc,
            bytes,
            .unknown_raw,
        );
    }

    const first_assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&h.shell, h.alloc);
    const first_assistant = transcript_store.lookupAssistantSegments(&h.shell, first_assistant_id) orelse
        return error.TestExpectedAssistantSegments;
    for (0..24) |index| {
        var line: [48]u8 = undefined;
        const text = try std.mem.print(&line, "assistant table row {d}\n", .{index + 1});
        try first_assistant.text.appendSlice(h.alloc, text);
    }
    // Assistant content is complete before each frame; report producer
    // closure so the finality floor does not hold the tail.
    h.shell.notebook.transcript_release = h.shell.notebook.transcript_release.with_assistant_tail_writable(false);

    try h.renderTranscriptFrame();
    try captureRetentionFrame(&h, &probe);
    try std.testing.expectEqual(transcript_runtime.TranscriptCommitDiagnosticState.stable, h.shell.transcriptCommitDiagnostic().state);
    try expectGridContains(&h, "assistant table row 17");
    try expectGridContains(&h, "assistant table row 24");
    try std.testing.expectEqualStrings("", probe.history.items);
    // The first frame owes the rows above its view; later frames write them.
    while (h.shell.historyCatchupPending()) try h.renderTranscriptFrame();
    try captureRetentionFrame(&h, &probe);
    // What the terminal shows before the mutation: its history, which the
    // catch-up wrote, and its screen.
    const grid_before = try captureTrimmedGrid(&h, h.alloc);
    defer h.alloc.free(grid_before);
    const observed_before = try std.mem.concat(h.alloc, u8, &.{ probe.history.items, grid_before });
    defer h.alloc.free(observed_before);
    var observed_old: [24]bool = undefined;
    for (&observed_old, 1..) |*observed, index| {
        var buffer: [48]u8 = undefined;
        const marker = try std.mem.print(&buffer, "assistant table row {d}\n", .{index});
        const count = std.mem.count(u8, observed_before, marker);
        try std.testing.expect(count <= 1);
        observed.* = count == 1;
    }
    var old_committed = (try h.shell.prepareCommittedRetentionSource(h.alloc)).?;
    defer old_committed.deinit(h.alloc);
    const old_boundary = old_committed.byteAtVisualOffset(h.shell.transcriptCommitDiagnostic().history_visual_offset);
    const bytes_before_mutation = try h.file.length(std.testing.io);
    // The rows the catch-up after the first frame exported; the counts below
    // start from here.
    const caught_up_rows = std.mem.count(u8, probe.history.items, "\n");
    const history_before_mutation = probe.history.items.len;

    var follow_up: std.Io.Writer.Allocating = .init(h.alloc);
    defer follow_up.deinit();
    for (0..60) |index| {
        try follow_up.writer.print("follow-up retained row {d}\n", .{index + 1});
    }
    const code_block_id = blk: {
        var block = assistant_presentation.CodeBlockPayload{
            .language = try h.alloc.dupe(u8, "zig"),
            .code = try h.alloc.dupe(u8, "const retained_boundary = true;\n"),
        };
        errdefer block.deinit(h.alloc);
        break :blk try h.shell.appendAssistantCodeBlockOwned(h.alloc, block);
    };
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, follow_up.written());
    // The transcript window drops everything before the code block.
    var dropped: std.ArrayList(u32) = .empty;
    defer dropped.deinit(h.alloc);
    for (h.shell.notebook.entries.items) |entry| {
        if (entry.id() == code_block_id) break;
        try dropped.append(h.alloc, entry.id());
    }
    try std.testing.expect(try @import("transcript/store.zig").dropEntriesAtomic(&h.shell, h.alloc, dropped.items));
    var retained_source = try h.shell.prepareTranscriptSource(h.alloc, null);
    defer retained_source.deinit(h.alloc);
    try std.testing.expect(std.mem.find(
        u8,
        retained_source.bytes,
        "SYSTEM OUTPUT 02",
    ) == null);

    // The drop removed the recorded entry, not its unexported publication.
    try std.testing.expect(transcript_store.lookupAssistantSegments(&h.shell, first_assistant_id) == null);
    const rebased = h.shell.transcript_commit_state.stable;
    try std.testing.expect(std.mem.findScalar(u32, rebased.retention_identity.publication_entries, first_assistant_id) != null);
    try std.testing.expect(std.mem.find(u8, rebased.flow, "follow-up retained row") == null);
    try std.testing.expect(std.mem.find(u8, rebased.flow, "const retained_boundary") == null);
    var held_source = (try h.shell.prepareCommittedRetentionSource(h.alloc)).?;
    defer held_source.deinit(h.alloc);
    try std.testing.expectEqualStrings(old_committed.bytes[old_boundary..], held_source.bytes[held_source.byteAtVisualOffset(rebased.history_visual_offset)..]);
    try std.testing.expectEqual(bytes_before_mutation, try h.file.length(std.testing.io));
    // The mutation writes no byte, so no row reaches terminal history.
    try std.testing.expectEqual(history_before_mutation, probe.history.items.len);

    var seen_follow_up: [60]bool = @splat(false);
    var accepted_rows: usize = 0;
    for (0..8) |_| {
        // Settlement may translate coordinates only for rows already exported.
        var source = try h.shell.prepareTranscriptSource(h.alloc, null);
        source.deinit(h.alloc);
        const before_history = h.shell.transcriptCommitDiagnostic().history_visual_offset;
        const before_exported = std.mem.count(u8, probe.history.items, "\n");
        try h.renderTranscriptFrame();
        try captureRetentionFrame(&h, &probe);
        try std.testing.expectEqual(render_engine.terminal_diff.ShadowCommitState.committed, h.last_frame.shadow_state);
        try std.testing.expectEqual(h.last_frame.planned_scroll_rows, h.last_frame.committed_scroll_rows);
        try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
        const exported = std.mem.count(u8, probe.history.items, "\n") - before_exported;
        try std.testing.expectEqual(@as(usize, h.last_frame.committed_scroll_rows), exported);
        try std.testing.expectEqual(@as(u32, h.last_frame.committed_scroll_rows), h.shell.transcriptCommitDiagnostic().history_visual_offset - before_history);
        accepted_rows += exported;

        const frame_grid = try captureTrimmedGrid(&h, h.alloc);
        defer h.alloc.free(frame_grid);
        const frame_text = try std.mem.concat(h.alloc, u8, &.{ probe.history.items, frame_grid });
        defer h.alloc.free(frame_text);
        var old_position: usize = 0;
        for (observed_old, 1..) |observed, index| {
            var buffer: [48]u8 = undefined;
            const marker = try std.mem.print(&buffer, "assistant table row {d}\n", .{index});
            try std.testing.expectEqual(@as(usize, @intFromBool(observed)), std.mem.count(u8, frame_text, marker));
            if (observed) {
                const position = std.mem.find(u8, frame_text, marker).?;
                try std.testing.expect(position >= old_position);
                old_position = position + marker.len;
            }
        }
        const published_prefix = switch (h.shell.transcript_commit_state) {
            .stable => |anchor| if (try h.shell.stableViewShownForTest(h.alloc)) anchor.flow else &.{},
            .recovering => |receipt| receipt.flow[0 .. receipt.materialized_flow_len orelse 0],
            .invalid => return error.TestExpectedCommittedSource,
        };
        for (&seen_follow_up, 1..) |*seen, index| {
            var buffer: [48]u8 = undefined;
            const marker = try std.mem.print(&buffer, "follow-up retained row {d}\n", .{index});
            const count = std.mem.count(u8, frame_text, marker);
            try std.testing.expect(count <= 1);
            if (seen.* or std.mem.find(u8, published_prefix, marker) != null) try std.testing.expectEqual(@as(usize, 1), count);
            seen.* = seen.* or count == 1;
        }
        if (std.mem.findScalar(bool, &seen_follow_up, false) == null and h.shell.transcript_commit_state == .stable and
            !h.shell.transcript_commit_state.stable.normal_buffer_recovery_pending and !h.shell.transcript_commit_state.stable.history_catchup_pending) break;
    }
    // The old rows still on the screen at the mutation: the rows in history
    // were exported before it, and the counts start there.
    var old_row_count: usize = 0;
    for (1..25) |index| {
        var buffer: [48]u8 = undefined;
        const marker = try std.mem.print(&buffer, "assistant table row {d}\n", .{index});
        old_row_count += @intFromBool(std.mem.find(u8, grid_before, marker) != null);
    }
    try std.testing.expect(accepted_rows >= old_row_count + seen_follow_up.len - h.shell.layout.content_bottom);
    try std.testing.expectEqual(accepted_rows, std.mem.count(u8, probe.history.items, "\n") - caught_up_rows);
    try std.testing.expect(std.mem.findScalar(bool, &seen_follow_up, false) == null);
    try expectGridContains(&h, "follow-up retained row 60");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, probe.history.items, "const retained_boundary = true;"));
    const grid = try captureTrimmedGrid(&h, h.alloc);
    defer h.alloc.free(grid);
    const physical = try std.mem.concat(h.alloc, u8, &.{ probe.history.items, grid });
    defer h.alloc.free(physical);
    var previous = std.mem.find(u8, physical, "assistant table row 24\n").?;
    const boundary = std.mem.find(u8, physical, "const retained_boundary = true;").?;
    try std.testing.expect(boundary > previous);
    previous = boundary;
    for (1..61) |index| {
        var buffer: [48]u8 = undefined;
        const marker = try std.mem.print(&buffer, "follow-up retained row {d}\n", .{index});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, physical, marker));
        const position = std.mem.find(u8, physical, marker).?;
        try std.testing.expect(position > previous);
        if (index > 1) try std.testing.expectEqualStrings("  ", physical[previous..position]);
        previous = position + marker.len;
    }
    for (18..25) |index| {
        var first: [48]u8 = undefined;
        var second: [48]u8 = undefined;
        const prior_marker = try std.mem.print(&first, "assistant table row {d}\n", .{index - 1});
        const marker = try std.mem.print(&second, "assistant table row {d}\n", .{index});
        const old_start = std.mem.find(u8, observed_before, prior_marker).? + prior_marker.len;
        const old_end = std.mem.find(u8, observed_before, marker).?;
        const start = std.mem.find(u8, physical, prior_marker).? + prior_marker.len;
        const end = std.mem.find(u8, physical, marker).?;
        try std.testing.expectEqualStrings(observed_before[old_start..old_end], physical[start..end]);
    }
    const published = try h.alloc.dupe(u8, probe.history.items);
    defer h.alloc.free(published);
    try h.renderTranscriptFrame();
    try captureRetentionFrame(&h, &probe);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.committed_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expectEqualStrings(published, probe.history.items);
    const quiet_grid = try captureTrimmedGrid(&h, h.alloc);
    defer h.alloc.free(quiet_grid);
    try std.testing.expectEqualStrings(grid, quiet_grid);
    try std.testing.expect(std.mem.findScalar(u32, h.shell.committedRetentionIdentity().?.publication_entries, first_assistant_id) == null);
}

fn applyCompletedReadForGroupFinalityResizeTest(
    h: *Harness,
    turn_id: u64,
    call_id: []const u8,
    group_id: types.ToolPresentationGroupId,
) !void {
    const id = types.ToolLifecycleId{ .turn_id = turn_id, .call_id = call_id };
    _ = try h.shell.applyToolLifecycle(h.alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = group_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try h.shell.applyToolLifecycle(h.alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Read fixed-point fixture" },
    } });
}

test "closed tool group finality flows through fixed point resolution and sealing" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 14, 3);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 8);
    for (0..4) |index| {
        var line: [32]u8 = undefined;
        const text = try std.mem.print(&line, "startup row {d}\n", .{index});
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, text, .unknown_raw);
    }
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const group_a = types.ToolPresentationGroupId{ .turn_id = 92, .anchor_step_id = 1 };
    var group_a_call_ids: [18][20]u8 = undefined;
    for (0..group_a_call_ids.len) |index| {
        const call_id = try std.mem.print(
            &group_a_call_ids[index],
            "fixed-a-{d:0>2}",
            .{index},
        );
        try applyCompletedReadForGroupFinalityResizeTest(&h, 92, call_id, group_a);
    }
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    var held_source = try h.shell.prepareTranscriptSource(alloc, null);
    defer held_source.deinit(alloc);
    const held = h.shell.stableTranscriptProjectionForFlow(held_source.bytes) orelse
        return error.TestExpectedStableTranscript;
    try std.testing.expect(held.visual_offset > held.history_visual_offset);

    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "SECOND_GROUP_INTRO\n", .unknown_raw);
    const group_b = types.ToolPresentationGroupId{ .turn_id = 92, .anchor_step_id = 2 };
    try applyCompletedReadForGroupFinalityResizeTest(&h, 92, "fixed-b-1", group_b);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(h.last_frame.planned_scroll_rows > 0);
    try std.testing.expect(h.last_frame.committed_scroll_rows > 0);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);

    var released_source = try h.shell.prepareTranscriptSource(alloc, null);
    defer released_source.deinit(alloc);
    const released = h.shell.stableTranscriptProjectionForFlow(released_source.bytes) orelse
        return error.TestExpectedStableTranscript;
    try std.testing.expect(released.history_visual_offset > held.history_visual_offset);
    try std.testing.expect(released.visual_offset >= released.history_visual_offset);
    try expectGridContains(&h, "SECOND_GROUP_INTRO");
}

test "completed tool group lets streamed assistant hard lines enter history" {
    try expectStreamingPastToolGroup(true);
    try expectStreamingPastToolGroup(false);
}

fn expectStreamingPastToolGroup(active_first: bool) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 14, 3);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 8);
    for (0..4) |index| {
        var line: [32]u8 = undefined;
        const text = try std.mem.print(&line, "startup row {d}\n", .{index});
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, text, .unknown_raw);
    }
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const group = types.ToolPresentationGroupId{ .turn_id = 93, .anchor_step_id = 1 };
    var call_ids: [18][20]u8 = undefined;
    const active_index = if (active_first) @as(usize, 0) else call_ids.len - 1;
    var active_id: types.ToolLifecycleId = undefined;
    for (0..call_ids.len) |index| {
        const call_id = try std.mem.print(&call_ids[index], "answer-a-{d:0>2}", .{index});
        if (index != active_index) {
            try applyCompletedReadForGroupFinalityResizeTest(&h, 93, call_id, group);
            continue;
        }
        active_id = .{ .turn_id = 93, .call_id = call_id };
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = active_id,
            .presentation_group_id = group,
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
        } });
    }
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    var held_source = try h.shell.prepareTranscriptSource(alloc, null);
    defer held_source.deinit(alloc);
    const held = h.shell.stableTranscriptProjectionForFlow(held_source.bytes) orelse
        return error.TestExpectedStableTranscript;
    try std.testing.expect(held.visual_offset > held.history_visual_offset);

    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        "FINAL_LINE_01\nFINAL_LINE_02\nFINAL_LINE_03\npartial tail",
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.committed_scroll_rows);

    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = active_id,
        .outcome = .{ .kind = .completed, .summary = "Read fixed-point fixture" },
    } });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(h.last_frame.planned_scroll_rows > 0);
    try std.testing.expect(h.last_frame.committed_scroll_rows > 0);
    try std.testing.expect(h.last_frame.document_append_bytes > 0);
    try std.testing.expect(h.last_frame.transcript_history_floor_respected);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);

    var released_source = try h.shell.prepareTranscriptSource(alloc, null);
    defer released_source.deinit(alloc);
    const released = h.shell.stableTranscriptProjectionForFlow(released_source.bytes) orelse
        return error.TestExpectedStableTranscript;
    try std.testing.expect(released.history_visual_offset > held.visual_offset);
    try expectGridContains(&h, "partial tail");
}

test "hidden auto approval lifecycle reposition adds no compact scroll rows" {
    var h = try Harness.init(std.testing.allocator, 80, 12, 4);
    defer h.deinit();

    h.shell.notebook.max_transcript_bytes = 64;
    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscriptClassified(
        h.alloc,
        &h.metrics,
        "TRANSCRIPT MARKER 01\n" ++
            "TRANSCRIPT MARKER 02\n" ++
            "TRANSCRIPT MARKER 03\n" ++
            "TRANSCRIPT MARKER 04\n" ++
            "TRANSCRIPT MARKER 05\n" ++
            "TRANSCRIPT MARKER 06\n" ++
            "TRANSCRIPT MARKER 07\n" ++
            "TRANSCRIPT MARKER 08\n" ++
            "TRANSCRIPT MARKER 09\n" ++
            "TRANSCRIPT MARKER 10\n" ++
            "TRANSCRIPT MARKER 11\n" ++
            "TRANSCRIPT MARKER 12\n",
        true,
        .subagent_status,
    );
    try h.renderTranscriptFrame();
    // The first frame owes the rows above its view; later frames write them.
    while (h.shell.historyCatchupPending()) try h.renderTranscriptFrame();
    try h.flush();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        h.shell.transcriptCommitDiagnostic().state,
    );
    var committed_source = try h.shell.prepareTranscriptSource(h.alloc, null);
    defer committed_source.deinit(h.alloc);
    try std.testing.expect(committed_source.bytes.len > h.shell.notebook.transcript.items.len);

    const id = types.ToolLifecycleId{
        .turn_id = 91,
        .call_id = "coalesced-command",
    };
    _ = try h.shell.applyToolLifecycle(h.alloc, .{ .provisional = .{
        .id = id,
        .tool_name = "run_command",
        .activity_kind = .command,
    } });
    _ = try h.shell.appendSemanticNotice(h.alloc, .{
        .topic = "permissions",
        .tone = .success,
        .body = "Auto agent approved this request: Running command.",
        .visibility = .full_only,
    });
    _ = try h.shell.applyToolLifecycle(h.alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"seq 1 1\"}",
        .place_after_current_transcript = true,
    } });
    // Core names the call right after it starts; until then it has no row.
    _ = try h.shell.applyToolLifecycle(h.alloc, .{ .progress = .{ .id = id, .text = "● Running seq 1 1" } });
    const status_entry_id = h.shell.toolActivityRecord(id).?.entry_id;
    var canonical_source = try h.shell.prepareTranscriptSource(h.alloc, null);
    defer canonical_source.deinit(h.alloc);
    try std.testing.expect(std.mem.find(u8, canonical_source.bytes, "Auto agent approved") == null);
    try std.testing.expect(std.mem.find(
        u8,
        canonical_source.bytes,
        "Running",
    ) != null);

    var projection = try buildFullTranscriptProjectionForTest(&h.shell, h.alloc);
    defer projection.deinit(h.alloc);
    const full_source = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(h.alloc, &projection, null, h.shell.layout.cols, 64, 0, std.math.maxInt(usize), null);
    defer h.alloc.free(full_source);
    const notice_index = std.mem.find(u8, full_source, "Auto agent approved") orelse
        return error.TestExpectedEqual;
    const status_index = std.mem.find(u8, full_source, "Running") orelse
        return error.TestExpectedEqual;
    try std.testing.expect(notice_index < status_index);

    try h.renderTranscriptFrameOmittingEntry(status_entry_id);
    try h.flush();

    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        h.shell.transcriptCommitDiagnostic().state,
    );
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.committed_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try expectGridNotContains(&h, "Auto agent approved");
    try expectGridNotContains(&h, "Running seq 1 1");
}

test "completed replay tool entries fit a constrained terminal" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 4);
    _ = try appendCompletedToolStatus(&h, "Ran pwd");
    try h.shell.writeCommandOutputChunk(
        h.alloc,
        &h.metrics,
        commandOutputStyles(),
        .stdout,
        "/workspace\n",
        true,
    );
    try h.shell.flushCommandOutputSummary(
        h.alloc,
        &h.metrics,
        commandOutputStyles(),
        true,
    );
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, "TOOL_REPLAY_FINISHED");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridContains(&h, "Ran pwd");
    try expectGridNotContains(&h, "/workspace");
    try expectGridContains(&h, "TOOL_REPLAY_FINISHED");
    try std.testing.expect(h.shell.last_visible_transcript_last_row <= h.shell.layout.rows);

    try std.testing.expect(h.shell.setTranscriptPresentationDepth(.full));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectGridContains(&h, "/workspace");
}

test "long live command output keeps running tool visible with stable footer" {
    var h = try Harness.init(std.testing.allocator, 80, 14, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    const prompt = try h.alloc.dupe(u8, "run the streaming command");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = prompt, .images = &.{} });
    _ = try appendCompletedToolStatus(&h, "Running python stream");

    var line_index: usize = 1;
    while (line_index <= 18) : (line_index += 1) {
        const line = try h.alloc.print("line-{d}\n", .{line_index});
        defer h.alloc.free(line);
        try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputAnsiStyles(), .stdout, line, true);
    }

    var ctx = defaultFooterContext(&input);
    ctx.stream = .{ .active = true, .command_count = 1, .last_activity_kind = .command };
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    try expectGridContains(&h, "Working");
    try expectGridOccurrenceCount(&h, "Running python stream", 1);
    _ = try findRowContaining(&h, "Running python stream");
    try expectGridNotContains(&h, "line-2");
    const footer_after_first_batch = try findFirstDividerRowAfter(&h, 1);

    while (line_index <= 30) : (line_index += 1) {
        const line = try h.alloc.print("line-{d}\n", .{line_index});
        defer h.alloc.free(line);
        try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputAnsiStyles(), .stdout, line, true);
    }

    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    try expectGridContains(&h, "Working");
    try expectGridOccurrenceCount(&h, "Running python stream", 1);
    const footer_after_second_batch = try findFirstDividerRowAfter(&h, 1);
    try std.testing.expectEqual(footer_after_first_batch, footer_after_second_batch);
}

test "resize keeps transcript-owned active command above output and thinking" {
    var h = try Harness.init(std.testing.allocator, 80, 14, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    const prompt = try h.alloc.dupe(u8, "resize the active tool");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = prompt, .images = &.{} });
    _ = try appendCompletedToolStatus(&h, "Resize activity active");
    var line_index: usize = 1;
    while (line_index <= 18) : (line_index += 1) {
        const line = try h.alloc.print("resize-line-{d}\n", .{line_index});
        defer h.alloc.free(line);
        try h.shell.writeCommandOutputChunk(
            h.alloc,
            &h.metrics,
            commandOutputAnsiStyles(),
            .stdout,
            line,
            true,
        );
    }

    var ctx = defaultFooterContext(&input);
    ctx.stream = .{
        .active = true,
        .command_count = 1,
        .last_activity_kind = .command,
    };
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    try expectGridOccurrenceCount(&h, "Working", 1);
    try expectGridOccurrenceCount(&h, "Resize activity active", 1);
    const status_row = try findRowContaining(&h, "Resize activity active");
    const thinking_row = try findRowContaining(&h, "Working");
    try std.testing.expect(status_row < thinking_row);
    try expectGridNotContains(&h, "resize-line-2");
    try std.testing.expect(h.shell.shimmer_active);
    try std.testing.expect(!h.shell.shimmer_is_overlay);

    try h.driveResize(80, 40, 4, true);
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const resized_status_row = try findRowContaining(&h, "Resize activity active");
    const resized_thinking_row = try findRowContaining(&h, "Working");
    try std.testing.expect(resized_status_row < resized_thinking_row);
    try expectGridNotContains(&h, "resize-line-1");
    try expectGridOccurrenceCount(&h, "Working", 1);
    try expectGridOccurrenceCount(&h, "Resize activity active", 1);
    try std.testing.expect(h.shell.shimmer_active);
    try std.testing.expect(!h.shell.shimmer_is_overlay);
}

test "resize preserves normalized gaps across mixed block types" {
    var h = try Harness.init(std.testing.allocator, 100, 30, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 8);
    _ = try appendCompletedToolStatus(&h, "tool done");
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, "assistant response with enough words to wrap when the terminal gets narrow");
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "system notice\n", .subagent_status);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try h.driveResize(50, 24, 4, true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const tool = try findRowContaining(&h, "tool done");
    const assistant = try findRowContaining(&h, "assistant response");
    const notice = try findRowContaining(&h, "system notice");

    try std.testing.expect(assistant > tool);
    try std.testing.expect(notice > assistant);
    try expectExactlyOneBlankRowBetween(&h, tool, assistant);
}

test "bottom assistant line ending mid-row keeps one blank row before footer" {
    var h = try Harness.init(std.testing.allocator, 80, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(h.alloc);
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        const line = try h.alloc.print("filler line {d}\n", .{i});
        defer h.alloc.free(line);
        try body.appendSlice(h.alloc, line);
    }
    try body.appendSlice(h.alloc, "final assistant tail");
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, body.items);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const final_row = try findRowContaining(&h, "final assistant tail");
    const footer_row = try findFirstDividerRowAfter(&h, final_row);
    try expectAtLeastOneBlankRowBetween(&h, final_row, footer_row);
}

test "approval banner keeps one blank row after bottom assistant line" {
    var h = try Harness.init(std.testing.allocator, 80, 30, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(h.alloc);
    var i: usize = 0;
    while (i < 14) : (i += 1) {
        const line = try h.alloc.print("filler line {d}\n", .{i});
        defer h.alloc.free(line);
        try body.appendSlice(h.alloc, line);
    }
    try body.appendSlice(h.alloc, "final assistant tail");
    _ = try h.shell.streamAssistantChunk(h.alloc, &h.metrics, body.items);
    _ = try approval.syncRequest(h.alloc, .{ .label = "read_file" });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const final_row = try findRowContaining(&h, "final assistant tail");
    const footer_row = try findFirstDividerRowAfter(&h, final_row);
    try expectAtLeastOneBlankRowBetween(&h, final_row, footer_row);
    try expectGridContains(&h, "Would you like to allow this action?");
}

test "approval banner frames prompt after completed tool status" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(h.alloc);
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const line = try h.alloc.print("filler line {d}\n", .{i});
        defer h.alloc.free(line);
        try body.appendSlice(h.alloc, line);
    }
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, body.items, .subagent_status);
    _ = try appendCompletedToolStatus(&h, "Listed project");
    _ = try approval.syncRequest(h.alloc, .{ .label = "read_file" });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const status_row = try findRowContaining(&h, "Listed project");
    const top_divider_row = try findFirstDividerRowAfter(&h, status_row);
    const header_row = try findRowContaining(&h, "Permission needed · Choose one");
    const question_row = try findRowContaining(&h, "Would you like to allow this action?");
    const reason_row = try findRowContaining(&h, "Reason:");
    try expectExactlyOneBlankRowBetween(&h, status_row, top_divider_row);
    try std.testing.expectEqual(top_divider_row + 1, header_row);
    try std.testing.expectEqual(top_divider_row + 2, question_row);
    try std.testing.expectEqual(question_row + 1, reason_row);
    try expectGridContains(&h, "1. Yes");
    try expectGridContains(&h, "2. Yes, and don't ask again");
    try expectGridContains(&h, "3. No");
}

test "welcome logo stays pinned while middle transcript rows overflow" {
    var h = try Harness.init(std.testing.allocator, 96, 43, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewportWithReservedRows(&h.metrics, 6, ui_render.welcome_message_reserved_rows);
    const welcome = try ui_render.welcomeMessage(h.alloc);
    defer h.alloc.free(welcome);
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, welcome, true, .welcome);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(h.alloc);
    var i: usize = 0;
    while (i < 45) : (i += 1) {
        const line = try h.alloc.print("content line {d}\n", .{i});
        defer h.alloc.free(line);
        try body.appendSlice(h.alloc, line);
    }
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, body.items, true, .subagent_status);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridContains(&h, "Run /help for commands");
    try expectGridContains(&h, "𝒇x v");
    try expectGridNotContains(&h, "content line 0");
    try expectGridContains(&h, "content line 44");
}

test "welcome logo stays pinned during footer-reserved overflow" {
    var h = try Harness.init(std.testing.allocator, 96, 43, 4);
    defer h.deinit();

    try h.shell.initViewportWithReservedRows(&h.metrics, 6, ui_render.welcome_message_reserved_rows);
    const welcome = try ui_render.welcomeMessage(h.alloc);
    defer h.alloc.free(welcome);
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, welcome, true, .welcome);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(h.alloc);
    var i: usize = 0;
    while (i < 45) : (i += 1) {
        const line = try h.alloc.print("content line {d}\n", .{i});
        defer h.alloc.free(line);
        try body.appendSlice(h.alloc, line);
    }
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, body.items, true, .subagent_status);

    try h.renderTranscriptFrameWithBottomReservation(3);
    try h.flush();

    try std.testing.expect(h.shell.last_visible_transcript_split_active);
    try std.testing.expect(h.shell.last_visible_transcript_split_suffix_start_line > h.shell.last_visible_transcript_split_prefix_lines);
    try expectGridContains(&h, "𝒇x v");
    try expectGridContains(&h, "Run /help for commands");
    try expectGridNotContains(&h, "content line 0");
    try expectGridContains(&h, "content line 44");
}

/// A launch on a 40x7 terminal: the welcome and four rows that a 3-row area
/// cannot hold, so the first frame pins the welcome above the last row.
fn startPinnedWelcome(h: *Harness, screen: *FillScrollback, input: *const InputRuntime, approval: *const approval_prompt.ApprovalPrompt) !void {
    try h.shell.initViewportWithReservedRows(&h.metrics, 1, ui_render.welcome_message_reserved_rows);
    const welcome = try ui_render.welcomeMessage(h.alloc);
    defer h.alloc.free(welcome);
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, welcome, true, .welcome);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "note 1\nnote 2\nnote 3\nnote 4\n", true);
    try fillFrame(h, screen, input, approval);
}

/// How many of `rows` hold `needle`.
fn rowsHolding(rows: []const []u8, needle: []const u8) usize {
    var count: usize = 0;
    for (rows) |row| {
        if (std.mem.find(u8, row, needle) != null) count += 1;
    }
    return count;
}

test "a first frame that pins the welcome above the last rows writes every row once" {
    // The pinned welcome shows rows that do not follow each other in the
    // flow (the welcome, then the last note). Its commit must not claim the
    // screen holds the flow's first rows in order, or the next frame scrolls
    // the last note into scrollback where the first one belongs.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 7, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 7);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try startPinnedWelcome(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.last_visible_transcript_split_active);
    var rows = try fillRowsOnceWritten(&h, &screen, &input, &approval);
    defer freeFillRows(alloc, &rows);
    try std.testing.expectEqual(@as(usize, 1), rowsHolding(rows.items, "Run /help for commands"));
    try expectNamedRowsOnceInOrder(rows.items, &.{ "note 1", "note 2", "note 3", "note 4" });
}

test "a pinned welcome over a long overflow writes every row once" {
    // The setup of "welcome logo stays pinned during footer-reserved
    // overflow": 45 rows under the welcome, of which the first frame shows
    // only the last.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 96, 43, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(96, 43);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewportWithReservedRows(&h.metrics, 6, ui_render.welcome_message_reserved_rows);
    const welcome = try ui_render.welcomeMessage(alloc);
    defer alloc.free(welcome);
    try h.shell.writeTranscriptClassified(alloc, &h.metrics, welcome, true, .welcome);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    var names: [45][]const u8 = undefined;
    var name_bufs: [45][24]u8 = undefined;
    for (&names, &name_bufs, 0..) |*name, *buf, i| {
        name.* = try std.mem.print(buf, "content line {d}", .{i});
        try body.appendSlice(alloc, name.*);
        try body.append(alloc, '\n');
    }
    try h.shell.writeTranscriptClassified(alloc, &h.metrics, body.items, true, .subagent_status);
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.last_visible_transcript_split_active);

    var rows = try fillRowsOnceWritten(&h, &screen, &input, &approval);
    defer freeFillRows(alloc, &rows);
    try std.testing.expectEqual(@as(usize, 1), rowsHolding(rows.items, "Run /help for commands"));
    try expectNamedRowsOnceInOrder(rows.items, &names);
}

test "a row after a frame the terminal took no byte of lands in a free row of the TUI and scrolls nothing" {
    // The frame after one that took no byte recovers it, and its
    // new row fits under the others, so no row leaves the top.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    for ([_][]const u8{ "row 1\n", "row 2\n" }) |line| {
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, line, .unknown_raw);
    }
    try fillFrame(&h, &screen, &input, &approval);

    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "row 3\n", .unknown_raw);
    var none = PartialFrameSink{ .file = h.file, .accept = 0, .shell = &h.shell };
    h.shell.test_frame_sink = none.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;

    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "row 4\n", .unknown_raw);
    try fillFrame(&h, &screen, &input, &approval);
    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 4) return error.TestRowsNeverWritten;
        try fillFrame(&h, &screen, &input, &approval);
    }

    errdefer std.debug.print("scrollback rows: {d}\n", .{screen.rows.items.len});
    try std.testing.expectEqual(@as(usize, 0), screen.rows.items.len);
    var rows = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
    defer freeFillRows(alloc, &rows);
    var named: usize = 0;
    for (rows.items) |row| {
        if (row.len == 0) continue;
        var want_buf: [16]u8 = undefined;
        try std.testing.expectEqualStrings(try std.mem.print(&want_buf, "row {d}", .{named + 1}), row);
        named += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), named);
    try expectFillScrollbackIsStore(&h, &screen, &.{});
}

test "frames after a pinned welcome reach a stable commit while rows keep arriving, and write every row once" {
    // The pin lasts while no frame reached the terminal whole
    // (`has_committed_frame`), so a busy terminal that cuts the first frames
    // repeats it. The first frame after a whole one has no pin and commits
    // stable, whatever arrives meanwhile.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 7, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 7);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    var names: [12][]const u8 = undefined;
    var name_bufs: [12][16]u8 = undefined;
    for (&names, &name_bufs, 0..) |*name, *buf, i| name.* = try std.mem.print(buf, "note {d}", .{i + 1});

    var cut = PartialFrameSink{ .file = h.file, .accept = 40, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try startPinnedWelcome(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    var next: usize = 4;
    while (next < 7) : (next += 1) {
        const line = try std.mem.concat(alloc, u8, &.{ names[next], "\n" });
        defer alloc.free(line);
        try h.shell.writeTranscript(alloc, &h.metrics, line, true);
        // No frame reached the terminal whole, so this one pins the welcome
        // again.
        errdefer std.debug.print("a cut frame counted as whole before frame {d}\n", .{next});
        try std.testing.expect(!h.shell.has_committed_frame);
        var again = PartialFrameSink{ .file = h.file, .accept = 40, .shell = &h.shell };
        h.shell.test_frame_sink = again.sink();
        try fillFrame(&h, &screen, &input, &approval);
        h.shell.test_frame_sink = null;
    }

    var whole_frames: usize = 0;
    while (h.shell.transcriptCommitDiagnostic().state != .stable) : (whole_frames += 1) {
        if (whole_frames >= 3) return error.TestPinnedWelcomeNeverStable;
        const line = try std.mem.concat(alloc, u8, &.{ names[next], "\n" });
        defer alloc.free(line);
        next += 1;
        try h.shell.writeTranscript(alloc, &h.metrics, line, true);
        try h.shell.drainOwedBytes(&h.metrics);
        try fillFrame(&h, &screen, &input, &approval);
        // The first whole frame still pins the welcome: none reached the
        // terminal whole before it.
        if (whole_frames == 0) {
            errdefer std.debug.print("the first whole frame did not pin the welcome\n", .{});
            try std.testing.expect(h.shell.last_visible_transcript_split_active);
        }
    }
    while (next < names.len) : (next += 1) {
        const line = try std.mem.concat(alloc, u8, &.{ names[next], "\n" });
        defer alloc.free(line);
        try h.shell.writeTranscript(alloc, &h.metrics, line, true);
        try h.shell.drainOwedBytes(&h.metrics);
        try fillFrame(&h, &screen, &input, &approval);
    }
    var rows = try fillRowsOnceWritten(&h, &screen, &input, &approval);
    defer freeFillRows(alloc, &rows);
    try std.testing.expectEqual(@as(usize, 1), rowsHolding(rows.items, "Run /help for commands"));
    try expectNamedRowsOnceInOrder(rows.items, &names);
}

test "welcome pinning does not hide submitted user prompt" {
    var h = try Harness.init(std.testing.allocator, 82, 47, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewportWithReservedRows(&h.metrics, 10, ui_render.welcome_message_reserved_rows);
    const welcome = try ui_render.welcomeMessage(h.alloc);
    defer h.alloc.free(welcome);
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, welcome, true, .welcome);

    const prompt = try h.alloc.dupe(u8, "PLEASE KEEP THIS PROMPT VISIBLE");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = prompt, .images = &.{} });

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(h.alloc);
    var i: usize = 0;
    while (i < 28) : (i += 1) {
        const line = try h.alloc.print("assistant tail line {d}\n", .{i});
        defer h.alloc.free(line);
        try body.appendSlice(h.alloc, line);
    }
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, body.items, true, .subagent_status);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(!h.shell.last_visible_transcript_split_active);
    try expectGridContains(&h, "PLEASE KEEP THIS PROMPT VISIBLE");
    try expectGridContains(&h, "assistant tail line 27");
}

test "render engine preserves transcript footer activity behavior" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 96, 43, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewportWithReservedRows(&h.metrics, 6, ui_render.welcome_message_reserved_rows);
    const welcome = try ui_render.welcomeMessage(alloc);
    defer alloc.free(welcome);
    try h.shell.writeTranscriptClassified(alloc, &h.metrics, welcome, true, .welcome);

    _ = try appendCompletedToolStatus(&h, "Listed src/ui");
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "The renderer should preserve exactly one paragraph gap after tools.");
    _ = try appendCompletedToolStatus(&h, "Ran subagent: Verify render behavior");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const welcome_row = try findRowContaining(&h, "Run /help");
    const tool_row = try findRowContaining(&h, "Listed src/ui");
    const assistant_row = try findRowContaining(&h, "preserve exactly one paragraph gap");
    const subagent_row = try findRowContaining(&h, "Ran subagent:");
    const idle_footer_row = try findFirstDividerRowAfter(&h, subagent_row);

    try std.testing.expect(welcome_row >= h.shell.viewport_top_row);
    try std.testing.expect(tool_row < assistant_row);
    try std.testing.expect(assistant_row < subagent_row);
    try expectExactlyOneBlankRowBetween(&h, subagent_row, idle_footer_row);
    try std.testing.expect(h.shell.last_visible_transcript_last_row >= subagent_row);
    try std.testing.expect(h.shell.last_visible_transcript_last_row <= h.shell.layout.content_bottom);

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    const cursor_reserved_rows: u16 = if (h.shell.cursor_col == 1) 1 else 2;
    const expected_thinking_reserved_rows = h.shell.transientAssistantGapRows() +| cursor_reserved_rows;
    const idle_gap_rows: u16 = if (h.shell.last_visible_transcript_last_row == 0 or
        render_engine.transcript_blocks.footerBoundaryGapRowsForTail(h.shell.last_visible_transcript_tail_kind) == 0)
        0
    else blk: {
        const base_top = h.shell.footerTopRowForExtra(h.shell.extra_input_rows);
        const threshold: u32 = @as(u32, h.shell.last_visible_transcript_last_row) +
            @intFromBool(!h.shell.last_visible_transcript_last_row_blank);
        break :blk if (@as(u32, base_top) <= threshold) 1 else 0;
    };
    const expected_thinking_footer_delta = if (expected_thinking_reserved_rows > idle_gap_rows)
        expected_thinking_reserved_rows - idle_gap_rows
    else
        0;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    const thinking_row = try findRowContaining(&h, "Working");
    const thinking_footer_row = try findFirstDividerRowAfter(&h, thinking_row);
    try std.testing.expect(expected_thinking_footer_delta > 0);
    try std.testing.expectEqual(idle_footer_row + expected_thinking_footer_delta, thinking_footer_row);
    try std.testing.expect(thinking_row < thinking_footer_row);

    ctx.stream.active = false;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    try expectGridNotContains(&h, "Working");
    const restored_footer_row = try findFirstDividerRowAfter(&h, subagent_row);
    try std.testing.expectEqual(idle_footer_row, restored_footer_row);

    const non_empty_rows = try firstNonEmptyRows(&h, alloc);
    defer alloc.free(non_empty_rows);
    for (non_empty_rows) |row| {
        try std.testing.expect(row >= h.shell.viewport_top_row);
    }

    var filler: std.ArrayList(u8) = .empty;
    defer filler.deinit(alloc);
    var filler_line: usize = 0;
    while (filler_line < 45) : (filler_line += 1) {
        const line = try alloc.print("overflow filler line {d}\n", .{filler_line});
        defer alloc.free(line);
        try filler.appendSlice(alloc, line);
    }
    try h.shell.writeTranscriptClassified(alloc, &h.metrics, filler.items, true, .subagent_status);

    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "\x1b[2m  │ subagent done | checked rendering\n\x1b[0m", .subagent_status);

    _ = try appendCompletedToolStatus(&h, "Writing render-engine-plan");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const status_only_row = try findRowContaining(&h, "Writing render-engine-plan");
    const status_only_footer_row = try findFirstDividerRowAfter(&h, status_only_row);

    try std.testing.expect(!h.shell.last_visible_transcript_split_active);
    try expectGridNotContains(&h, "overflow filler line 0");
    try expectGridContains(&h, "overflow filler line 44");
    try expectExactlyOneBlankRowBetween(&h, status_only_row, status_only_footer_row);

    try h.shell.writeCommandOutputChunk(
        alloc,
        &h.metrics,
        commandOutputStyles(),
        .stdout,
        "line one\n",
        true,
    );
    try h.shell.writeCommandOutputChunk(
        alloc,
        &h.metrics,
        commandOutputStyles(),
        .stdout,
        "line two\n",
        true,
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const subagent_done_row = try findRowContaining(&h, "subagent done");
    const status_row = try findRowContaining(&h, "Writing render-engine-plan");
    const footer_row = try findFirstDividerRowAfter(&h, status_row);

    try std.testing.expect(subagent_done_row < status_row);
    try expectGridNotContains(&h, "│ line one");
    try expectGridNotContains(&h, "│ line two");
    try std.testing.expect(status_row < footer_row);
    try std.testing.expect(!h.shell.last_visible_transcript_split_active);

    ctx = defaultFooterContext(&input);
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    try std.testing.expect(!h.shell.shimmer_active);
    try std.testing.expectEqual(status_row, try findRowContaining(&h, "Writing render-engine-plan"));

    ctx.steering_messages = &.{"pending steering"};
    ctx.steering_waits_for_boundary = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    try std.testing.expect(!h.shell.shimmer_active);
    const restored_status_row = try findRowContaining(&h, "Writing render-engine-plan");
    const banner_row = try findRowContaining(&h, "pending steering");
    try expectGridNotContains(&h, "│ line two");
    try std.testing.expect(restored_status_row < banner_row);
    try std.testing.expect(banner_row < h.shell.layout.rows);

    try h.driveResize(72, 24, 4, false);
    try h.driveResize(96, 43, 4, true);
    try h.renderTranscriptFrame();
    h.frame_redraw = true;
    ctx = defaultFooterContext(&input);
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    try std.testing.expect(h.shell.cursor_row >= h.shell.viewport_top_row);
    try std.testing.expect(h.shell.cursor_row <= h.shell.layout.rows);
    try std.testing.expect(h.shell.cursor_col >= 1);
    try std.testing.expect(h.shell.cursor_col <= h.shell.layout.cols);
    try std.testing.expect(h.shell.last_visible_transcript_last_row <= h.shell.layout.rows);
}

test "runtime decomposition preserves command output state and replaceable paint state" {
    var h = try Harness.init(std.testing.allocator, 96, 36, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 4);
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, "header\n", true, .subagent_status);
    try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputStyles(), .stdout, "visible\n", true);
    try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputStyles(), .stdout, "hidden\n", true);
    try h.shell.flushCommandOutputSummary(h.alloc, &h.metrics, commandOutputStyles(), true);
    const status_id = try h.shell.appendReplaceableTranscriptLineClassified(h.alloc, &h.metrics, "Running tests\n", .subagent_status);
    try std.testing.expect(try transcript_store.replaceTrailingTranscriptLine(&h.shell, h.alloc, &h.metrics, "Tests passed\n"));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridContains(&h, "Tests passed");
    try expectGridNotContains(&h, "│ visible");
    try expectGridNotContains(&h, "│ hidden");
    try expectGridNotContains(&h, "ctrl+o to view");
    try std.testing.expect(h.shell.notebook.replaceable_last_line);
    try std.testing.expectEqual(status_id, transcript_store.replaceableEntryId(&h.shell).?);

    try std.testing.expect(h.shell.setTranscriptPresentationDepth(.full));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridContains(&h, "Tests passed");
    // Ctrl+O shows output under the tool at the detail indent, no rail.
    try expectGridContains(&h, "    visible");
    try expectGridContains(&h, "    hidden");
    try expectGridNotContains(&h, "command lines folded");

    try h.driveResize(72, 24, 4, false);
    try h.driveResize(96, 36, 4, true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridContains(&h, "Tests passed");
    // Ctrl+O shows output under the tool at the detail indent, no rail.
    try expectGridContains(&h, "    visible");
    try expectGridContains(&h, "    hidden");
    try expectGridNotContains(&h, "command lines folded");

    try std.testing.expect(h.shell.setTranscriptPresentationDepth(.inline_mode));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridContains(&h, "Tests passed");
    try expectGridNotContains(&h, "│ visible");
    try expectGridNotContains(&h, "│ hidden");
    try expectGridNotContains(&h, "ctrl+o to view");
    try std.testing.expect(h.shell.notebook.replaceable_last_line);
    try std.testing.expectEqual(status_id, transcript_store.replaceableEntryId(&h.shell).?);
    try std.testing.expect(h.shell.notebook.replaceable_start <= h.shell.notebook.transcript.items.len);
    try std.testing.expectEqual(@as(usize, 1), h.shell.notebook.command_output_blocks.items.len);
    try std.testing.expectEqualStrings("visible", h.shell.notebook.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqualStrings("hidden", h.shell.notebook.command_output_blocks.items[0].lines.items[1].text);
}

fn checkNextPromptAdmissionPreservesCommittedHistory(resize_before_cancel: bool) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 124, 36, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(alloc);

    const response =
        "SCROLLBACK_LINE_01\nSCROLLBACK_LINE_02\nSCROLLBACK_LINE_03\n" ++
        "SCROLLBACK_LINE_04\nSCROLLBACK_LINE_05\nSCROLLBACK_LINE_06\n" ++
        "SCROLLBACK_LINE_07\nSCROLLBACK_LINE_08\nSCROLLBACK_LINE_09\n" ++
        "SCROLLBACK_LINE_10\nSCROLLBACK_LINE_11\nSCROLLBACK_LINE_12\n" ++
        "SCROLLBACK_LINE_13\nSCROLLBACK_LINE_14\nSCROLLBACK_LINE_15\n" ++
        "SCROLLBACK_LINE_16\nSCROLLBACK_LINE_17\nSCROLLBACK_LINE_18\n" ++
        "SCROLLBACK_LINE_19\nSCROLLBACK_LINE_20\nSCROLLBACK_LINE_21\n" ++
        "SCROLLBACK_LINE_22\nSCROLLBACK_LINE_23\n" ++
        "\x1b[1mSCROLLBACK_LINE_24";
    const draft = text_utils.repeat("unsent composer draft ", 8);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, response);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try input.edit_state.input.appendSlice(alloc, draft);
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(h.shell.setTranscriptPresentationDepth(.full));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expect(h.shell.setTranscriptPresentationDepth(.inline_mode));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    if (resize_before_cancel) {
        try h.driveResize(68, 18, 4, true);
        h.frame_redraw = true;
        try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
        try h.flush();
    }

    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        " CONTINUED\x1b[0m\n",
    );
    _ = try h.shell.appendSemanticNotice(alloc, .{
        .topic = "response",
        .tone = .cancelled,
        .body = "Interrupted by user",
    });
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        h.shell.transcriptCommitDiagnostic().state,
    );

    _ = try h.shell.writeUserPromptCard(
        alloc,
        &h.metrics,
        .{ .text = @constCast("NEXT_PROMPT_SCROLL_FIRST"), .images = &.{} },
        true,
        &.{},
    );
    if (h.shell.transcriptCommitDiagnostic().state != .stable) {
        std.debug.print(
            "next prompt invalidated committed history resize={} diagnostic={any}\n",
            .{ resize_before_cancel, h.shell.transcriptCommitDiagnostic() },
        );
        return error.TestExpectedStableTranscript;
    }
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(h.last_frame.transcript_history_floor_respected);
    try std.testing.expectEqual(
        h.last_frame.planned_scroll_rows,
        h.last_frame.committed_scroll_rows,
    );
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        h.shell.transcriptCommitDiagnostic().state,
    );
    try expectGridContains(&h, "SCROLLBACK_LINE_24");
    try expectGridContains(&h, "NEXT_PROMPT_SCROLL_FIRST");
}

test "next prompt admission preserves committed history at stable geometry" {
    try checkNextPromptAdmissionPreservesCommittedHistory(false);
}

test "next prompt admission preserves committed history after a settled resize" {
    try checkNextPromptAdmissionPreservesCommittedHistory(true);
}

test "long context notice survives full transcript growth and later compact resizes" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 123, 34, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    const notice_body = text_utils.repeat("x", 377) ++ "\n";
    h.shell.setCommandOutputRenderPolicy(commandOutputAnsiStyles());
    _ = try h.shell.appendSemanticNotice(alloc, .{
        .topic = "context",
        .tone = .warning,
        .body = notice_body,
        .visibility = .full_only,
    });
    try std.testing.expectEqual(@as(usize, 1), h.shell.notebook.entries.items.len);
    try std.testing.expect(h.shell.notebook.entries.items[0] == .semantic_notice);
    try std.testing.expectEqualStrings("context", h.shell.notebook.entries.items[0].semantic_notice.topic);
    try std.testing.expectEqualStrings(notice_body, h.shell.notebook.entries.items[0].semantic_notice.body);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, h.shell.notebook.entries.items[0].semantic_notice.visibility);
    const rendered_notice = try render_engine.transcript_blocks.renderSemanticNotice(
        alloc,
        .{
            .topic = h.shell.notebook.entries.items[0].semantic_notice.topic,
            .tone = h.shell.notebook.entries.items[0].semantic_notice.tone,
            .body = h.shell.notebook.entries.items[0].semantic_notice.body,
            .visibility = h.shell.notebook.entries.items[0].semantic_notice.visibility,
        },
        commandOutputAnsiStyles(),
        123,
    );
    defer alloc.free(rendered_notice);
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, rendered_notice, "\n") + 1);
    try std.testing.expectEqualStrings("", h.shell.notebook.transcript.items);

    try h.shell.writeTranscriptClassified(
        alloc,
        &h.metrics,
        "compact marker\n",
        true,
        .subagent_status,
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectGridContains(&h, "compact marker");
    try expectGridNotContains(&h, "xxxxxxxx");

    try std.testing.expect(h.shell.setTranscriptPresentationDepth(.full));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectGridContains(&h, "xxxxxxxx");

    const assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&h.shell, alloc);
    const assistant = transcript_store.lookupAssistantSegments(&h.shell, assistant_id) orelse
        return error.TestExpectedAssistantSegments;
    for (0..25) |index| {
        var line: [48]u8 = undefined;
        const text = try std.mem.print(&line, "later response row {d}\n", .{index + 1});
        try assistant.text.appendSlice(alloc, text);
    }
    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    try expectGridContains(&h, "Working");

    try std.testing.expect(h.shell.setTranscriptPresentationDepth(.inline_mode));
    try h.shell.writeTranscriptClassified(
        alloc,
        &h.metrics,
        "second prompt marker\n",
        true,
        .subagent_status,
    );
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "second response\n");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectGridContains(&h, "second response");
    try expectGridNotContains(&h, "xxxxxxxx");

    try h.driveResize(119, 32, 4, true);
    try h.driveResize(123, 34, 4, true);
    try expectGridContains(&h, "second response");
    try expectGridNotContains(&h, "xxxxxxxx");
}

test "folded command output survives canonical resize repaint" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 96, 30, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(alloc);
    const styles = commandOutputStyles();

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "prefix 00\nprefix 01\nprefix 02\nprefix 03\nprefix 04\nprefix 05\n" ++
            "prefix 06\nprefix 07\nprefix 08\nprefix 09\nprefix 10\nprefix 11\n",
        true,
    );
    try h.shell.writeCommandOutputChunk(
        alloc,
        &h.metrics,
        styles,
        .stdout,
        "fold-visible\n",
        true,
    );
    try h.shell.writeCommandOutputChunk(
        alloc,
        &h.metrics,
        styles,
        .stdout,
        "fold-hidden-one\n",
        true,
    );
    try h.shell.writeCommandOutputChunk(
        alloc,
        &h.metrics,
        styles,
        .stderr,
        "fold-hidden-two\n",
        true,
    );
    try h.shell.flushCommandOutputSummary(
        alloc,
        &h.metrics,
        styles,
        true,
    );
    try std.testing.expect(
        h.shell.setTranscriptPresentationDepth(.full),
    );
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "tail 00\ntail 01\ntail 02\ntail 03\ntail 04\ntail 05\n" ++
            "tail 06\ntail 07\ntail 08\ntail 09\ntail 10\ntail 11\n" ++
            "tail 12\ntail 13\ntail 14\ntail 15\ntail 16\ntail 17\n" ++
            "tail 18\ntail 19\n",
        true,
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try h.vt.resize(54, 20);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(54, 20, 4), true, null);
    h.shell.resize_history_row_delta = 4;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    h.shell.resize_history_row_delta = null;
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try std.testing.expect(!h.shell.terminal_reset_pending);
    try h.shell.writeCommandOutputChunk(
        alloc,
        &h.metrics,
        styles,
        .stdout,
        "compatible-live-output\n",
        true,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try h.vt.resize(96, 30);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(96, 30, 4), true, null);
    h.shell.resize_history_row_delta = 0;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try std.testing.expect(!h.shell.terminal_reset_pending);
    if (std.mem.count(u8, h.shell.notebook.transcript.items, "fold-hidden-one") != 1) {
        return error.TestExpectedOneFoldedStdoutMarker;
    }
    if (std.mem.count(u8, h.shell.notebook.transcript.items, "fold-hidden-two") != 1) {
        return error.TestExpectedOneFoldedStderrMarker;
    }
    if (std.mem.count(u8, h.shell.notebook.transcript.items, "compatible-live-output") != 1) {
        return error.TestExpectedOneCompatibleOutputMarker;
    }
    try expectGridContains(&h, "fold-hidden-one");
    try expectGridContains(&h, "fold-hidden-two");

    h.shell.resize_history_row_delta = null;
    try h.shell.writeCommandOutputChunk(
        alloc,
        &h.metrics,
        styles,
        .stdout,
        "post-restore-output\n",
        true,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expect(
        h.last_frame.document_append_bytes > 0 or
            h.shell.transcriptCommitDiagnostic().state ==
                transcript_runtime.TranscriptCommitDiagnosticState.recovering,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, h.shell.notebook.transcript.items, "post-restore-output"),
    );
}

test "conversation tail takes priority over pinned welcome" {
    var h = try Harness.init(std.testing.allocator, 96, 22, 4);
    defer h.deinit();

    try h.shell.initViewportWithReservedRows(&h.metrics, 6, ui_render.welcome_message_reserved_rows);
    const welcome = try ui_render.welcomeMessage(h.alloc);
    defer h.alloc.free(welcome);
    try h.shell.writeTranscriptClassified(h.alloc, &h.metrics, welcome, true, .welcome);

    const prompt = try h.alloc.dupe(u8, "user message must stay visible");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = prompt, .images = &.{} });
    const assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&h.shell, h.alloc);
    const segs = transcript_store.lookupAssistantSegments(&h.shell, assistant_id) orelse unreachable;
    try segs.text.appendSlice(h.alloc, "assistant response line 1\nassistant response line 2\nassistant response line 3\nassistant response line 4");

    try h.renderTranscriptFrame();
    try h.flush();

    try std.testing.expect(!h.shell.last_visible_transcript_split_active);
    try expectGridContains(&h, "user message must stay visible");
    try expectGridContains(&h, "assistant response line 4");
}

test "long transcript overflow does not start or end on orphan gap rows" {
    var h = try Harness.init(std.testing.allocator, 60, 14, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(h.alloc);

    try h.shell.initViewport(&h.metrics, 1);
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        const line = try h.alloc.print("block-{d}\n", .{i});
        defer h.alloc.free(line);
        _ = try h.shell.appendSemanticNotice(h.alloc, .{
            .topic = "system",
            .tone = .information,
            .body = std.mem.trimEnd(u8, line, "\n"),
        });
    }
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const footer_row = try findFirstDividerRowAfter(&h, 1);
    try std.testing.expect(footer_row > 2);

    var first_content_row: ?u16 = null;
    var row: u16 = 1;
    while (row < footer_row) : (row += 1) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(h.alloc);
        try h.vt.rowTextTrimmed(row, &buf);
        if (std.mem.find(u8, buf.items, "block-") != null) {
            first_content_row = row;
            break;
        }
    }

    try std.testing.expect(first_content_row != null);
    try std.testing.expect(first_content_row.? < footer_row);
    var tail: std.ArrayList(u8) = .empty;
    defer tail.deinit(h.alloc);
    try h.vt.rowTextTrimmed(footer_row - 1, &tail);
    if (tail.items.len == 0) {
        var before_gap: std.ArrayList(u8) = .empty;
        defer before_gap.deinit(h.alloc);
        try h.vt.rowTextTrimmed(footer_row - 2, &before_gap);
        try std.testing.expect(std.mem.find(u8, before_gap.items, "block-") != null);
    } else {
        try std.testing.expect(std.mem.find(u8, tail.items, "block-") != null);
    }
}

test "settled resize emits a replay_viewport pass" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 4);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "hello\n", true);
    try h.flush();

    const before_replays = h.metrics.debounced_resizes;
    try h.driveResize(60, 20, 4, true);

    try std.testing.expectEqual(before_replays + 1, h.metrics.debounced_resizes);
}

/// A shell printed one line on row 1 and left the cursor on the row below
/// it; fx starts where `launch` puts it, or at the footer row without an
/// answer, as `app_lifecycle.finishLaunchViewport` does. The empty rows
/// between the shell's line and fx's first row, counting the rows that
/// scrolled above the screen.
fn emptyRowsBelowShellLine(h: *Harness, launch: *const shell_runtime.launch_cursor.LaunchCursor) !usize {
    const shell_line = "$ fx --resume last";
    h.vt.cursor_row = 1;
    h.vt.cursor_col = 1;
    try h.vt.feed(shell_line ++ "\r\n");
    const start_row = if (launch.position) |position| position.row else h.shell.layout.content_bottom;
    try h.initStartupViewport(start_row, 0);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "resumed turn\n", .subagent_status);
    try h.renderTranscriptFrame();
    const scrolled = try flushCountingScrolls(h);

    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(h.alloc);
    var row: u16 = 1;
    while (row <= h.shell.layout.rows) : (row += 1) {
        row_text.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(row, &row_text);
        if (std.mem.find(u8, row_text.items, "resumed turn") != null) {
            // The shell's line moved up by the rows that scrolled.
            return @as(usize, row) + scrolled - 2;
        }
        if (row == 1 and scrolled == 0) {
            try std.testing.expectEqualStrings(shell_line, row_text.items);
        } else {
            try std.testing.expectEqualStrings("", row_text.items);
        }
    }
    return error.TestExpectedFxRow;
}

/// `Harness.flush`, and how many rows the bytes scrolled off the screen.
fn flushCountingScrolls(h: *Harness) !u16 {
    const total = try h.file.length(io_mod.getIo());
    if (total <= h.read_offset) return 0;
    const buf = try h.alloc.alloc(u8, @intCast(total - h.read_offset));
    defer h.alloc.free(buf);
    const n = try h.file.readPositionalAll(io_mod.getIo(), buf, h.read_offset);
    var stats: vt_emulator.FeedStats = .{};
    try h.vt.feedWithStats(buf[0..n], &stats);
    h.read_offset += n;
    try std.testing.expectEqual(@as(u16, 1), h.vt.scroll_top);
    return stats.scroll_rows;
}

test "a launch cursor answer that comes 600 ms after the query puts fx right below the shell's text" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();
    var launch: shell_runtime.launch_cursor.LaunchCursor = .{};
    const asked_ms: i64 = 50_000;
    launch.noteAsked(asked_ms);
    // The terminal answers 600 ms after the query, later than fx used to
    // wait; fx gives up only when no time is left.
    if (launch.remainingMs(asked_ms + 600) == 0) launch.giveUp(.no_answer);
    for ("\x1b[2;1R\x1b[2;2R") |byte| launch.feed(byte);

    try std.testing.expectEqual(@as(usize, 0), try emptyRowsBelowShellLine(&h, &launch));
}

test "a terminal that never answers the launch cursor query leaves fx at the footer row, and says why" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();
    var launch: shell_runtime.launch_cursor.LaunchCursor = .{};
    launch.noteAsked(50_000);
    try std.testing.expectEqual(@as(i32, 0), launch.remainingMs(50_000 + shell_runtime.launch_cursor.cursor_reply_deadline_ms));
    launch.giveUp(.no_answer);

    // The one case where fx writes rows it did not mean, which it traces as
    // `launch_cursor_unknown` with this reason.
    try std.testing.expectEqual(shell_runtime.launch_cursor.Miss.no_answer, launch.miss.?);
    try std.testing.expectEqual(@as(usize, h.shell.layout.content_bottom - 2), try emptyRowsBelowShellLine(&h, &launch));
}

test "provisional first frame draws before the launch cursor answer, then reanchors right below the shell line with no stale rows" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();
    const shell_line = "$ fx";
    h.vt.cursor_row = 1;
    h.vt.cursor_col = 1;
    try h.vt.feed(shell_line ++ "\r\n");

    // First frame draws provisionally relative to the shell cursor without waiting for CPR.
    try h.shell.initProvisionalLaunchViewport(&h.metrics, ui_render.welcome_message_reserved_rows);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "Run /help for commands\n", .welcome);
    try h.renderTranscriptFrame();
    try std.testing.expectEqual(@as(u16, 0), try flushCountingScrolls(&h));

    // Late CPR arrives reporting row 2: settles onto physical row 2 with zero scroll and zero stale rows.
    try std.testing.expect(h.shell.settleProvisionalLaunchWithRow(&h.metrics, 2));
    try std.testing.expectEqual(@as(u16, 2), h.shell.owned_top_row);
    try h.renderTranscriptFrame();
    try std.testing.expectEqual(@as(u16, 0), try flushCountingScrolls(&h));

    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(h.alloc);
    try h.vt.rowTextTrimmed(1, &row_text);
    try std.testing.expectEqualStrings(shell_line, row_text.items);

    row_text.clearRetainingCapacity();
    try h.vt.rowTextTrimmed(2, &row_text);
    try std.testing.expect(std.mem.find(u8, row_text.items, "Run /help for commands") != null);

    var row: u16 = 19;
    while (row <= h.shell.layout.rows) : (row += 1) {
        row_text.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(row, &row_text);
        try std.testing.expectEqualStrings("", row_text.items);
    }
}

test "provisional first frame does not overwrite shell lines near the bottom of the screen" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();
    h.vt.cursor_row = 1;
    h.vt.cursor_col = 1;
    for (1..21) |i| {
        const line = try h.alloc.print("SHELL-{d}\r\n", .{i});
        defer h.alloc.free(line);
        try h.vt.feed(line);
    }

    try h.shell.initProvisionalLaunchViewport(&h.metrics, ui_render.welcome_message_reserved_rows);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "Run /help for commands\n", .welcome);
    try h.renderTranscriptFrame();
    _ = try flushCountingScrolls(&h);

    // Every shell line from SHELL-19 and SHELL-20 must survive (not overwritten by provisional paint).
    try expectGridContains(&h, "SHELL-19");
    try expectGridContains(&h, "SHELL-20");

    // Late CPR reports row 21: settles cleanly onto the true physical row without losing any shell line.
    try std.testing.expect(h.shell.settleProvisionalLaunchWithRow(&h.metrics, 21));
    try h.renderTranscriptFrame();
    _ = try flushCountingScrolls(&h);
    try expectGridContains(&h, "SHELL-19");
    try expectGridContains(&h, "SHELL-20");
    try expectGridContains(&h, "Run /help for commands");
}

test "sending a prompt during provisional launch keeps zero blank rows when late CPR arrives" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();
    h.vt.cursor_row = 1;
    h.vt.cursor_col = 1;
    for (1..6) |i| {
        const line = try h.alloc.print("SHELL-{d}\r\n", .{i});
        defer h.alloc.free(line);
        try h.vt.feed(line);
    }

    try h.shell.initProvisionalLaunchViewport(&h.metrics, ui_render.welcome_message_reserved_rows);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "Run /help for commands\n", .welcome);
    try h.renderTranscriptFrame();
    _ = try flushCountingScrolls(&h);

    // User submits a prompt and receives a reply before the late CPR arrives.
    const prompt = try h.alloc.dupe(u8, "hello before cpr");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = prompt, .images = &.{} });
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "T1-ANSWER-OK\n", .subagent_status);
    try h.renderTranscriptFrame();
    const scrolled = try flushCountingScrolls(&h);

    // Late CPR reports row 6: fx must sit right below SHELL-5 with 0 empty rows.
    try std.testing.expect(h.shell.settleProvisionalLaunchWithRow(&h.metrics, 6));
    try std.testing.expectEqual(@as(u16, 6), h.shell.owned_top_row);
    try h.renderTranscriptFrame();
    const scrolled2 = try flushCountingScrolls(&h);
    try std.testing.expectEqual(@as(u16, 0), scrolled + scrolled2);

    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(h.alloc);
    try h.vt.rowTextTrimmed(5, &row_text);
    try std.testing.expectEqualStrings("SHELL-5", row_text.items);
    row_text.clearRetainingCapacity();
    try h.vt.rowTextTrimmed(6, &row_text);
    try std.testing.expect(std.mem.find(u8, row_text.items, "Run /help for commands") != null);
}

test "closing a full-screen approval while launch is provisional preserves shell lines and normal view" {
    const alloc = std.testing.allocator;
    // Test both n=5 (room below shell) and n=20 (near bottom of 80x24 terminal).
    for ([_]usize{ 5, 20 }) |shell_lines| {
        var h = try Harness.init(alloc, 80, 24, 4);
        defer h.deinit();

        try h.vt.feed("\x1b[1;1H");
        for (1..shell_lines + 1) |i| {
            const line = try alloc.print("SHELL-{d}\r\n", .{i});
            defer alloc.free(line);
            try h.vt.feed(line);
        }

        try h.shell.initProvisionalLaunchViewport(&h.metrics, 2);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "fx v0.0.21 · Run /help for commands\n", .subagent_status);
        const prompt = try alloc.dupe(u8, "edit file");
        _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, alloc, .{ .text = prompt, .images = &.{} });
        try h.renderTranscriptFrame();
        try h.flush();

        // Enter full-screen file approval (alternate screen + mouse tracking).
        const enter_alt = "\x1b[?1049h\x1b[?1000h\x1b[?1006h\x1b[H\x1b[2JDIFF APPROVAL SCREEN";
        try h.vt.feed(enter_alt);
        if (h.shell.shadow_vt) |shadow| try shadow.feed(enter_alt);
        h.shell.screenChanged();

        // Confirm approval: closes inline via `restore_normal_screen` transition
        // while `provisional_launch` is still active (unresolved launch cursor).
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "● Writing an edit for notes.txt\n", .subagent_status);
        h.next_terminal_transition = .{ .restore_normal_screen = .{ .mouse_tracking_active = true } };
        try h.renderTranscriptFrame();
        try h.flush();
        h.shell.screenChanged();

        // Subsequent frame updates with completion + answer (still provisional).
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "● Edited notes.txt +1/-1\n", .subagent_status);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "EDIT-DONE\n", .subagent_status);
        try h.renderTranscriptFrame();
        try h.flush();

        try std.testing.expect(h.vt.saved_normal_screen == null);

        var snap: std.ArrayList(u8) = .empty;
        defer snap.deinit(alloc);
        try h.vt.snapshot(&snap);

        // For n=5, every SHELL-1..5 stays intact above fx on the visible screen.
        if (shell_lines == 5) {
            for (1..6) |i| {
                var row_text: std.ArrayList(u8) = .empty;
                defer row_text.deinit(alloc);
                try h.vt.rowTextTrimmed(@intCast(i), &row_text);
                var want_buf: [16]u8 = undefined;
                const want = try std.mem.print(&want_buf, "SHELL-{d}", .{i});
                try std.testing.expectEqualStrings(want, row_text.items);
            }
        } else {
            // For n=20, SHELL-20 must never be overwritten; every visible shell
            // row above the welcome line must be a SHELL-* line in order.
            const welcome_pos = std.mem.find(u8, snap.items, "Run /help for commands") orelse return error.TestMissingWelcome;
            const shell20_pos = std.mem.find(u8, snap.items, "SHELL-20") orelse return error.TestMissingShell20;
            try std.testing.expect(shell20_pos < welcome_pos);
        }

        // Normal view order preserved: prompt -> Writing -> Edited -> EDIT-DONE.
        const prompt_pos = std.mem.find(u8, snap.items, "edit file") orelse return error.TestMissingPrompt;
        const writing_pos = std.mem.find(u8, snap.items, "Writing an edit for notes.txt") orelse return error.TestMissingWriting;
        const edited_pos = std.mem.find(u8, snap.items, "Edited notes.txt +1/-1") orelse return error.TestMissingEdited;
        const done_pos = std.mem.find(u8, snap.items, "EDIT-DONE") orelse return error.TestMissingDone;
        try std.testing.expect(prompt_pos < writing_pos);
        try std.testing.expect(writing_pos < edited_pos);
        try std.testing.expect(edited_pos < done_pos);
    }
}

test "settled resize reflows recorded entries instead of a poisoned cache" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 48, 16, 4);
    defer h.deinit();
    try h.initStartupViewport(1, 4);

    _ = try h.shell.appendRawTranscriptEntryClassified(
        alloc,
        "committed before resize\n",
        .subagent_status,
    );
    try h.renderTranscriptFrame();
    try h.flush();

    _ = try h.shell.appendRawTranscriptEntryClassified(
        alloc,
        "recorded after poison wraps across the resized viewport\n",
        .subagent_status,
    );
    h.shell.notebook.transcript.clearRetainingCapacity();
    try h.shell.notebook.transcript.appendSlice(alloc, "poisoned resize cache\n");
    h.shell.notebook.transcript_cache_origin_untrimmed = false;

    try h.driveResize(24, 16, 4, true);

    try expectGridContains(&h, "recorded after poison");
    try expectGridNotContains(&h, "poisoned resize cache");
    try std.testing.expect(
        std.mem.find(u8, h.shell.notebook.transcript.items, "recorded after poison") != null,
    );
}

test "live resize keeps pending_settled_width_reflow set" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 4);
    try h.driveResize(60, 24, 4, false);
    try std.testing.expect(h.shell.render_requests.pending_settled_width_reflow);

    try h.driveResize(60, 24, 4, true);
    try std.testing.expect(!h.shell.render_requests.pending_settled_width_reflow);
}

test "no-op resize at settled pass is a noop" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 4);

    const before = h.metrics.debounced_resizes;
    try h.driveResize(80, 24, 4, true);
    try std.testing.expectEqual(before, h.metrics.debounced_resizes);
}

test "resize clips cursor_row into the new content band" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 4);

    h.shell.cursor_row = 18;
    try h.driveResize(60, 12, 4, true);
    try std.testing.expect(h.shell.cursor_row <= h.shell.layout.content_bottom);
}

test "shrink grows the VT grid and matches emitted width" {
    var h = try Harness.init(std.testing.allocator, 120, 30, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 10);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "banner\n", true);
    try h.flush();

    try h.driveResize(80, 24, 4, true);
    try std.testing.expectEqual(@as(u16, 80), h.vt.cols);
    try std.testing.expectEqual(@as(u16, 24), h.vt.rows);
    try std.testing.expectEqual(@as(u16, 80), h.shell.layout.cols);
    try std.testing.expectEqual(@as(u16, 24), h.shell.layout.rows);
}

test "clean footer frame skips repaint when nothing is dirty" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(h.alloc);

    var frame_redraw = true;
    try h.shell.initViewport(&h.metrics, 15);
    try renderTestFooter(&h, &input, &approval, &frame_redraw);

    const bytes_after_first = try h.file.length(io_mod.getIo());
    const updates_after_first = h.metrics.footer_line_updates;

    try renderTestFooter(&h, &input, &approval, &frame_redraw);

    try std.testing.expectEqual(bytes_after_first, try h.file.length(io_mod.getIo()));
    try std.testing.expectEqual(updates_after_first, h.metrics.footer_line_updates);
}

test "a footer frame counts each footer line it writes, and only the lines that changed" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(h.alloc);

    var frame_redraw = true;
    try h.shell.initViewport(&h.metrics, 15);
    try std.testing.expectEqual(@as(usize, 0), h.metrics.footer_line_updates);
    try renderTestFooter(&h, &input, &approval, &frame_redraw);
    try h.flush();
    const after_first = h.metrics.footer_line_updates;
    try std.testing.expect(after_first > 0);

    var before: [24]std.ArrayList(u8) = @splat(.empty);
    defer for (&before) |*row| row.deinit(h.alloc);
    for (&before, 1..) |*row, index| try h.vt.rowText(@intCast(index), row);

    // A typed letter changes the composer's row, and the frame writes only the rows that changed.
    try input.insertionState().insertSlice(h.alloc, "x");
    try renderTestFooter(&h, &input, &approval, &frame_redraw);
    try h.flush();
    var changed: usize = 0;
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(h.alloc);
    for (&before, 1..) |*row, index| {
        after.clearRetainingCapacity();
        try h.vt.rowText(@intCast(index), &after);
        if (!std.mem.eql(u8, row.items, after.items)) changed += 1;
    }
    try std.testing.expect(changed > 0);
    try std.testing.expectEqual(after_first + changed, h.metrics.footer_line_updates);
}

test "clean footer frame does not spam trace on idle ticks" {
    var h = try Harness.init(std.testing.allocator, 80, 24, 4);
    defer h.deinit();

    const root = try io_mod.dirRealpathAlloc(h.alloc, h.tmp.dir, ".");
    defer h.alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(h.alloc, &.{ root, "trace.log" });
    defer h.alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(h.alloc, trace_path, "footer.clean");

    var input = InputRuntime{};
    defer input.deinit(h.alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(h.alloc);

    var frame_redraw = true;
    try h.shell.initViewport(&h.metrics, 15);
    try renderTestFooter(&h, &input, &approval, &frame_redraw);
    try renderTestFooter(&h, &input, &approval, &frame_redraw);
    try renderTestFooter(&h, &input, &approval, &frame_redraw);

    const zio = io_mod.getIo();
    var trace_file = try std.Io.Dir.openFileAbsolute(zio, trace_path, .{});
    defer trace_file.close(zio);
    const trace = try io_mod.readFileToEnd(h.alloc, &trace_file, 4096);
    defer h.alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "footer.clean") == null);
}

test "startup reservation scrolls to fit first paint without wiping pre-fx rows" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.vt.feed("\x1b[1;1H");
    try h.vt.feed("PRE01\n");
    try h.vt.feed("PRE02\n");
    try h.vt.feed("PRE03\n");
    try h.vt.feed("PRE04\n");
    try h.vt.feed("PRE05\n");
    try h.vt.feed("PRE06\n");
    try h.vt.feed("PRE07\n");
    try h.vt.feed("PRE08\n");
    try h.vt.feed("PRE09\n");
    try h.vt.feed("PRE10\n");
    try h.vt.feed("PRE11\n");
    try h.vt.feed("PRE12\n");
    try h.vt.feed("PRE13\n");
    try h.vt.feed("PRE14\n");
    try h.vt.feed("PRE15\n");
    try h.vt.feed("PRE16\n");
    try h.vt.feed("PRE17\n");
    try h.vt.feed("PRE18\n");
    try h.vt.feed("PRE19\n");
    try h.vt.feed("$ fx");

    try h.initStartupViewport(24, 11);
    try std.testing.expectEqual(@as(u16, 10), h.shell.viewport_top_row);
    try h.flush();

    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "FX01\nFX02\nFX03\nFX04\nFX05\nFX06\nFX07\nFX08\nFX09\nFX10\n",
        true,
    );
    try h.renderTranscriptFrameIfDirty();
    try h.flush();

    try expectRowPrefix(&h, 1, "PRE15");
    try expectRowPrefix(&h, 6, "$ fx");
    try expectRowPrefix(&h, 10, "FX01");
    try expectRowPrefix(&h, 19, "FX10");
}

test "post-paint overflow waits for synchronized paint before scrolling" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.initStartupViewport(24, 11);
    try h.flush();

    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "FX01\nFX02\nFX03\nFX04\nFX05\nFX06\nFX07\nFX08\nFX09\nFX10\n",
        true,
    );
    try h.renderTranscriptFrameIfDirty();
    try h.flush();
    try std.testing.expect(h.shell.has_painted_transcript);

    const before_write = try h.file.length(io_mod.getIo());
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "LIVE01\nLIVE02\nLIVE03\nLIVE04\nLIVE05\nLIVE06\nLIVE07\nLIVE08\nLIVE09\nLIVE10\nLIVE11\nLIVE12\nLIVE13\nLIVE14\nLIVE15\n",
        true,
    );
    const after_write = try h.file.length(io_mod.getIo());
    try std.testing.expectEqual(before_write, after_write);

    try h.renderTranscriptFrameIfDirty();
    const after_paint = try h.file.length(io_mod.getIo());
    try std.testing.expect(after_paint > after_write);
}

test "first post-paint overflow releases wrapped launch rows through frame scroll" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.vt.feed("\x1b[1;1H");
    try h.vt.feed("PRE01\n");
    try h.vt.feed("PRE02\n");
    try h.vt.feed("PRE03\n");
    try h.vt.feed("PRE04\n");
    try h.vt.feed("PRE05\n");
    try h.vt.feed("PRE06\n");
    try h.vt.feed("PRE07\n");
    try h.vt.feed("PRE08\n");
    try h.vt.feed("PRE09\n");
    try h.vt.feed("PRE10\n");
    try h.vt.feed("PRE11\n");
    try h.vt.feed("PRE12\n");
    try h.vt.feed("PRE13\n");
    try h.vt.feed("PRE14\n");
    try h.vt.feed("CMD01\n");
    try h.vt.feed("CMD02\n");
    try h.vt.feed("CMD03\n");
    try h.vt.feed("CMD04\n");
    try h.vt.feed("CMD05\n");
    try h.vt.feed("CMD06\n");
    try h.vt.feed("CMD07\n");
    try h.vt.feed("CMD08\n");
    try h.vt.feed("CMD09");

    try h.initStartupViewport(24, 11);
    try h.flush();
    try expectRowPrefix(&h, 9, "CMD09");

    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "FX01\nFX02\nFX03\nFX04\nFX05\nFX06\nFX07\nFX08\nFX09\nFX10\n",
        true,
    );
    try h.renderTranscriptFrameIfDirty();
    try h.flush();
    try std.testing.expect(h.shell.has_painted_transcript);

    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "LIVE01\nLIVE02\nLIVE03\nLIVE04\nLIVE05\nLIVE06\nLIVE07\nLIVE08\n",
        true,
    );
    const before_overflow_frame = try h.file.length(io_mod.getIo());
    try h.renderTranscriptFrameIfDirty();
    try h.flush();

    const emitted = try readEmittedSince(&h, before_overflow_frame);
    defer alloc.free(emitted);
    try std.testing.expect(std.mem.find(u8, emitted, "\x1b[3J") == null);
    try std.testing.expectEqual(h.shell.owned_top_row, h.shell.viewport_top_row);
    try std.testing.expect(h.shell.owned_top_row < 10);
    try expectGridContains(&h, "LIVE08");
}

test "settled resize reserves welcome rows before replaying viewport" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.initStartupViewport(24, 11);
    try std.testing.expectEqual(@as(u16, 10), h.shell.viewport_top_row);
    try h.flush();

    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "FX01\nFX02\nFX03\nFX04\nFX05\nFX06\nFX07\nFX08\nFX09\nFX10\nFX11",
        true,
    );
    try h.renderTranscriptFrameIfDirty();
    try h.flush();

    try expectRowPrefix(&h, 10, "FX01");
    try expectRowPrefix(&h, 20, "FX11");

    try h.driveResize(80, 23, 4, true);

    try std.testing.expectEqual(h.shell.owned_top_row, h.shell.viewport_top_row);
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try std.testing.expectEqual(@as(u16, 11), h.shell.min_visible_viewport_rows);
    try expectRowPrefix(&h, 1, "FX01");
    try expectRowPrefix(&h, 11, "FX11");

    try h.driveResize(80, 22, 4, true);
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try std.testing.expectEqual(@as(u16, 11), h.shell.min_visible_viewport_rows);
}

test "settled resize clears reflowed rows above the launch-owned viewport" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.initStartupViewport(24, 11);
    try h.flush();

    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "FX01\nFX02\nFX03\nFX04\nFX05\nFX06\nFX07\nFX08\nFX09\nFX10\nFX11",
        true,
    );
    try h.renderTranscriptFrameIfDirty();
    try h.flush();

    try h.vt.resize(80, 23);
    try h.vt.feed("\x1b[9;1HPRE-FX-ROW");
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(80, 23, 4), true, null);
    try h.renderTranscriptFrame();
    try h.flush();

    try expectGridNotContains(&h, "PRE-FX-ROW");
    try expectRowPrefix(&h, 1, "FX01");
    try expectRowPrefix(&h, 11, "FX11");
}

test "recovering from collapsed resize scroll-compacts stale viewport rows" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.vt.feed("\x1b[1;1HPRE-FX");
    try h.shell.initViewport(&h.metrics, 5);

    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "FX01\nFX02\nFX03\nFX04\nFX05\nFX06\nFX07\nFX08\nFX09",
        true,
    );
    try h.renderTranscriptFrameIfDirty();
    try h.flush();

    try expectRowPrefix(&h, 1, "PRE-FX");
    try expectRowPrefix(&h, 5, "FX01");

    try h.driveResize(80, 5, 4, true);
    try h.driveResize(80, 24, 4, true);

    try std.testing.expectEqual(@as(u16, 1), h.shell.owned_top_row);
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try expectGridNotContains(&h, "PRE-FX");
    try expectRowPrefix(&h, 1, "FX01");
    try expectRowPrefix(&h, 9, "FX09");
}

test "empty pre-paint defers scrolling until first content frame" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.vt.feed("\x1b[1;1H");
    try h.vt.feed("PRE01\n");
    try h.vt.feed("PRE02\n");
    try h.vt.feed("PRE03\n");
    try h.vt.feed("PRE04\n");
    try h.vt.feed("PRE05\n");
    try h.vt.feed("PRE06\n");
    try h.vt.feed("PRE07\n");
    try h.vt.feed("PRE08\n");
    try h.vt.feed("PRE09\n");
    try h.vt.feed("PRE10\n");
    try h.vt.feed("PRE11\n");
    try h.vt.feed("PRE12\n");
    try h.vt.feed("PRE13\n");
    try h.vt.feed("PRE14\n");
    try h.vt.feed("PRE15\n");
    try h.vt.feed("PRE16\n");
    try h.vt.feed("PRE17\n");
    try h.vt.feed("PRE18\n");
    try h.vt.feed("PRE19\n");
    try h.vt.feed("$ fx");

    try h.shell.initViewport(&h.metrics, 24);
    try h.renderTranscriptFrame();
    try std.testing.expect(!h.shell.has_painted_transcript);

    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "FX01\nFX02\nFX03\nFX04\nFX05\nFX06\nFX07\nFX08\nFX09\nFX10\nFX11\nFX12\n",
        true,
    );
    try std.testing.expectEqual(@as(u16, 20), h.shell.viewport_top_row);

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    const before_frame = try h.file.length(io_mod.getIo());
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const emitted = try readEmittedSince(&h, before_frame);
    defer alloc.free(emitted);
    try std.testing.expect(std.mem.find(u8, emitted, "\x1b[3J") == null);
    try expectRowPrefix(&h, 1, "PRE11");
    try expectRowPrefix(&h, 9, "PRE19");
    try expectRowPrefix(&h, 10, "FX01");
    try expectRowPrefix(&h, 21, "FX12");
}

test "slash picker dismissal releases reserved picker rows" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 20, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "line 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\nline 08\n" ++
            "line 09\nline 10\nline 11\nline 12\nline 13\nline 14\nline 15\n",
        true,
    );

    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const idle_footer_top = h.shell.committed_frame_layout.footer_area.top;

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(h.last_frame.planned_scroll_rows > 0);
    try std.testing.expectEqual(
        h.last_frame.planned_scroll_rows,
        h.last_frame.committed_scroll_rows,
    );
    try std.testing.expectEqual(@as(u16, 9), h.shell.committed_frame_layout.footer_area.top);
    const picker_anchor = h.shell.stableTranscriptProjectionForFlow(
        h.shell.notebook.transcript.items,
    ) orelse return error.TestExpectedStableTranscript;
    try std.testing.expectEqual(
        picker_anchor.visual_offset,
        picker_anchor.history_visual_offset,
    );

    try std.testing.expect(input.deletionState(null).delete(
        alloc,
        .character_left,
    ));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.committed_scroll_rows);
    const dismissed_anchor = h.shell.stableTranscriptProjectionForFlow(
        h.shell.notebook.transcript.items,
    ) orelse return error.TestExpectedStableTranscript;
    try std.testing.expect(
        dismissed_anchor.history_visual_offset >= picker_anchor.history_visual_offset,
    );
    try std.testing.expect(h.shell.committed_frame_layout.footer_area.top < idle_footer_top);
    try std.testing.expectEqual(
        h.shell.last_visible_transcript_last_row + 1,
        h.shell.committed_frame_layout.footer_area.top,
    );

    var tall = try Harness.init(alloc, 100, 32, 4);
    defer tall.deinit();
    try tall.shell.initViewport(&tall.metrics, 1);
    try tall.shell.writeTranscript(
        alloc,
        &tall.metrics,
        "line 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\nline 08\n" ++
            "line 09\nline 10\nline 11\nline 12\nline 13\nline 14\nline 15\n",
        true,
    );
    var tall_input = InputRuntime{};
    defer tall_input.deinit(alloc);
    var tall_approval = approval_prompt.ApprovalPrompt{};
    defer tall_approval.deinit(alloc);

    try renderTestFooter(&tall, &tall_input, &tall_approval, &tall.frame_redraw);
    try tall.flush();
    try tall_input.edit_state.input.appendSlice(alloc, "/");
    tall_input.edit_state.cursor = tall_input.edit_state.input.items.len;
    tall.frame_redraw = true;
    try renderTestFooter(&tall, &tall_input, &tall_approval, &tall.frame_redraw);
    try tall.flush();
    try std.testing.expectEqual(@as(u16, 0), tall.last_frame.committed_scroll_rows);
    try std.testing.expect(tall_input.deletionState(null).delete(
        alloc,
        .character_left,
    ));
    tall.frame_redraw = true;
    try renderTestFooter(&tall, &tall_input, &tall_approval, &tall.frame_redraw);
    try tall.flush();
    try std.testing.expectEqual(@as(u16, 0), tall.last_frame.committed_scroll_rows);
    try expectRowPrefix(&tall, 15, "line 15");
    try std.testing.expectEqual(@as(u16, 16), tall.shell.committed_frame_layout.footer_area.top);
}

fn dumpGridRows(h: *Harness) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    var r: u16 = 1;
    while (r <= h.vt.rows) : (r += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(r, &buf);
        std.debug.print("row {d}: '{s}'\n", .{ r, buf.items });
    }
}

fn expectGridRowCount(h: *Harness, needle: []const u8, expected: usize) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    var count: usize = 0;
    var r: u16 = 1;
    while (r <= h.vt.rows) : (r += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(r, &buf);
        count += @intFromBool(std.mem.find(u8, buf.items, needle) != null);
    }
    if (count == expected) return;
    std.debug.print("expected {d} grid rows containing '{s}', found {d}\n", .{ expected, needle, count });
    try dumpGridRows(h);
    return error.TestUnexpectedGridRowCount;
}

fn expectFooterBottomRow(h: *Harness, bottom_row: u16) !void {
    const bottom = h.shell.committed_frame_layout.footer_area.bottom;
    if (bottom == bottom_row) return;
    std.debug.print("expected footer bottom row {d}, found {d}\n", .{ bottom_row, bottom });
    try dumpGridRows(h);
    return error.TestUnexpectedFooterBottom;
}

test "a footer surface closed after transcript growth leaves the composer on the bottom row" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 20, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "line 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\nline 08\n" ++
            "line 09\nline 10\nline 11\nline 12\nline 13\nline 14\nline 15\n",
        true,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "line 16\nline 17\nline 18\nline 19\nline 20\nline 21\nline 22\nline 23\nline 24\n",
        true,
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const close_offset = try h.file.length(io_mod.getIo());
    try std.testing.expect(input.deletionState(null).delete(alloc, .character_left));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);
    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try expectFooterBottomRow(&h, 20);
    const footer_top = h.shell.committed_frame_layout.footer_area.top;
    try std.testing.expectEqual(h.shell.last_visible_transcript_last_row + 1, footer_top);
    try expectRowPrefix(&h, footer_top - 1, "line 24");
    for ([_][]const u8{ "line 17", "line 18", "line 19", "line 20", "line 21", "line 22", "line 23", "line 24" }) |needle| {
        try expectGridRowCount(&h, needle, 1);
    }
}

test "the frame after a footer closes with a reset appends its rows, and a folded row lands once" {
    // The reset frame paints from the viewport it anchors, so that anchor's
    // invalidation is its own: left pending, the next frame would refuse its
    // append while its plan counts the rows as written.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    for (0..14) |i| {
        var buf: [16]u8 = undefined;
        try h.shell.writeTranscript(alloc, &h.metrics, try std.mem.print(&buf, "row {d:0>2}\n", .{i}), true);
    }
    try fillFrame(&h, &screen, &input, &approval);
    for (0..2 * @as(usize, h.shell.layout.cols)) |_| try input.insertionState().insertSlice(alloc, "k");
    try fillFrame(&h, &screen, &input, &approval);
    const close_offset = try h.file.length(io_mod.getIo());
    input.inputResetState().clearCurrent(alloc);
    try fillFrame(&h, &screen, &input, &approval);
    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);
    if (std.mem.find(u8, close_bytes, "\x1b[3J") == null) return error.TestFooterCloseDidNotReset;
    for (h.shell.render_requests.pendingInvalidations().ranges()) |range| {
        if (range.reason == .viewport_reanchor) return error.TestResetLeftItsReanchorPending;
    }

    try h.shell.writeTranscript(alloc, &h.metrics, "row 14 abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopq\nrow 15\n", true);
    try fillFrame(&h, &screen, &input, &approval);
    if (h.last_frame.document_append_bytes == 0) return error.TestFrameAfterResetDidNotAppend;
    var frames: usize = 0;
    while (!try fillWritten(&h) or h.shell.hasOwedBytes()) : (frames += 1) {
        if (frames >= 60) return error.TestRowsNeverWritten;
        try fillFrame(&h, &screen, &input, &approval);
    }
    try capturePhysicalFrameInto(&h, &screen);
    try expectFillScrollbackIsStore(&h, &screen, &.{});
}

test "a frame that paints a footer-close reset leaves no work for the next frame" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    for (0..14) |i| {
        var buf: [16]u8 = undefined;
        try h.shell.writeTranscript(alloc, &h.metrics, try std.mem.print(&buf, "row {d:0>2}\n", .{i}), true);
    }
    try fillFrame(&h, &screen, &input, &approval);
    for (0..2 * @as(usize, h.shell.layout.cols)) |_| try input.insertionState().insertSlice(alloc, "k");
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(!h.shell.render_requests.hasPending());

    const close_offset = try h.file.length(io_mod.getIo());
    input.inputResetState().clearCurrent(alloc);
    try fillFrame(&h, &screen, &input, &approval);
    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);
    if (std.mem.find(u8, close_bytes, "\x1b[3J") == null) return error.TestFooterCloseDidNotReset;
    try std.testing.expect(!h.shell.terminal_reset_pending);
    // The reset frame painted the viewport it anchored, so another frame
    // would change nothing.
    try std.testing.expect(!h.shell.render_requests.hasPending());
}

test "the MCP status line that names a server needing attention goes from a full screen and leaves the composer on the bottom row" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 20, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "line 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\nline 08\n" ++
        "line 09\nline 10\nline 11\nline 12\nline 13\nline 14\nline 15\nline 16\nline 17\nline 18\nline 19\nline 20\n", true);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectFooterBottomRow(&h, 20);

    // A server that needs a login, then one that keeps failing, then nothing:
    // the hint row says each, and the footer keeps its rows. Before, an
    // activity row above the composer said the servers fx connected, and its
    // removal left the footer two rows up with blank rows under it.
    for ([_][]const u8{ "plain needs login · /mcp", "broken keeps failing · /mcp", "" }) |status| {
        var ctx = defaultFooterContext(&input);
        ctx.transcript_depth = h.shell.transcriptPresentationDepth();
        ctx.mcp_status = status;
        h.frame_redraw = true;
        try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
        try h.flush();
        if (status.len > 0) try expectGridContains(&h, status);
        try expectFooterBottomRow(&h, 20);
        const footer_top = h.shell.committed_frame_layout.footer_area.top;
        try std.testing.expectEqual(h.shell.last_visible_transcript_last_row + 1, footer_top);
        try expectRowPrefix(&h, footer_top - 1, "line 20");
        for ([_][]const u8{ "line 16", "line 17", "line 18", "line 19", "line 20" }) |needle| {
            try expectGridRowCount(&h, needle, 1);
        }
    }
}

/// The presentation states the committed anchor keeps.
fn keptPresentationStates(h: *Harness) usize {
    return switch (h.shell.transcript_commit_state) {
        .stable => |anchor| @as(usize, @intFromBool(anchor.flow_boundaries.replay != null)) +
            @intFromBool(anchor.flow_boundaries.start != null) +
            @intFromBool(anchor.flow_boundaries.end != null),
        .invalid, .recovering => 0,
    };
}

const FooterCloseBytes = struct {
    close: []u8,
    append: []u8,
    states_before_close: usize,
    states_after_close: usize,

    fn deinit(self: FooterCloseBytes, alloc: Allocator) void {
        alloc.free(self.close);
        alloc.free(self.append);
    }
};

/// Grows the transcript under an open slash picker, closes the picker, which
/// resets the terminal, then appends one more line. With `drop_states`, the
/// anchor's presentation states are freed just before the close, as the
/// reset itself used to free them.
fn driveFooterCloseReset(h: *Harness, drop_states: bool) !FooterCloseBytes {
    const alloc = h.alloc;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "line 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\nline 08\n" ++
            "line 09\nline 10\nline 11\nline 12\nline 13\nline 14\nline 15\n",
        true,
    );
    try renderTestFooter(h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "line 16\nline 17\nline 18\nline 19\nline 20\nline 21\nline 22\nline 23\nline 24\n",
        true,
    );
    h.frame_redraw = true;
    try renderTestFooter(h, &input, &approval, &h.frame_redraw);
    try h.flush();

    if (drop_states) switch (h.shell.transcript_commit_state) {
        .stable => |*anchor| anchor.flow_boundaries.deinit(alloc),
        .invalid, .recovering => {},
    };
    const states_before_close = keptPresentationStates(h);
    const close_offset = try h.file.length(io_mod.getIo());
    try std.testing.expect(input.deletionState(null).delete(alloc, .character_left));
    h.frame_redraw = true;
    try renderTestFooter(h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const close = try readEmittedSince(h, close_offset);
    errdefer alloc.free(close);
    const states_after_close = keptPresentationStates(h);

    const append_offset = try h.file.length(io_mod.getIo());
    try h.shell.writeTranscript(alloc, &h.metrics, "line 25\n", true);
    h.frame_redraw = true;
    try renderTestFooter(h, &input, &approval, &h.frame_redraw);
    try h.flush();
    return .{
        .close = close,
        .append = try readEmittedSince(h, append_offset),
        .states_before_close = states_before_close,
        .states_after_close = states_after_close,
    };
}

fn stableCommittedFlow(h: *Harness) ![]const u8 {
    return switch (h.shell.transcript_commit_state) {
        .stable => |anchor| anchor.flow,
        .invalid, .recovering => error.TestTranscriptNotStable,
    };
}

test "a frame that changes only the composer keeps the committed flow without copying it" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 20, 4);
    defer h.deinit();
    h.cached_frame_source = true;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "line 01\nline 02\nline 03\nline 04\nline 05\n", true);
    // The first commit changes the frame cache's key, so the frame after it
    // prepares the source once more.
    for (0..2) |_| {
        h.frame_redraw = true;
        try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
        try h.flush();
    }
    const before_ptr = (try stableCommittedFlow(&h)).ptr;
    const before = try alloc.dupe(u8, try stableCommittedFlow(&h));
    defer alloc.free(before);

    try input.edit_state.input.appendSlice(alloc, "a");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    // A key costs the same whatever the transcript holds: the frame reads
    // the cached flow and the anchor keeps the very bytes it committed.
    const after = try stableCommittedFlow(&h);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expectEqual(before_ptr, after.ptr);
}

test "a footer close reset keeps the presentation states whose bytes are unchanged" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 20, 4);
    defer h.deinit();

    const bytes = try driveFooterCloseReset(&h, false);
    defer bytes.deinit(alloc);
    // The close still resets the terminal (`\x1b[3J`), and the next append
    // still has a state to resume from instead of feeding the whole flow.
    try std.testing.expect(std.mem.find(u8, bytes.close, "\x1b[3J") != null);
    try std.testing.expect(bytes.states_before_close > 0);
    try std.testing.expectEqual(bytes.states_before_close, bytes.states_after_close);
    // The commit after the reset freed the flow the reset set aside.
    try std.testing.expect(h.shell.reset_kept_flow == null);
}

test "a footer close reset paints the same with and without kept presentation states" {
    const alloc = std.testing.allocator;
    var kept = try Harness.init(alloc, 100, 20, 4);
    defer kept.deinit();
    var dropped = try Harness.init(alloc, 100, 20, 4);
    defer dropped.deinit();

    const kept_bytes = try driveFooterCloseReset(&kept, false);
    defer kept_bytes.deinit(alloc);
    const dropped_bytes = try driveFooterCloseReset(&dropped, true);
    defer dropped_bytes.deinit(alloc);

    // The reset on close is the same one, byte for byte, and so is the
    // append after it: a kept state only saves feeding the flow again.
    try std.testing.expect(std.mem.find(u8, kept_bytes.close, "\x1b[3J") != null);
    try std.testing.expectEqualStrings(dropped_bytes.close, kept_bytes.close);
    try std.testing.expectEqualStrings(dropped_bytes.append, kept_bytes.append);
    var kept_row: std.ArrayList(u8) = .empty;
    defer kept_row.deinit(alloc);
    var dropped_row: std.ArrayList(u8) = .empty;
    defer dropped_row.deinit(alloc);
    var row: u16 = 1;
    while (row <= kept.vt.rows) : (row += 1) {
        kept_row.clearRetainingCapacity();
        dropped_row.clearRetainingCapacity();
        try kept.vt.rowText(row, &kept_row);
        try dropped.vt.rowText(row, &dropped_row);
        try std.testing.expectEqualStrings(dropped_row.items, kept_row.items);
    }
    try expectRowPrefix(&kept, kept.shell.committed_frame_layout.footer_area.top - 1, "line 25");
}

test "a footer close reset of a long transcript feeds its replay through the checking grids once" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 20, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    var transcript: std.ArrayList(u8) = .empty;
    defer transcript.deinit(alloc);
    for (0..200) |index| try transcript.print(alloc, "line {d:0>3} \x1b[1mbold\x1b[0m text\n", .{index});
    try h.shell.writeTranscript(alloc, &h.metrics, transcript.items, true);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try h.shell.writeTranscript(alloc, &h.metrics, "line 200 last\n", true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const close_offset = try h.file.length(io_mod.getIo());
    try std.testing.expect(input.deletionState(null).delete(alloc, .character_left));
    h.frame_redraw = true;
    const fed_before = vt_emulator.test_fed_bytes;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    const fed = vt_emulator.test_fed_bytes - fed_before;
    try h.flush();
    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);

    // The close resets the terminal and replays all 201 lines, as before.
    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try std.testing.expect(std.mem.find(u8, close_bytes, "line 000") != null);
    try expectRowPrefix(&h, h.shell.committed_frame_layout.footer_area.top - 1, "line 200 last");
    // Only the replay document itself is fed whole; the grids that check the
    // frame skip the rows it scrolls off a screen with no scrollback.
    if (fed >= 2 * close_bytes.len) {
        std.debug.print("close frame fed {d} bytes for a {d}-byte frame\n", .{ fed, close_bytes.len });
        return error.TestUnexpectedResult;
    }
}

test "a footer close reset of a transcript with background colors leaves the shadow equal to the terminal" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 20, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    var transcript: std.ArrayList(u8) = .empty;
    defer transcript.deinit(alloc);
    // A background that crosses a line end, and one that wraps, so the rows
    // a scroll reveals are erased with a color.
    for (0..120) |index| switch (index % 3) {
        0 => try transcript.print(alloc, "\x1b[48;5;236mline {d:0>3} gray\nstill gray\x1b[0m\n", .{index}),
        1 => try transcript.print(alloc, "\x1b[44m{d:0>3} blue that wraps past the right edge of the screen, blue that wraps past the right edge of the screen\x1b[0m\n", .{index}),
        else => try transcript.print(alloc, "plain {d:0>3}\n", .{index}),
    };
    try h.shell.writeTranscript(alloc, &h.metrics, transcript.items, true);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    // The first frame owes the rows above its view; later frames write them.
    while (h.shell.historyCatchupPending()) try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try h.shell.writeTranscript(alloc, &h.metrics, "\x1b[48;5;236mlast gray\nrow\x1b[0m\n", true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expect(h.shell.shadow_vt.?.sameVisibleState(h.vt));

    const close_offset = try h.file.length(io_mod.getIo());
    try std.testing.expect(input.deletionState(null).delete(alloc, .character_left));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);

    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try std.testing.expect(h.shell.shadow_vt.?.sameVisibleState(h.vt));
}

test "a slash picker replaced by a smaller footer surface writes no scrollback clear" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 20, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "line 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\nline 08\n" ++
            "line 09\nline 10\nline 11\nline 12\nline 13\nline 14\nline 15\nline 16\n" ++
            "line 17\nline 18\nline 19\nline 20\nline 21\nline 22\nline 23\nline 24\n",
        true,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const picker_height = h.shell.committed_frame_layout.footer_area.height();

    const replace_offset = try h.file.length(io_mod.getIo());
    try std.testing.expect(try approval.syncRequest(alloc, .{
        .label = "shell.run printf approval-replaces-picker",
        .command = "printf approval-replaces-picker",
    }));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(h.shell.committed_frame_layout.footer_area.height() < picker_height);
    const replace_bytes = try readEmittedSince(&h, replace_offset);
    defer alloc.free(replace_bytes);
    try std.testing.expect(std.mem.find(u8, replace_bytes, "\x1b[3J") == null);
}

test "a reprint skipped for an opening surface is paid by the first plain composer frame" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 20, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "line 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\nline 08\n" ++
            "line 09\nline 10\nline 11\nline 12\nline 13\nline 14\nline 15\nline 16\n" ++
            "line 17\nline 18\nline 19\nline 20\nline 21\nline 22\nline 23\nline 24\n",
        true,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(input.deletionState(null).delete(alloc, .character_left));
    const opening_offset = try h.file.length(io_mod.getIo());
    h.footer_surface_opening = true;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const opening_bytes = try readEmittedSince(&h, opening_offset);
    defer alloc.free(opening_bytes);
    try std.testing.expect(std.mem.find(u8, opening_bytes, "\x1b[3J") == null);

    const settled_offset = try h.file.length(io_mod.getIo());
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const settled_bytes = try readEmittedSince(&h, settled_offset);
    defer alloc.free(settled_bytes);
    try std.testing.expect(std.mem.find(u8, settled_bytes, "\x1b[3J") != null);
    try expectFooterBottomRow(&h, 20);
}

test "slash picker dismissal resolves transcript extent before layout convergence" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 124, 75, 3);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    var transcript: std.ArrayList(u8) = .empty;
    defer transcript.deinit(alloc);
    for (0..82) |line_number| {
        var line_buf: [128]u8 = undefined;
        const line = try std.mem.print(
            &line_buf,
            "ATOMIC_RENDER_LINE_{d:0>3} carries deterministic resumed transcript geometry.",
            .{line_number},
        );
        try transcript.appendSlice(alloc, line);
        if (line_number + 1 < 82) try transcript.append(alloc, '\n');
    }

    try h.shell.initViewport(&h.metrics, 1);
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, alloc, .{
        .text = try alloc.dupe(u8, "Create the deterministic long transcript."),
        .images = &.{},
    });
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, transcript.items);
    h.shell.notebook.transcript_release = h.shell.notebook.transcript_release.with_assistant_tail_writable(false);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(@as(u16, 71), h.shell.last_visible_transcript_last_row);

    try input.textReplacementState().replace(alloc, "/");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(@as(u16, 62), h.shell.last_visible_transcript_last_row);
    try std.testing.expectEqual(@as(u16, 64), try findRowContaining(&h, "┃ /"));

    const close_offset = try h.file.length(io_mod.getIo());
    input.picker.dismissInlinePicker(&input.edit_state, .slash);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);
    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 71), h.shell.last_visible_transcript_last_row);
    try std.testing.expectEqual(@as(u16, 73), try findRowContaining(&h, "┃ /"));
    try std.testing.expectEqual(@as(u16, 73), h.shell.committed_frame_layout.footer_area.top);
    try expectFooterBottomRow(&h, 75);
    try std.testing.expectEqual(
        @as(usize, 1),
        try countGridOccurrences(&h, "ATOMIC_RENDER_LINE_080"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        try countGridOccurrences(&h, "ATOMIC_RENDER_LINE_081"),
    );

    // Esc hides the list only until the next edit, so typing shows it again.
    try input.insertionState().insertSlice(alloc, "x");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expectEqual(@as(u16, 62), h.shell.last_visible_transcript_last_row);
    try std.testing.expectEqual(@as(u16, 64), try findRowContaining(&h, "┃ /x"));
    try std.testing.expectEqual(@as(u16, 64), h.shell.committed_frame_layout.footer_area.top);
    try expectFooterBottomRow(&h, 75);
    try std.testing.expectEqual(
        @as(usize, 1),
        try countGridOccurrences(&h, "ATOMIC_RENDER_LINE_080"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        try countGridOccurrences(&h, "ATOMIC_RENDER_LINE_081"),
    );
}

test "slash picker dismissal after resize restores the short transcript boundary" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 72, 16, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "recording path wraps at the resized terminal width\n" ++
            "visible terminal content\n" ++
            "including typed prompt text\n" ++
            "is recorded\n",
        true,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try h.driveResize(60, 12, 4, true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const resized_footer_top = h.shell.committed_frame_layout.footer_area.top;
    const resized_transcript_last_row = h.shell.last_visible_transcript_last_row;

    try input.textReplacementState().replace(alloc, "/mod");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expect(h.shell.extra_input_rows > 0);

    input.picker.dismissInlinePicker(&input.edit_state, .slash);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.committed_scroll_rows);
    try std.testing.expectEqual(
        resized_transcript_last_row,
        h.shell.last_visible_transcript_last_row,
    );
    try std.testing.expectEqual(
        resized_footer_top,
        h.shell.committed_frame_layout.footer_area.top,
    );
}

test "footer reservation release and cleanup invalidation keep the held transcript projection aligned" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 20, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "line 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\nline 08\n",
        true,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try input.textReplacementState().replace(alloc, "/");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try h.shell.writeNotice(
        alloc,
        &h.metrics,
        .{
            .topic = "statusline",
            .tone = .information,
            .body = "Status line: on",
        },
        true,
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    input.picker.dismissInlinePicker(&input.edit_state, .slash);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    h.shell.render_requests.requestInvalidation(.{
        .reason = .external_clear,
        .top = h.shell.committed_frame_layout.footer_area.top,
        .bottom = h.shell.layout.rows,
    });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const released_footer_top = h.shell.committed_frame_layout.footer_area.top;

    try input.insertionState().insertSlice(alloc, "x");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expectEqual(h.shell.committed_frame_layout.footer_area.top, released_footer_top);
}

test "compact picker dismissal preserves committed history floor" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 12, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "startup 01\nstartup 02\nstartup 03\nstartup 04\n" ++
            "startup 05\nstartup 06\nstartup 07\n",
        true,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try input.textReplacementState().replace(alloc, "/status");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const picker_anchor = h.shell.stableTranscriptProjectionForFlow(
        h.shell.notebook.transcript.items,
    ) orelse return error.TestExpectedStableTranscript;
    try std.testing.expectEqual(
        picker_anchor.visual_offset,
        picker_anchor.history_visual_offset,
    );

    try h.shell.writeNotice(
        alloc,
        &h.metrics,
        .{
            .topic = "status",
            .tone = .information,
            .body = "model=test-model\n" ++
                "auth=AI_GATEWAY_API_KEY\n" ++
                "auth_refreshable=false\n" ++
                "permission_mode=auto\n" ++
                "workspace=/tmp/fx\n" ++
                "history_turns=0\n" ++
                "session_permission_grants=0\n" ++
                "agent_step_limit=0",
        },
        true,
    );
    input.inputResetState().clearCurrent(alloc);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(h.last_frame.planned_scroll_rows > 0);
    try std.testing.expectEqual(
        h.last_frame.planned_scroll_rows,
        h.last_frame.committed_scroll_rows,
    );
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expect(h.last_frame.document_append_bytes > 0);
    try std.testing.expectEqual(
        @as(?u16, h.last_frame.planned_scroll_rows),
        h.last_frame.document_append_clear_rows,
    );
    const dismissed_anchor = h.shell.stableTranscriptProjectionForFlow(
        h.shell.notebook.transcript.items,
    ) orelse return error.TestExpectedStableTranscript;
    try std.testing.expect(
        dismissed_anchor.history_visual_offset >= picker_anchor.history_visual_offset,
    );
}

test "short notice after picker selection keeps footer compact" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 125, 37, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    var transcript: std.ArrayList(u8) = .empty;
    defer transcript.deinit(alloc);
    for (1..71) |line_number| {
        var line_buf: [24]u8 = undefined;
        const line = try std.mem.print(&line_buf, "history line {d}\n", .{line_number});
        try transcript.appendSlice(alloc, line);
    }

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, transcript.items, true);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const idle_footer_top = h.shell.committed_frame_layout.footer_area.top;

    try input.textReplacementState().replace(alloc, "/");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expect(h.shell.committed_frame_layout.footer_area.top < idle_footer_top);

    const notice = "Switched to openai/gpt-5 (fast)";
    try h.shell.writeNotice(
        alloc,
        &h.metrics,
        .{
            .topic = "model",
            .tone = .information,
            .body = notice,
        },
        true,
    );
    const close_offset = try h.file.length(io_mod.getIo());
    input.inputResetState().clearCurrent(alloc);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);
    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try expectFooterBottomRow(&h, 37);
    try std.testing.expectEqual(
        h.shell.last_visible_transcript_last_row + 2,
        h.shell.committed_frame_layout.footer_area.top,
    );
    try std.testing.expectEqual(@as(usize, 1), try countGridOccurrences(&h, notice));
}

test "long transcript picker filtering keeps footer anchored and close releases reservation" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "line 01\nline 02\nline 03\nline 04\nline 05\nline 06\nline 07\nline 08\n" ++
            "line 09\nline 10\nline 11\nline 12\nline 13\nline 14\nline 15\nline 16\n" ++
            "line 17\nline 18\nline 19\nline 20\nline 21\nline 22\nline 23\nline 24\n" ++
            "line 25\nline 26\nline 27\nline 28\nline 29\nline 30\nline 31\nline 32\n",
        true,
    );

    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const idle_footer_top = h.shell.committed_frame_layout.footer_area.top;
    try std.testing.expectEqual(h.shell.layout.rows, h.shell.committed_frame_layout.footer_area.bottom);

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const open_footer_top = h.shell.committed_frame_layout.footer_area.top;
    try std.testing.expect(open_footer_top < idle_footer_top);

    input.inputResetState().clearCurrent(alloc);
    try input.edit_state.input.appendSlice(alloc, "/fe");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(open_footer_top, h.shell.committed_frame_layout.footer_area.top);

    input.inputResetState().clearCurrent(alloc);
    const close_offset = try h.file.length(io_mod.getIo());
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "┃ /login\n\n",
        true,
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);
    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try expectFooterBottomRow(&h, 24);
    try std.testing.expectEqual(
        h.shell.last_visible_transcript_last_row + 2,
        h.shell.committed_frame_layout.footer_area.top,
    );
    try expectGridRowCount(&h, "┃ /login", 1);

    h.shell.terminal_reset_pending = true;
    try h.shell.writeNotice(
        alloc,
        &h.metrics,
        .{
            .topic = "auth",
            .tone = .information,
            .body = "Starting Vercel sign-in",
        },
        true,
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectGridContains(&h, "Starting Vercel sign-in");
}

test "picker growth advances history while shrink and dismissal do not" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 125, 37, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    var transcript: std.ArrayList(u8) = .empty;
    defer transcript.deinit(alloc);
    for (1..71) |line_number| {
        var line_buf: [16]u8 = undefined;
        const line = try std.mem.print(&line_buf, "{d}.\n", .{line_number});
        try transcript.appendSlice(alloc, line);
    }

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, transcript.items, true);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const idle_footer_top = h.shell.committed_frame_layout.footer_area.top;

    try input.textReplacementState().replace(alloc, "/");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const slash_footer_top = h.shell.committed_frame_layout.footer_area.top;
    try std.testing.expect(slash_footer_top < idle_footer_top);
    try std.testing.expect(h.last_frame.planned_scroll_rows > 0);
    try std.testing.expectEqual(
        h.last_frame.planned_scroll_rows,
        h.last_frame.committed_scroll_rows,
    );
    const slash_anchor = h.shell.stableTranscriptProjectionForFlow(
        h.shell.notebook.transcript.items,
    ) orelse return error.TestExpectedStableTranscript;
    try std.testing.expectEqual(
        slash_anchor.visual_offset,
        slash_anchor.history_visual_offset,
    );

    try input.textReplacementState().replace(alloc, "/model ");
    var model_ctx = defaultFooterContext(&input);
    model_ctx.model_query_active = true;
    model_ctx.model_completions_failed = true;
    model_ctx.model_completion_anchor = "/model ".len;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, model_ctx);
    try h.flush();

    try std.testing.expectEqual(
        slash_footer_top,
        h.shell.committed_frame_layout.footer_area.top,
    );
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);

    const dismiss_offset = try h.file.length(io_mod.getIo());
    input.picker.dismissInlinePicker(&input.edit_state, .model);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    const dismiss_bytes = try readEmittedSince(&h, dismiss_offset);
    defer alloc.free(dismiss_bytes);
    try std.testing.expect(std.mem.find(u8, dismiss_bytes, "\x1b[3J") != null);
    try expectFooterBottomRow(&h, 37);
    try std.testing.expectEqual(
        h.shell.last_visible_transcript_last_row + 1,
        h.shell.committed_frame_layout.footer_area.top,
    );
    try expectGridRowCount(&h, "70.", 1);
}

test "slash main page renders title categories selection and a more row" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 15);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    {
        var row_buf: std.ArrayList(u8) = .empty;
        defer row_buf.deinit(h.alloc);
        var r: u16 = 1;
        while (r <= h.vt.rows) : (r += 1) {
            row_buf.clearRetainingCapacity();
            try h.vt.rowTextTrimmed(r, &row_buf);
            try std.testing.expect(std.mem.find(u8, row_buf.items, "Commands ") == null);
        }
    }
    try expectGridContains(&h, "Commands");
    try expectGridNotContains(&h, "type to filter");
    try expectGridContains(&h, "↓ 40 more");
    try expectGridContains(&h, "/help");
    try expectGridContains(&h, "General");
    try expectGridContains(&h, "↑↓ navigate     enter use     esc close");

    input.picker.draft.slash_completion_index = 6;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectGridContains(&h, "↓ 38 more");

    input.inputResetState().clearCurrent(alloc);
    try input.edit_state.input.appendSlice(alloc, "/permissions ");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridContains(&h, "ask");
    try expectGridContains(&h, "test-model");
    try expectGridNotContains(&h, "↓ 3");
    try expectGridNotContains(&h, "↑↓ navigate");
}

test "slash main page keeps categories and ellipsizes descriptions when narrow" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 42, 18, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "/mo");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 12);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridContains(&h, "Commands");
    try expectGridContains(&h, "/model");
    try expectGridContains(&h, "…");
    try expectGridContains(&h, "Model");
}

test "footer renders slash completions while stream is active" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "/mo");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    var frame_redraw = true;
    var ctx = defaultFooterContext(&input);
    ctx.stream = .{ .active = true, .command_count = 1, .last_activity_kind = .command };

    try h.shell.initViewport(&h.metrics, 15);
    try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
    try h.flush();

    try expectGridContains(&h, "/mo");
    try expectGridContains(&h, "/model");
}

test "footer renders model picker while stream is active" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "/model g");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    var frame_redraw = true;
    var ctx = defaultFooterContext(&input);
    ctx.stream = .{ .active = true, .command_count = 1, .last_activity_kind = .command };
    ctx.model_query_active = true;
    ctx.model_completions = &.{"gpt-test-model"};
    ctx.model_completion_anchor = "/model ".len;

    try h.shell.initViewport(&h.metrics, 15);
    try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
    try h.flush();

    try expectGridContains(&h, "/model g");
    try expectGridContains(&h, "gpt-test-model");
}

test "footer suppresses slash skill rows for streaming model-shaped input" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    const skills = [_]skill_runtime.Skill{.{
        .name = "model-helper",
        .description = "model helper",
        .path = "/tmp/model-helper/SKILL.md",
        .source = .global_fx,
    }};

    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "/model ");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    var frame_redraw = true;
    var ctx = defaultFooterContext(&input);
    ctx.stream = .{ .active = true, .command_count = 1, .last_activity_kind = .command };
    ctx.model_query_active = true;
    ctx.skills_menu = .{ .items = &skills };

    try h.shell.initViewport(&h.metrics, 15);
    try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
    try h.flush();

    try expectGridContains(&h, "/model");
    try expectGridNotContains(&h, "model-helper");
}

test "footer renders file picker while stream is active" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "@sr");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    var frame_redraw = true;
    var ctx = defaultFooterContext(&input);
    ctx.stream = .{ .active = true, .command_count = 1, .last_activity_kind = .command };
    ctx.file_query_active = true;
    ctx.file_completions = &.{.{ .path = "src/main.zig", .kind = .file, .matched_spans = &.{} }};
    ctx.file_completion_anchor = 0;

    try h.shell.initViewport(&h.metrics, 15);
    try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
    try h.flush();

    try expectGridContains(&h, "@sr");
    try expectGridContains(&h, "src/main.zig");
}

test "file picker shifts all results left only as far as the widest visible path needs" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    const prefix = "Can we update the comment in ";
    try input.edit_state.input.appendSlice(alloc, prefix ++ "@sources");
    input.edit_state.cursor = input.edit_state.input.items.len;
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    const folder = "packages/界/Cafe\u{0301}/sources";
    const folder_cols = 25;
    var ctx = defaultFooterContext(&input);
    ctx.file_query_active = true;
    ctx.file_completion_anchor = prefix.len;
    ctx.file_completions = &.{
        .{ .path = "sources.js", .kind = .file, .matched_spans = &.{} },
        .{ .path = folder, .kind = .directory, .matched_spans = &.{} },
    };
    try h.shell.initViewport(&h.metrics, 15);
    for ([_]u16{ 44, 56, 55, 120, 44 }) |cols| {
        try h.driveResize(cols, 24, 4, true);
        var frame_redraw = true;
        try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
        try h.flush();
        try expectGridContains(&h, prefix ++ "@sources");
        const indent = @min(2 + prefix.len, cols - folder_cols);
        for ([_][]const u8{ folder ++ "/", "sources.js" }) |path| {
            const row = try findRowContaining(&h, path);
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(alloc);
            try h.vt.rowTextTrimmed(row, &text);
            try std.testing.expectEqual(indent, std.mem.find(u8, text.items, path).?);
        }
    }
}

fn expectFilePickerTextAt(h: *Harness, text: []const u8, column_index: usize) !void {
    const row = try findRowContaining(h, text);
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(h.alloc);
    try h.vt.rowTextTrimmed(row, &row_text);
    try std.testing.expectEqual(column_index, std.mem.find(u8, row_text.items, text).?);
}

test "file picker moves its status row and results left together so the status is not cut off" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    const prefix = "Can we update the comment in ";
    try input.edit_state.input.appendSlice(alloc, prefix ++ "@sources");
    input.edit_state.cursor = input.edit_state.input.items.len;
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    const status = "Selection unavailable. navigate to choose; tab to retry.";
    var ctx = defaultFooterContext(&input);
    ctx.file_query_active = true;
    ctx.file_completion_anchor = prefix.len;
    ctx.file_completion_status = status;
    ctx.file_completions = &.{.{ .path = "sources.js", .kind = .file, .matched_spans = &.{} }};
    try h.shell.initViewport(&h.metrics, 15);
    for ([_]u16{ 80, 70, 120, 87, 86 }) |cols| {
        try h.driveResize(cols, 24, 4, true);
        var frame_redraw = true;
        try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
        try h.flush();
        try expectGridContains(&h, prefix ++ "@sources");
        const indent = @min(2 + prefix.len, cols - status.len);
        try expectFilePickerTextAt(&h, status, indent);
        try expectFilePickerTextAt(&h, "sources.js", indent);
    }
}

test "file picker with room for one row hides its status and keeps results under @" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 6, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    const prefix = "Can we update the comment in ";
    try input.edit_state.input.appendSlice(alloc, prefix ++ "@sources");
    input.edit_state.cursor = input.edit_state.input.items.len;
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    const status = "Selection unavailable. navigate to choose; tab to retry.";
    var ctx = defaultFooterContext(&input);
    ctx.file_query_active = true;
    ctx.file_completion_anchor = prefix.len;
    ctx.file_completion_status = status;
    ctx.file_completions = &.{.{ .path = "sources.js", .kind = .file, .matched_spans = &.{} }};
    try h.shell.initViewport(&h.metrics, 1);
    const anchored = 2 + prefix.len;
    // Six rows leave one picker row, so the status is hidden; seven rows
    // leave two, so the status shows and moves the results left with it.
    for ([_]struct { cols: u16, rows: u16 }{
        .{ .cols = 80, .rows = 6 },
        .{ .cols = 44, .rows = 6 },
        .{ .cols = 80, .rows = 7 },
        .{ .cols = 120, .rows = 6 },
    }) |size| {
        try h.driveResize(size.cols, size.rows, 4, true);
        var frame_redraw = true;
        try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
        try h.flush();
        try expectGridContains(&h, prefix ++ "@sources");
        if (size.rows == 6) {
            try expectGridNotContains(&h, status);
            try expectFilePickerTextAt(&h, "sources.js", anchored);
        } else {
            const indent = size.cols - status.len;
            try expectFilePickerTextAt(&h, status, indent);
            try expectFilePickerTextAt(&h, "sources.js", indent);
        }
    }
}

test "file picker status rows without results move left instead of being cut off" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 44, 24, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    const prefix = "Can we update the comment in ";
    try input.edit_state.input.appendSlice(alloc, prefix ++ "@sources");
    input.edit_state.cursor = input.edit_state.input.items.len;
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 15);

    const Case = struct { loading: bool = false, failed: bool = false, status: ?[]const u8 = null, text: []const u8 };
    const cases = [_]Case{
        .{ .loading = true, .text = "Indexing files..." },
        .{ .failed = true, .text = "Unable to index files" },
        .{ .text = "No matching files" },
        .{ .failed = true, .status = "file index unavailable: retry with tab", .text = "file index unavailable: retry with tab" },
    };
    for (cases) |case| {
        var ctx = defaultFooterContext(&input);
        ctx.file_query_active = true;
        ctx.file_completion_anchor = prefix.len;
        ctx.file_completions_loading = case.loading;
        ctx.file_completions_failed = case.failed;
        ctx.file_completion_status = case.status;
        for ([_]u16{ 44, 120, 44 }) |cols| {
            try h.driveResize(cols, 24, 4, true);
            var frame_redraw = true;
            try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
            try h.flush();
            try expectGridContains(&h, prefix ++ "@sources");
            try expectFilePickerTextAt(&h, case.text, @min(2 + prefix.len, cols - case.text.len));
        }
    }
}

test "file picker start column follows the widest path in the scrolled window" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 24, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    const prefix = "Can we update the comment in ";
    try input.edit_state.input.appendSlice(alloc, prefix ++ "@s");
    input.edit_state.cursor = input.edit_state.input.items.len;
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    const long_path = "packages/sources/deeply/nested/index.js";
    const short_paths = [_][]const u8{ "s0.js", "s1.js", "s2.js", "s3.js", "s4.js", "s5.js", "s6.js", "s7.js", "s8.js", "s9.js", "s10.js" };
    const file_index = @import("../core/workspace/file_index.zig");
    var items: [short_paths.len + 1]file_index.SearchResult = undefined;
    for (short_paths, 0..) |path, i| items[i] = .{ .path = path, .kind = .file, .matched_spans = &.{} };
    items[short_paths.len] = .{ .path = long_path, .kind = .file, .matched_spans = &.{} };

    var ctx = defaultFooterContext(&input);
    ctx.file_query_active = true;
    ctx.file_completion_anchor = prefix.len;
    ctx.file_completions = &items;
    try h.shell.initViewport(&h.metrics, 15);
    try h.driveResize(60, 24, 4, true);

    const anchored = 2 + prefix.len;
    const shifted = 60 - long_path.len;
    for ([_]struct { selected: usize, window_start: usize, indent: usize }{
        .{ .selected = 0, .window_start = 0, .indent = anchored },
        .{ .selected = items.len - 1, .window_start = 0, .indent = shifted },
        .{ .selected = 0, .window_start = items.len - 1, .indent = anchored },
    }) |step| {
        ctx.file_completion_index = step.selected;
        ctx.file_completion_window_start = step.window_start;
        var frame_redraw = true;
        try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
        try h.flush();
        if (step.indent == shifted) {
            try expectFilePickerTextAt(&h, "s10.js", shifted);
            try expectFilePickerTextAt(&h, long_path, shifted);
        } else {
            try expectFilePickerTextAt(&h, "s0.js", anchored);
            try expectGridNotContains(&h, long_path);
        }
    }
}

test "typed file picker survives one hundred tiny and wide resize oscillations with selection intact" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "@tail");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    const file_index = @import("../core/workspace/file_index.zig");
    const combining_path = "docs/Cafe\u{0301}-tail.txt";
    const combining_start = std.mem.find(u8, combining_path, "e").?;
    const combining_spans = [_]file_index.MatchSpan{.{
        .byte_start = @intCast(combining_start),
        .byte_end = @intCast(combining_start + "e\u{0301}".len),
    }};
    const completions = [_]file_index.SearchResult{
        .{ .path = "first/very-long-shared-prefix-tail-alpha.zig", .kind = .file, .matched_spans = &.{} },
        .{ .path = combining_path, .kind = .file, .matched_spans = &combining_spans },
        .{ .path = "emoji/界-tail-wide.txt", .kind = .file, .matched_spans = &.{} },
        .{ .path = "deep/尾-tail-dir", .kind = .directory, .matched_spans = &.{} },
    };

    var frame_redraw = true;
    var ctx = defaultFooterContext(&input);
    ctx.file_query_active = true;
    ctx.file_completions = &completions;
    ctx.file_completion_index = completions.len - 1;
    ctx.file_completion_window_start = completions.len - 1;
    ctx.file_completion_anchor = 0;

    try h.shell.initViewport(&h.metrics, 15);
    for (0..100) |cycle| {
        const dims: struct { cols: u16, rows: u16 } = switch (cycle % 3) {
            0 => .{ .cols = 20, .rows = 8 },
            1 => .{ .cols = 42, .rows = 14 },
            else => .{ .cols = 160, .rows = 60 },
        };
        try h.driveResize(dims.cols, dims.rows, 4, true);
        frame_redraw = true;
        try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
        try h.flush();
        try expectGridContains(&h, "@tail");
        try expectGridContains(&h, "tail");
    }

    try h.driveResize(160, 60, 4, true);
    frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &frame_redraw, ctx);
    try h.flush();
    try expectGridContains(&h, "deep/尾-tail-dir/");
    try std.testing.expectEqual(@as(usize, 3), ctx.file_completion_index);
    try std.testing.expectEqual(@as(usize, 3), ctx.file_completion_window_start);
}

test "approval footer growth preserves raw status row over stale footer frame" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 30, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    var frame_redraw = true;

    try h.shell.initViewport(&h.metrics, 15);

    try renderTestFooter(&h, &input, &approval, &frame_redraw);
    try h.flush();

    const status_row = h.shell.cursor_row;
    try std.testing.expectEqual(status_row, h.shell.footer_viewport.geometry.top);

    const status_line = "\xe2\x96\xb8 Loading skill next-best-practices";
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, status_line ++ "\n", .unknown_raw);
    _ = try approval.syncRequest(alloc, .{ .label = "skill next-best-practices" });

    // Footer growth follows transcript paint; its stale clear must preserve the status row.
    try renderTestFooter(&h, &input, &approval, &frame_redraw);
    try h.flush();

    try expectGridContains(&h, "Would you like to run this skill?");
    try expectGridContains(&h, "Reason:");
    try expectGridContains(&h, "1. Yes");
    try expectGridContains(&h, "2. Yes, and don't ask again");
    try expectGridContains(&h, "3. No");
    try expectGridContains(&h, status_line);
}

const approval_scrollback_transcript =
    "APPROVAL_SCROLLBACK_01\nAPPROVAL_SCROLLBACK_02\nAPPROVAL_SCROLLBACK_03\n" ++
    "APPROVAL_SCROLLBACK_04\nAPPROVAL_SCROLLBACK_05\nAPPROVAL_SCROLLBACK_06\n" ++
    "APPROVAL_SCROLLBACK_07\nAPPROVAL_SCROLLBACK_08\nAPPROVAL_SCROLLBACK_09\n" ++
    "APPROVAL_SCROLLBACK_10\nAPPROVAL_SCROLLBACK_11\nAPPROVAL_SCROLLBACK_12\n" ++
    "APPROVAL_SCROLLBACK_13\nAPPROVAL_SCROLLBACK_14\nAPPROVAL_SCROLLBACK_15\n" ++
    "APPROVAL_SCROLLBACK_16\nAPPROVAL_SCROLLBACK_17\nAPPROVAL_SCROLLBACK_18\n" ++
    "APPROVAL_SCROLLBACK_19\nAPPROVAL_SCROLLBACK_20\nAPPROVAL_SCROLLBACK_21\n" ++
    "APPROVAL_SCROLLBACK_22\nAPPROVAL_SCROLLBACK_23\nAPPROVAL_SCROLLBACK_24\n" ++
    "APPROVAL_SCROLLBACK_25\nAPPROVAL_SCROLLBACK_26\nAPPROVAL_SCROLLBACK_27\n" ++
    "APPROVAL_SCROLLBACK_28\nAPPROVAL_SCROLLBACK_29\nAPPROVAL_SCROLLBACK_30\n" ++
    "APPROVAL_SCROLLBACK_31\nAPPROVAL_SCROLLBACK_32\nAPPROVAL_SCROLLBACK_33\n" ++
    "APPROVAL_SCROLLBACK_34\nAPPROVAL_SCROLLBACK_35\nAPPROVAL_SCROLLBACK_36\n" ++
    "APPROVAL_SCROLLBACK_37\nAPPROVAL_SCROLLBACK_38\nAPPROVAL_SCROLLBACK_39\n" ++
    "APPROVAL_SCROLLBACK_40\n";

test "compact command completion keeps restored history footer stable" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 173, 39, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("history\n", 30), .unknown_raw);
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "command" };
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"sleep 5\"}",
    } });
    // Core names the call right after it starts; until then it has no row.
    _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = "● Running sleep 5" } });
    try std.testing.expect(try approval.syncRequest(alloc, .{
        .label = "shell.run sleep 5",
        .command = "sleep 5",
    }));

    var ctx = defaultFooterContext(&input);
    ctx.stream.active = true;
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    // The first frame owes the rows above its view; later frames write them.
    while (h.shell.historyCatchupPending()) try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    approval.clear(alloc);
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const running_row = try findRowContaining(&h, "Running sleep 5");
    const running_thinking_row = try findRowContaining(&h, "Working");
    const running_footer_row = try findFirstDividerRowAfter(&h, running_thinking_row);
    try std.testing.expect(h.shell.transcriptCommitDiagnostic().visual_offset > 0);
    try expectExactlyOneBlankRowBetween(&h, running_row, running_thinking_row);
    try expectExactlyOneBlankRowBetween(&h, running_thinking_row, running_footer_row);

    _ = try h.shell.applyToolLifecyclePreservingNormalBufferAnchor(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran sleep 5" },
        .result = "",
    } });
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();

    const completed_row = try findRowContaining(&h, "Ran sleep 5");
    const completed_thinking_row = try findRowContaining(&h, "Working");
    const completed_footer_row = try findFirstDividerRowAfter(&h, completed_thinking_row);
    try std.testing.expectEqual(running_row, completed_row);
    try std.testing.expectEqual(running_thinking_row, completed_thinking_row);
    try std.testing.expectEqual(running_footer_row, completed_footer_row);
    try expectExactlyOneBlankRowBetween(&h, completed_row, completed_thinking_row);
    try expectExactlyOneBlankRowBetween(&h, completed_thinking_row, completed_footer_row);
}

test "inline approval footer reflow replays displaced transcript history" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 36, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, approval_scrollback_transcript, .unknown_raw);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const transcript_before = try alloc.dupe(u8, h.shell.notebook.transcript.items);
    defer alloc.free(transcript_before);
    const idle_footer_top = h.shell.committed_frame_layout.footer_area.top;
    const idle_footer_extra = h.shell.extra_input_rows;
    const idle_footer_base_rows = h.shell.footer_reserved_base_rows;

    try std.testing.expect(try approval.syncRequest(alloc, .{
        .label = "shell.run printf approval-scrollback",
        .command = "printf approval-scrollback",
    }));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(h.shell.committed_frame_layout.footer_area.top < idle_footer_top);
    try std.testing.expect(
        h.shell.extra_input_rows != idle_footer_extra or
            h.shell.footer_reserved_base_rows != idle_footer_base_rows,
    );
    try expectGridContains(&h, "Would you like to run the following command?");
    try std.testing.expectEqualStrings(transcript_before, h.shell.notebook.transcript.items);
    const footer_history_rows = h.last_frame.planned_scroll_rows;
    try std.testing.expect(footer_history_rows > 0);
    try std.testing.expectEqual(footer_history_rows, h.last_frame.committed_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expect(h.last_frame.document_append_bytes > 0);
    try std.testing.expectEqual(
        @as(?u16, footer_history_rows),
        h.last_frame.document_append_clear_rows,
    );

    const close_offset = try h.file.length(io_mod.getIo());
    approval.clear(alloc);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);
    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try std.testing.expectEqualStrings(transcript_before, h.shell.notebook.transcript.items);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try expectFooterBottomRow(&h, 36);
    try std.testing.expectEqual(
        h.shell.last_visible_transcript_last_row + 1,
        h.shell.committed_frame_layout.footer_area.top,
    );
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expectEqual(
        render_engine.terminal_diff.ShadowCommitState.committed,
        h.last_frame.shadow_state,
    );
    try std.testing.expectEqual(idle_footer_extra, h.shell.extra_input_rows);
    try std.testing.expectEqual(idle_footer_base_rows, h.shell.footer_reserved_base_rows);
    try expectGridNotContains(&h, "Would you like to run the following command?");
}

test "footer reflow rebases a same-height transcript rewrite without history scroll" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 36, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, approval_scrollback_transcript, .unknown_raw);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    var source = try h.shell.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    source.bytes[0] = 'R';

    var reduced_area = h.shell.committed_frame_layout.transcript_area;
    reduced_area.bottom -|= 8;
    var prepared = try h.shell.prepareTranscriptSurfacePaintFromSourceForFrame(
        alloc,
        &h.metrics,
        &source,
        reduced_area,
        true,
    );
    defer prepared.deinit(alloc);

    const facts = h.shell.planTranscriptScrollForFrame(&prepared, true, true);
    try std.testing.expect(!facts.source_compatible);
    try std.testing.expect(facts.geometry_rebase);
    try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), facts.planned_rows);
}

test "footer reflow replays an unchanged displaced prefix across a later rewrite" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 36, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, approval_scrollback_transcript, .unknown_raw);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    var source = try h.shell.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    var reduced_area = h.shell.committed_frame_layout.transcript_area;
    reduced_area.bottom -|= 8;

    const replay_flow_end = replay_boundary: {
        var compatible = try h.shell.prepareTranscriptSurfacePaintFromSourceForFrame(
            alloc,
            &h.metrics,
            &source,
            reduced_area,
            true,
        );
        defer compatible.deinit(alloc);
        const compatible_facts = h.shell.planTranscriptScrollForFrame(
            &compatible,
            true,
            true,
        );
        break :replay_boundary transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(
            &compatible,
            h.shell.layout.cols,
            compatible_facts.target_visual_offset,
        ) orelse return error.TestMissingReplayBoundary;
    };

    var rewrite_offset = replay_flow_end;
    while (rewrite_offset < source.bytes.len) : (rewrite_offset += 1) {
        const byte = source.bytes[rewrite_offset];
        if ((byte >= 'A' and byte <= 'Z') or (byte >= 'a' and byte <= 'z')) break;
    }
    if (rewrite_offset == source.bytes.len) return error.TestMissingRewriteByte;
    source.bytes[rewrite_offset] = if (source.bytes[rewrite_offset] == 'Z') 'Y' else 'Z';

    var prepared = try h.shell.prepareTranscriptSurfacePaintFromSourceForFrame(
        alloc,
        &h.metrics,
        &source,
        reduced_area,
        true,
    );
    defer prepared.deinit(alloc);

    const facts = h.shell.planTranscriptScrollForFrame(&prepared, true, true);
    try std.testing.expect(!facts.source_compatible);
    try std.testing.expect(facts.geometry_rebase);
    try std.testing.expect(facts.semantic_rows > 0);
    try std.testing.expect(facts.planned_rows > 0);
}

test "inline approval footer reflow preserves concurrent transcript progress" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 20, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        approval_scrollback_transcript,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    // The first frame owes the rows above its view; later frames write them.
    while (h.shell.historyCatchupPending()) try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const idle_footer_top = h.shell.committed_frame_layout.footer_area.top;
    const append_one = "APPROVAL_MIXED_APPEND_01";
    const append_two = "APPROVAL_MIXED_APPEND_02";
    try std.testing.expect(try approval.syncRequest(alloc, .{
        .label = "shell.run printf approval-mixed",
        .command = "printf approval-mixed",
    }));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(h.shell.committed_frame_layout.footer_area.top < idle_footer_top);
    const footer_history_rows =
        idle_footer_top - h.shell.committed_frame_layout.footer_area.top;
    try std.testing.expectEqual(footer_history_rows, h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(footer_history_rows, h.last_frame.committed_scroll_rows);
    try std.testing.expect(h.last_frame.document_append_bytes > 0);
    try std.testing.expectEqual(
        @as(?u16, footer_history_rows),
        h.last_frame.document_append_clear_rows,
    );
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        append_one ++ "\n" ++ append_two ++ "\n",
    );
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    // Complete streamed rows are final even while the producer remains open,
    // so they enter history instead of sliding the viewport by repaint.
    try std.testing.expectEqual(@as(u16, 2), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 2), h.last_frame.committed_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expect(h.last_frame.document_append_bytes > 0);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, h.shell.notebook.transcript.items, append_one),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, h.shell.notebook.transcript.items, append_two),
    );
    try std.testing.expectEqual(@as(usize, 1), try countGridOccurrences(&h, append_one));
    try std.testing.expectEqual(@as(usize, 1), try countGridOccurrences(&h, append_two));

    // Closing the producer has no completed-row debt left to settle.
    h.shell.notebook.transcript_release = h.shell.notebook.transcript_release.with_assistant_tail_writable(false);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expectEqual(@as(usize, 1), try countGridOccurrences(&h, append_one));
    try std.testing.expectEqual(@as(usize, 1), try countGridOccurrences(&h, append_two));

    const close_offset = try h.file.length(io_mod.getIo());
    approval.clear(alloc);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);
    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expectEqual(
        render_engine.terminal_diff.ShadowCommitState.committed,
        h.last_frame.shadow_state,
    );
    try std.testing.expect(h.last_frame.transcript_history_floor_respected);
    try expectFooterBottomRow(&h, 20);
    try std.testing.expectEqual(
        h.shell.last_visible_transcript_last_row + 2,
        h.shell.committed_frame_layout.footer_area.top,
    );
    try std.testing.expectEqual(@as(usize, 1), try countGridOccurrences(&h, append_one));
    try std.testing.expectEqual(@as(usize, 1), try countGridOccurrences(&h, append_two));
}

test "slash picker release keeps concurrent transcript progress single-painted" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 36, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        approval_scrollback_transcript,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const idle_footer_top = h.shell.committed_frame_layout.footer_area.top;

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expect(h.shell.committed_frame_layout.footer_area.top < idle_footer_top);
    const append_one = "SLASH_RELEASE_APPEND_01";
    const append_two = "SLASH_RELEASE_APPEND_02";
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        append_one ++ "\n" ++ append_two ++ "\n",
    );
    const close_offset = try h.file.length(io_mod.getIo());
    input.inputResetState().clearCurrent(alloc);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const close_bytes = try readEmittedSince(&h, close_offset);
    defer alloc.free(close_bytes);
    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expect(h.last_frame.document_append_bytes > 0);
    try expectFooterBottomRow(&h, 36);
    try std.testing.expectEqual(
        h.shell.last_visible_transcript_last_row + 2,
        h.shell.committed_frame_layout.footer_area.top,
    );
    try std.testing.expectEqual(@as(usize, 1), try countGridOccurrences(&h, append_one));
    try std.testing.expectEqual(@as(usize, 1), try countGridOccurrences(&h, append_two));
}

test "slash picker release does not scroll transcript growth that still fits" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 36, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscriptBytes(alloc, &h.metrics, "FIT_RELEASE_BASE\n", true);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const append_one = "FIT_RELEASE_APPEND_01";
    const append_two = "FIT_RELEASE_APPEND_02";
    try h.shell.writeTranscriptBytes(
        alloc,
        &h.metrics,
        append_one ++ "\n" ++ append_two ++ "\n",
        true,
    );
    input.inputResetState().clearCurrent(alloc);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.committed_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expectEqual(@as(usize, 0), h.last_frame.document_append_bytes);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, h.shell.notebook.transcript.items, append_one),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, h.shell.notebook.transcript.items, append_two),
    );
}

test "replaceable line survives a replay_viewport pass" {
    var h = try Harness.init(std.testing.allocator, 40, 12, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 6);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "start\n", true);
    _ = try transcript_store.appendReplaceableTranscriptLine(&h.shell, h.alloc, &h.metrics, "progress one\n");
    try h.flush();

    try h.driveResize(40, 10, 4, true);

    try std.testing.expect(
        try transcript_store.replaceTrailingTranscriptLine(&h.shell, h.alloc, &h.metrics, "progress two\n"),
    );
    try std.testing.expectEqualStrings(
        "start\n\nprogress two\n",
        h.shell.notebook.transcript.items,
    );
}

test "settled resize reanchors viewport_top_row at row one" {
    var h = try Harness.init(std.testing.allocator, 40, 24, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 8);
    try std.testing.expectEqual(@as(u16, 8), h.shell.viewport_top_row);

    try h.driveResize(40, 22, 4, true);
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
}

test "grow after shrink-overflow restores transcript inside fx's viewport band" {
    var h = try Harness.init(std.testing.allocator, 80, 30, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "header one\nheader two\nheader three\n", true);
    try h.flush();

    try h.driveResize(80, 7, 4, true);

    try h.driveResize(80, 30, 4, true);

    try expectRowPrefix(&h, 1, "header one");
    try expectRowPrefix(&h, 2, "header two");
    try expectRowPrefix(&h, 3, "header three");
}

test "large transcript preserves direct append across shrink grow and footer settle" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 34, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    const fixture = try buildLargeSkillListFixture(alloc, 72);
    defer alloc.free(fixture);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, fixture, true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        h.shell.transcriptCommitDiagnostic().state,
    );

    try h.vt.resize(70, 24);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(70, 24, 4), true, null);
    h.shell.resize_history_row_delta = 6;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expect(h.last_frame.committed_scroll_rows > 0);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        h.shell.transcriptCommitDiagnostic().state,
    );
    h.shell.resize_history_row_delta = null;

    try h.vt.resize(120, 34);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(120, 34, 4), true, null);
    h.shell.resize_history_row_delta = 0;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    h.shell.resize_history_row_delta = null;

    const before_settle = h.shell.stableTranscriptProjectionForFlow(
        h.shell.notebook.transcript.items,
    ) orelse return error.TestExpectedStableTranscript;
    const before_layout_id = h.shell.transcriptCommitDiagnostic().layout_id;
    h.shell.render_requests.request(.footer);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expectEqual(TestBodyDisposition.retain, h.last_frame.body_disposition);
    try std.testing.expectEqual(@as(usize, 0), h.last_frame.body_paints);
    try std.testing.expectEqual(
        @as(usize, 0),
        h.last_frame.retained_transcript_changed_cells,
    );
    try std.testing.expectEqual(@as(usize, 0), h.last_frame.document_append_bytes);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.committed_scroll_rows);
    try std.testing.expectEqual(@as(usize, 0), h.last_frame.changed_cells);

    const after_settle = h.shell.stableTranscriptProjectionForFlow(
        h.shell.notebook.transcript.items,
    ) orelse return error.TestExpectedStableTranscript;
    try std.testing.expectEqualDeep(before_settle.selection, after_settle.selection);
    try std.testing.expectEqual(before_settle.visual_offset, after_settle.visual_offset);
    try std.testing.expectEqual(before_settle.total_visual_rows, after_settle.total_visual_rows);
    try std.testing.expectEqual(before_settle.cursor_row, after_settle.cursor_row);
    try std.testing.expectEqual(before_settle.cursor_col, after_settle.cursor_col);
    try std.testing.expectEqual(before_settle.occupied_last_row, after_settle.occupied_last_row);
    try std.testing.expectEqual(
        before_settle.occupied_last_row_blank,
        after_settle.occupied_last_row_blank,
    );
    try std.testing.expect(h.shell.transcriptCommitDiagnostic().layout_id >= before_layout_id);

    try h.shell.writeTranscript(alloc, &h.metrics, fixture, true);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try std.testing.expect(h.last_frame.document_append_bytes > 0);
    try std.testing.expect(h.last_frame.planned_scroll_rows > 0);
    try std.testing.expectEqual(
        h.last_frame.planned_scroll_rows,
        h.last_frame.committed_scroll_rows,
    );
    try std.testing.expectEqual(
        render_engine.terminal_diff.ShadowCommitState.committed,
        h.last_frame.shadow_state,
    );
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        h.shell.transcriptCommitDiagnostic().state,
    );
    try std.testing.expect(h.shell.footer_viewport.has_frame);
    try expectCommittedFooterContains(&h, "test-model");
}

test "rapid settled resizes retain the four-skill transcript" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 34, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    const fixture = try buildLargeSkillListFixture(alloc, 4);
    defer alloc.free(fixture);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "history 00\nhistory 01\nhistory 02\nhistory 03\nhistory 04\nhistory 05\n" ++
            "history 06\nhistory 07\nhistory 08\nhistory 09\nhistory 10\nhistory 11\n" ++
            "history 12\nhistory 13\nhistory 14\nhistory 15\n",
        true,
    );
    try h.shell.writeTranscript(alloc, &h.metrics, fixture, true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try h.vt.resize(70, 24);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(70, 24, 4), true, null);
    h.shell.resize_history_row_delta = 3;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try std.testing.expect(!h.shell.terminal_reset_pending);

    try h.vt.resize(120, 34);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(120, 34, 4), true, null);
    h.shell.resize_history_row_delta = 0;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try std.testing.expect(!h.shell.terminal_reset_pending);

    h.shell.resize_history_row_delta = null;
    try h.shell.writeTranscript(alloc, &h.metrics, fixture, true);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    if (h.last_frame.document_append_bytes == 0) {
        return error.TestExpectedDirectDocumentAppend;
    }
    try std.testing.expectEqual(
        @as(usize, 2),
        std.mem.count(u8, h.shell.notebook.transcript.items, "Visible skills (4):"),
    );
    try std.testing.expectEqual(
        @as(usize, 2),
        std.mem.count(u8, h.shell.notebook.transcript.items, "Managed installs (4):"),
    );
    for (0..4) |index| {
        var marker_buf: [32]u8 = undefined;
        const skill_marker = try std.mem.print(
            &marker_buf,
            "skill-{d:0>3}:",
            .{index},
        );
        try std.testing.expectEqual(
            @as(usize, 2),
            std.mem.count(u8, h.shell.notebook.transcript.items, skill_marker),
        );
    }
    try std.testing.expectEqual(
        h.last_frame.planned_scroll_rows,
        h.last_frame.committed_scroll_rows,
    );
    try std.testing.expectEqual(
        render_engine.terminal_diff.ShadowCommitState.committed,
        h.last_frame.shadow_state,
    );
}

test "settled resize clears pre-fx shell history and reanchors at row one" {
    var h = try Harness.init(std.testing.allocator, 40, 20, 4);
    defer h.deinit();

    try h.vt.feed("\x1b[1;1H");
    try h.vt.feed("$ ls\n");
    try h.vt.feed("README.md  src  tests\n");
    try h.vt.feed("$ fx\n");

    try h.shell.initViewport(&h.metrics, 4);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "first fx line\nsecond fx line\n", true);
    try h.flush();

    try h.driveResize(40, 24, 4, true);
    try h.driveResize(40, 16, 4, true);

    try expectGridNotContains(&h, "$ ls");
    try expectGridNotContains(&h, "README.md  src  tests");
    try expectGridNotContains(&h, "$ fx");
    try std.testing.expectEqual(@as(u16, 1), h.shell.owned_top_row);
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try expectRowPrefix(&h, 1, "first fx line");
    try expectRowPrefix(&h, 2, "second fx line");
}

test "settled width resize clears pre-fx shell rows and reanchors at row one" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.vt.feed("\x1b[1;1H");
    try h.vt.feed("$ git status\n");
    try h.vt.feed("On branch feature\n");
    try h.vt.feed("$ fx\n");

    try h.shell.initViewport(&h.metrics, 4);
    try h.shell.writeTranscript(alloc, &h.metrics, "first fx line\nsecond fx line\n", true);
    try h.flush();

    const before = try h.file.length(io_mod.getIo());
    try h.driveResize(40, 24, 4, true);
    const emitted = try readEmittedSince(&h, before);
    defer alloc.free(emitted);

    try expectGridNotContains(&h, "$ git status");
    try expectGridNotContains(&h, "On branch feature");
    try expectGridNotContains(&h, "$ fx");
    try std.testing.expectEqual(@as(u16, 1), h.shell.owned_top_row);
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try std.testing.expect(std.mem.find(u8, emitted, "\x1b[3J") != null);
}

test "visual epoch reset reanchors at row one and preserves viewport reservation" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewportWithReservedRows(&h.metrics, 6, 7);
    try h.shell.writeTranscript(alloc, &h.metrics, "old visual epoch\n", true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const min_rows = h.shell.min_visible_viewport_rows;
    const before = try h.file.length(io_mod.getIo());

    try h.shell.resetVisualEpoch(alloc, "welcome after clear\n");
    try h.shell.requestTerminalReset(&h.metrics);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const emitted = try readEmittedSince(&h, before);
    defer alloc.free(emitted);
    try std.testing.expectEqual(min_rows, h.shell.min_visible_viewport_rows);
    try std.testing.expectEqual(@as(u16, 1), h.shell.owned_top_row);
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try std.testing.expect(!h.shell.terminal_reset_pending);
    try std.testing.expect(std.mem.find(u8, emitted, "\x1b[3J") != null);
    try expectGridContains(&h, "welcome after clear");
    try expectGridNotContains(&h, "old visual epoch");
    try std.testing.expectEqual(@as(usize, 2), h.shell.notebook.entries.items.len);

    var projection = try buildFullTranscriptProjectionForTest(&h.shell, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, h.shell.layout.cols, 64, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, full, "old visual epoch"));

    h.shell.closeFullTranscriptState();
    try h.driveResize(40, 18, 4, true);
    try expectGridContains(&h, "welcome after clear");
    try expectGridNotContains(&h, "old visual epoch");
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "new visual epoch\n", .subagent_status);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectGridContains(&h, "new visual epoch");
    try expectGridNotContains(&h, "old visual epoch");

    try h.driveResize(96, 24, 4, true);
    try expectGridContains(&h, "new visual epoch");
    try expectGridNotContains(&h, "old visual epoch");
    try std.testing.expectEqual(min_rows, h.shell.min_visible_viewport_rows);
}

test "multi-row replaceable line clears every old visual row on replace" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 2);
    try h.shell.writeTranscript(alloc, &h.metrics, "header\n", true);
    _ = try transcript_store.appendReplaceableTranscriptLine(&h.shell, alloc, &h.metrics, "line-alpha\nline-beta\nline-gamma\n");
    try h.flush();

    _ = try transcript_store.replaceTrailingTranscriptLine(&h.shell, alloc, &h.metrics, "done\n");
    try h.flush();

    try std.testing.expectEqualStrings("header\ndone\n", h.shell.notebook.transcript.items);

    var r: u16 = 1;
    while (r <= h.vt.rows) : (r += 1) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try h.vt.rowText(r, &buf);
        if (std.mem.find(u8, buf.items, "line-beta") != null) {
            std.debug.print("orphan on row {d}: '{s}'\n", .{ r, buf.items });
            return error.ReplaceableOrphanBeta;
        }
        if (std.mem.find(u8, buf.items, "line-gamma") != null) {
            std.debug.print("orphan on row {d}: '{s}'\n", .{ r, buf.items });
            return error.ReplaceableOrphanGamma;
        }
    }
}

test "shrink preserves wrapped line content across visual rows" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 20, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "AAAAAAAAAA BBBBBBBBBB CCCCCCCCCC DDDDDDDDDD EEEEE\n",
        true,
    );
    try h.flush();

    try h.driveResize(40, 20, 4, true);

    var found_head = false;
    var found_tail = false;
    var r: u16 = 1;
    while (r <= h.shell.layout.content_bottom) : (r += 1) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try h.vt.rowText(r, &buf);
        if (std.mem.find(u8, buf.items, "AAAAAAAAAA") != null) found_head = true;
        if (std.mem.find(u8, buf.items, "EEEEE") != null) found_tail = true;
    }
    try std.testing.expect(found_head);
    try std.testing.expect(found_tail);
}

test "file diffs stay hidden in normal view and retain their gutter and color in Ctrl+O after resize" {
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 86, 22, 4);
    defer h.deinit();
    var terminal = shell_runtime.TerminalState{};

    const source =
        "\x1b]9050;23\x07" ++
        "\x1b[38;5;252m  │ 3 + MUTATION_NEW_MARKER with a deliberately long replacement value that must wrap correctly in the diff preview\x1b[0m\n" ++
        "\x1b]9051;23\x07";
    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "● Edited notes.md +1\n", .tool_status);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, source, .diff_block);
    try h.renderTranscriptFrame();
    try h.flush();

    // Normal (compact) view never draws diff_block bodies (UI-4.5).
    try std.testing.expectError(error.TestExpectedGridText, findRowContaining(&h, "MUTATION_NEW_MARKER"));

    // Ctrl+O shows the full diff and keeps its gutter and color across resize (UI-5.4).
    try app_lifecycle.openFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
    try h.renderTranscriptFrame();
    try h.flush();
    try std.testing.expect(h.shell.fullTranscriptActive());

    try h.driveResize(64, 22, 4, true);

    const addition_row = try findRowContaining(&h, "MUTATION_NEW_MARKER");
    try expectRowPrefix(&h, addition_row, "  │ 3 + ");
    try expectRowPrefix(&h, addition_row + 1, "  │     ");
    try expectGridContains(&h, "diff preview");
    const continuation = h.vt.cellAt(addition_row + 1, 9) orelse return error.TestMissingDiffContinuation;
    try std.testing.expect(continuation.style.fg.eql(.{ .indexed = 252 }));
    try app_lifecycle.closeFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
}

test "replay_viewport wipes content below the viewport band" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 2);
    try h.shell.writeTranscript(alloc, &h.metrics, "alpha\n", true);
    try h.flush();

    try h.vt.feed("\x1b[10;1Horphan_below_footer");

    try shell_runtime.requestRedraw(&h.shell, &h.metrics, .replay_viewport);
    try h.renderTranscriptFrame();
    try h.flush();

    try expectRowEmpty(&h, 10);
}

test "large tabbed user turn keeps frame scroll plan aligned" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 72, 16, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    const raw_prompt =
        "\tTAB_START_0001\tquoted=\"value 1\"\tansi_like=\\x1b[32mgreen\\x1b[0m\n" ++
        "LONGTOKEN_" ++ text_utils.repeat("X", 220) ++ "_0003\n" ++
        "    indented code block tok0 tok1 tok2 tok3 tok4 tok5 tok6 tok7 tok8 tok9 tok10 tok11\n" ++
        "Pathish ~/tmp/example/nested/nested/nested/nested/nested/nested/nested/nested/file_12.txt\n" ++
        "MARKER_0013 " ++ text_utils.repeat("word ", 24) ++ "word\n" ++
        "\tTAB_START_0015\tquoted=\"value 15\"\tansi_like=\\x1b[32mgreen\\x1b[0m\n" ++
        "\tTAB_START_0029\tquoted=\"value 29\"\tansi_like=\\x1b[32mgreen\\x1b[0m\n" ++
        "\tTAB_START_0043\tquoted=\"value 43\"\tansi_like=\\x1b[32mgreen\\x1b[0m\n" ++
        "\tTAB_START_0057\tquoted=\"value 57\"\tansi_like=\\x1b[32mgreen\\x1b[0m\n" ++
        "\tTAB_START_0071\tquoted=\"value 71\"\tansi_like=\\x1b[32mgreen\\x1b[0m\n" ++
        "\tTAB_START_0085\tquoted=\"value 85\"\tansi_like=\\x1b[32mgreen\\x1b[0m\n";
    try std.testing.expectEqual(@as(usize, 1003), raw_prompt.len);
    try std.testing.expectEqual(@as(usize, 21), std.mem.count(u8, raw_prompt, "\t"));

    try h.shell.initViewport(&h.metrics, 12);
    try h.shell.writeTranscript(alloc, &h.metrics, "What would you like fx to do?\n", true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const owned_prompt = try alloc.dupe(u8, std.mem.trim(u8, raw_prompt, " \t\r\n"));
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, alloc, .{ .text = owned_prompt, .images = &.{} });

    h.frame_redraw = true;
    renderTestFooter(&h, &input, &approval, &h.frame_redraw) catch |err| {
        std.debug.print("large tabbed user turn frame failed: {s}\n", .{@errorName(err)});
        return err;
    };
    try h.flush();

    try std.testing.expect(h.last_frame.document_append_bytes > 0);
    try std.testing.expect(h.last_frame.planned_scroll_rows > 0);
    try std.testing.expectEqual(
        h.last_frame.planned_scroll_rows,
        h.last_frame.committed_scroll_rows,
    );
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expectEqual(
        render_engine.terminal_diff.ShadowCommitState.committed,
        h.last_frame.shadow_state,
    );
    _ = try findRowContaining(&h, "TAB_START_0085");
    try std.testing.expectEqual(h.shell.committed_frame_layout.footer_area.top, try findFirstDividerRowAfter(&h, 1));
    try expectCommittedFooterContains(&h, "test-model");
}

test "paint regenerates user card bytes at current cols" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);

    const text = try alloc.dupe(
        u8,
        "this is a reasonably long user prompt that should wrap at a narrow width but not at a wide one",
    );
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, alloc, .{ .text = text, .images = &.{} });

    try h.renderTranscriptFrame();
    try std.testing.expectEqual(@as(u16, 80), h.shell.notebook.last_rendered_cols);
    const wide_bytes = try alloc.dupe(u8, h.shell.notebook.transcript.items);
    defer alloc.free(wide_bytes);
    try std.testing.expect(wide_bytes.len > 0);

    h.shell.layout = layoutFor(30, 24, 4);
    try h.renderTranscriptFrame();
    try std.testing.expectEqual(@as(u16, 30), h.shell.notebook.last_rendered_cols);

    try std.testing.expect(!std.mem.eql(u8, wide_bytes, h.shell.notebook.transcript.items));
    try std.testing.expect(h.shell.notebook.transcript.items.len > wide_bytes.len);
}

test "paint regenerates assistant text with wraps at current cols" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);

    const assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&h.shell, alloc);
    const segs = transcript_store.lookupAssistantSegments(&h.shell, assistant_id) orelse unreachable;
    const body = text_utils.repeat("abcdefghijklmnopqrstuvwxyz0123456789", 4);
    try segs.text.appendSlice(alloc, body[0..120]);

    try h.renderTranscriptFrame();
    const wide_newlines = std.mem.count(u8, h.shell.notebook.transcript.items, "\n");
    try std.testing.expect(std.mem.startsWith(u8, h.shell.notebook.transcript.items, "  "));

    h.shell.layout = layoutFor(30, 24, 4);
    try h.renderTranscriptFrame();
    const narrow_newlines = std.mem.count(u8, h.shell.notebook.transcript.items, "\n");

    try std.testing.expect(narrow_newlines > wide_newlines);
    try std.testing.expect(std.mem.startsWith(u8, h.shell.notebook.transcript.items, "  "));
    var lines = std.mem.splitScalar(u8, h.shell.notebook.transcript.items, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 30);
    }
}

test "paint refreshes replaceable_start to trailing raw_bytes entry" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);

    const text = try alloc.dupe(u8, "user prompt before spinner");
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, alloc, .{ .text = text, .images = &.{} });
    _ = try transcript_store.appendReplaceableTranscriptLineSilent(&h.shell, alloc, "\x1b[38;5;245mspinner\n\x1b[0m");

    try h.renderTranscriptFrame();

    try std.testing.expect(h.shell.notebook.replaceable_last_line);
    try std.testing.expectEqualStrings(
        "\x1b[38;5;245mspinner\x1b[0m",
        h.shell.notebook.transcript.items[h.shell.notebook.replaceable_start..],
    );
}

fn readEmittedSince(h: *Harness, since_offset: u64) ![]u8 {
    const total = try h.file.length(io_mod.getIo());
    const want: usize = @intCast(total - since_offset);
    const buf = try h.alloc.alloc(u8, want);
    _ = try h.file.readPositionalAll(io_mod.getIo(), buf, since_offset);
    return buf;
}

test "mid-drag resize does not emit scrollback wipe" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "hello world\n", true);
    try h.flush();

    const before = try h.file.length(io_mod.getIo());
    try h.driveResize(40, 24, 4, false);
    const emitted = try readEmittedSince(&h, before);
    defer alloc.free(emitted);

    try std.testing.expect(std.mem.find(u8, emitted, "\x1b[3J") == null);
}

test "settled resize with rows-only change resets terminal scrollback" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "hello world\n", true);
    try h.flush();

    const before = try h.file.length(io_mod.getIo());
    try h.driveResize(80, 30, 4, true);
    const emitted = try readEmittedSince(&h, before);
    defer alloc.free(emitted);

    try std.testing.expectEqual(@as(u16, 1), h.shell.owned_top_row);
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try std.testing.expect(std.mem.find(u8, emitted, "\x1b[3J") != null);
}

/// Every sent prompt on the screen keeps the rail's column and the last
/// column on the terminal background, fills the columns between them, and
/// draws no character in the last column.
fn expectFilledPromptRows(h: *Harness) !void {
    const fill: vt_emulator.Color = .{ .indexed = 236 };
    var row: u16 = 1;
    var found = false;
    while (row <= h.shell.layout.content_bottom) : (row += 1) {
        const rail = h.vt.cellAt(row, 1).?;
        if (rail.codepoint != '┃') continue;
        // A blank line inside a message draws the rail alone.
        if (h.vt.cellAt(row, 3).?.codepoint == ' ' and h.vt.cellAt(row, 2).?.style.bg.eql(fill) and h.vt.cellAt(row, 2).?.codepoint == ' ') continue;
        found = true;
        var col: u16 = 2;
        while (col < h.vt.cols) : (col += 1) {
            const cell = h.vt.cellAt(row, col).?;
            if (cell.style.bg.eql(fill)) continue;
            std.debug.print("row {d} col {d} bg={any} cp={u}\n", .{ row, col, cell.style.bg, cell.codepoint });
            return error.TestExpectedFill;
        }
        const gap = h.vt.cellAt(row, h.vt.cols).?;
        if (gap.codepoint != ' ') {
            std.debug.print("gap row {d} cp={u} bg={any}\n", .{ row, gap.codepoint, gap.style.bg });
            return error.TestExpectedEmptyGap;
        }
        try std.testing.expect(gap.style.eql(.{}));
    }
    try std.testing.expect(found);
}

test "a filled prompt keeps every character on the fill after a narrower and a wider resize" {
    const alloc = std.testing.allocator;
    ui_render.initTheme(false, null);
    ui_render.setMessageBackground(true);
    defer {
        ui_render.setMessageBackground(false);
        ui_render.initTheme(false, null);
    }
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.writeUserPromptCard(
        alloc,
        &h.metrics,
        .{ .text = @constCast("the fill ends with the same gap as the left one"), .images = &.{} },
        false,
        &.{},
    );
    try h.shell.writeTranscript(alloc, &h.metrics, "an answer that takes a row\n", true);
    try h.renderTranscriptFrame();
    try h.flush();
    try expectFilledPromptRows(&h);

    try h.driveResize(28, 12, 4, true);
    try expectFilledPromptRows(&h);

    try h.driveResize(64, 12, 4, true);
    try expectFilledPromptRows(&h);
}

/// The rows on screen that start with a sent prompt's rail, trailing spaces
/// cut, joined by line breaks. Owned by the caller.
fn sentPromptRowsText(alloc: std.mem.Allocator, h: *Harness) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var row: u16 = 1;
    while (row <= h.shell.layout.content_bottom) : (row += 1) {
        if (h.vt.cellAt(row, 1).?.codepoint != '┃') continue;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try h.vt.rowTextTrimmed(row, &text);
        if (out.items.len > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, text.items);
    }
    return out.toOwnedSlice(alloc);
}

test "a resize never starts a sent prompt's row with the space at its wrap point" {
    const alloc = std.testing.allocator;
    const word = text_utils.repeat("W", 28);
    for ([_]bool{ false, true }) |filled| {
        errdefer std.debug.print("filled={}\n", .{filled});
        ui_render.initTheme(false, null);
        ui_render.setMessageBackground(filled);
        defer {
            ui_render.setMessageBackground(false);
            ui_render.initTheme(false, null);
        }
        // The fill leaves one more column clear at the right.
        const gap: u16 = @intFromBool(filled);
        var h = try Harness.init(alloc, 64 + gap, 12, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);
        _ = try h.shell.writeUserPromptCard(
            alloc,
            &h.metrics,
            .{ .text = @constCast(word ++ " next words here"), .images = &.{} },
            false,
            &.{},
        );
        try h.shell.writeTranscript(alloc, &h.metrics, "an answer\n", true);
        try h.renderTranscriptFrame();
        try h.flush();
        const wide = try sentPromptRowsText(alloc, &h);
        defer alloc.free(wide);
        try std.testing.expectEqualStrings("┃ " ++ word ++ " next words here", wide);

        // 28 text columns: the word ends in the last column, and the space
        // after it is the wrap point.
        try h.driveResize(30 + gap, 12, 4, true);
        const narrow = try sentPromptRowsText(alloc, &h);
        defer alloc.free(narrow);
        try std.testing.expectEqualStrings("┃ " ++ word ++ "\n┃ next words here", narrow);

        try h.driveResize(64 + gap, 12, 4, true);
        const back = try sentPromptRowsText(alloc, &h);
        defer alloc.free(back);
        try std.testing.expectEqualStrings("┃ " ++ word ++ " next words here", back);
    }
}

test "with NO_COLOR a resize that replays sent messages writes no color to the terminal" {
    const alloc = std.testing.allocator;
    ui_render.initTheme(false, null);
    ui_render.setMessageBackground(true);
    vt_emulator.colors_enabled = false;
    defer {
        vt_emulator.colors_enabled = true;
        ui_render.setMessageBackground(false);
    }
    var h = try Harness.init(alloc, 80, 12, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    for ([_][]const u8{ "NOCOLOR_P1", "NOCOLOR_P2" }, 0..) |prompt, index| {
        _ = try h.shell.writeUserPromptCard(alloc, &h.metrics, .{ .text = @constCast(prompt), .images = &.{} }, index > 0, &.{});
        try h.shell.writeTranscript(alloc, &h.metrics, "answer line\nanswer line\nanswer line\n", true);
    }
    try h.renderTranscriptFrame();
    try h.flush();
    const before_resize = try h.file.length(io_mod.getIo());
    try h.driveResize(60, 12, 4, true);

    const all = try readEmittedSince(&h, 0);
    defer alloc.free(all);
    // No SGR sequence that sets a color, before or after the resize.
    var index: usize = 0;
    while (std.mem.findPos(u8, all, index, "\x1b[")) |start| {
        var end = start + 2;
        while (end < all.len and ((all[end] >= '0' and all[end] <= '9') or all[end] == ';' or all[end] == ':')) end += 1;
        if (end < all.len and all[end] == 'm') {
            var params = std.mem.splitAny(u8, all[start + 2 .. end], ";:");
            while (params.next()) |param| {
                const value = std.fmt.parseUnsigned(u16, param, 10) catch 0;
                const is_color = (value >= 30 and value <= 49) or (value >= 90 and value <= 107) or value == 58;
                if (is_color) {
                    std.debug.print("color SGR reached the terminal: {f}\n", .{std.ascii.hexEscape(all[start .. end + 1], .lower)});
                    return error.TestUnexpectedColor;
                }
            }
        }
        index = start + 2;
    }

    // A terminal with colors shows the replay with none.
    const replay = try readEmittedSince(&h, before_resize);
    defer alloc.free(replay);
    vt_emulator.colors_enabled = true;
    var screen = try Grid.init(alloc, 60, 12);
    defer screen.deinit();
    try screen.feed(replay);
    vt_emulator.colors_enabled = false;
    var row: u16 = 1;
    var found: usize = 0;
    while (row <= screen.rows) : (row += 1) {
        if (screen.cellAt(row, 1).?.codepoint == '┃') found += 1;
        var col: u16 = 1;
        while (col <= screen.cols) : (col += 1) {
            const cell = screen.cellAt(row, col).?;
            try std.testing.expect(cell.style.bg.eql(.default));
            try std.testing.expect(cell.style.fg.eql(.default));
        }
    }
    try std.testing.expect(found > 0);
}

test "a replayed terminal shows a theme's background while it is on screen and its own after a switch" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer ui_render.applyTheme(saved, null);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const holly = try shared_theme.parse(arena.allocator(), "{ \"type\": \"dark\", \"background\": \"#0b3d0b\" }", .{});
    const plain = try shared_theme.parse(arena.allocator(), "{ \"type\": \"dark\" }", .{});

    var h = try Harness.init(alloc, 40, 10, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    ui_render.applyTheme(holly, null);
    try h.shell.writeTranscript(alloc, &h.metrics, "merry\n", true);
    try h.renderTranscriptFrame();
    try h.flush();
    const shown = try readEmittedSince(&h, 0);
    defer alloc.free(shown);
    try std.testing.expect(std.mem.find(u8, shown, "\x1b]11;#0b3d0b\x1b\\") != null);
    const before_switch = try h.file.length(io_mod.getIo());

    // The cells stay the same; only the background changes.
    ui_render.applyTheme(plain, null);
    try h.renderTranscriptFrame();
    try h.flush();
    const switched = try readEmittedSince(&h, before_switch);
    defer alloc.free(switched);
    try std.testing.expect(std.mem.find(u8, switched, "\x1b]111\x1b\\") != null);
}

test "theme reset retints fx entries and replays the retained transcript once" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    ui_render.initTheme(false, null);
    defer ui_render.initTheme(false, null);

    try h.shell.initViewportWithReservedRows(&h.metrics, 8, 5);
    _ = try h.shell.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[1;38;5;255mFX THEME HEADER\x1b[0m\n",
        .welcome,
    );
    _ = try h.shell.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[38;5;252mFX THEME TOOL\x1b[0m\n",
        .tool_status,
    );
    _ = try h.shell.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[38;5;252mEXTERNAL COMMAND COLOR\x1b[0m\n",
        .command_output,
    );
    const assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&h.shell, alloc);
    const assistant = transcript_store.lookupAssistantSegments(&h.shell, assistant_id) orelse unreachable;
    try assistant.text.appendSlice(alloc, "\x1b[38;5;255mFX THEME INLINE CODE\x1b[39m\n");

    try h.renderTranscriptFrame();
    try h.flush();
    const min_visible_rows = h.shell.min_visible_viewport_rows;
    const before = try h.file.length(io_mod.getIo());

    try h.shell.retintEntriesForTheme(alloc, shared_theme.fx_dark, shared_theme.fx_light);
    try h.shell.requestTerminalReset(&h.metrics);
    try std.testing.expect(h.shell.terminal_reset_pending);
    try std.testing.expectEqual(min_visible_rows, h.shell.min_visible_viewport_rows);

    try h.renderTranscriptFrame();
    try h.flush();
    const emitted = try readEmittedSince(&h, before);
    defer alloc.free(emitted);

    try std.testing.expect(std.mem.find(u8, emitted, "\x1b[3J") != null);
    try std.testing.expect(!h.shell.terminal_reset_pending);
    try std.testing.expectEqual(@as(u16, 1), h.shell.viewport_top_row);
    try std.testing.expectEqual(min_visible_rows, h.shell.min_visible_viewport_rows);
    try std.testing.expectEqualStrings(
        "\x1b[38;5;238mFX THEME TOOL\x1b[0m\n",
        h.shell.notebook.entries.items[1].raw_bytes.bytes,
    );
    try std.testing.expectEqualStrings(
        "\x1b[38;5;252mEXTERNAL COMMAND COLOR\x1b[0m\n",
        h.shell.notebook.entries.items[2].raw_bytes.bytes,
    );
    try std.testing.expectEqualStrings(
        "\x1b[38;5;235mFX THEME INLINE CODE\x1b[39m\n",
        transcript_store.lookupAssistantSegments(&h.shell, assistant_id).?.text.items,
    );
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, h.shell.notebook.transcript.items, "FX THEME HEADER"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, h.shell.notebook.transcript.items, "FX THEME TOOL"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, h.shell.notebook.transcript.items, "FX THEME INLINE CODE"));
    try expectGridContains(&h, "FX THEME HEADER");
    try expectGridContains(&h, "tool activity");
    try expectGridContains(&h, "FX THEME INLINE CODE");
}

pub fn testReconstructiveFullTranscriptReplay() !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    var transcript: std.ArrayList(u8) = .empty;
    defer transcript.deinit(alloc);
    for (0..60) |index| {
        try transcript.print(
            alloc,
            "REPLAY-MARKER-{d:0>3} stretches beyond the terminal viewport\n",
            .{index},
        );
    }
    try h.shell.writeTranscript(alloc, &h.metrics, transcript.items, true);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try std.testing.expect(h.shell.last_viewport_selection.?.start_line > 0);

    const before = try h.file.length(io_mod.getIo());
    try h.vt.resize(40, 24);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(40, 24, 4), true, null);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    const emitted = try readEmittedSince(&h, before);
    defer alloc.free(emitted);

    const first_marker = "REPLAY-MARKER-000";
    const middle_marker = "REPLAY-MARKER-030";
    const final_marker = "REPLAY-MARKER-059";
    const reset_idx = std.mem.find(u8, emitted, "\x1b[3J") orelse return error.TestMissingTerminalReset;
    const replay_origin_idx = std.mem.findPos(
        u8,
        emitted,
        reset_idx,
        "\x1b[1;1H",
    ) orelse return error.TestMissingTopOriginReplay;
    const first_idx = std.mem.find(u8, emitted, first_marker) orelse return error.TestMissingFirstEntry;
    const middle_idx = std.mem.find(u8, emitted, middle_marker) orelse return error.TestMissingMiddleEntry;
    const final_idx = std.mem.find(u8, emitted, final_marker) orelse return error.TestMissingFinalEntry;

    // Limit uniqueness checks to the reconstructive replay, before the final-tail paint.
    const replay = emitted[first_idx .. final_idx + final_marker.len];
    try std.testing.expect(reset_idx < first_idx);
    try std.testing.expect(reset_idx < replay_origin_idx);
    try std.testing.expect(replay_origin_idx < first_idx);
    try std.testing.expect(first_idx < middle_idx);
    try std.testing.expect(middle_idx < final_idx);
    var replay_index: usize = 0;
    while (replay_index < replay.len) : (replay_index += 1) {
        if (replay[replay_index] == '\n') {
            try std.testing.expect(replay_index > 0 and replay[replay_index - 1] == '\r');
        }
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, replay, first_marker));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, replay, middle_marker));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, replay, final_marker));
    try std.testing.expect(h.shell.last_viewport_selection.?.start_line > 0);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, emitted, first_marker));
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.planned_scroll_rows);
    try std.testing.expect(h.last_frame.committed_scroll_rows > 0);
}

test "turn ordering produces user → assistant → user entries with monotonic ids" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);

    const text_a = try alloc.dupe(u8, "prompt A");
    const id_a = try transcript_store.appendUserTurnOwnedForTest(&h.shell, alloc, .{ .text = text_a, .images = &.{} });

    const id_assistant = try transcript_store.appendAssistantTurnEntryForTest(&h.shell, alloc);
    const segs = transcript_store.lookupAssistantSegments(&h.shell, id_assistant) orelse unreachable;
    try segs.text.appendSlice(alloc, "streaming response");

    const text_b = try alloc.dupe(u8, "prompt B");
    const id_b = try transcript_store.appendUserTurnOwnedForTest(&h.shell, alloc, .{ .text = text_b, .images = &.{} });

    try std.testing.expectEqual(@as(usize, 3), h.shell.notebook.entries.items.len);
    try std.testing.expect(h.shell.notebook.entries.items[0] == .user_turn);
    try std.testing.expect(h.shell.notebook.entries.items[1] == .assistant_turn);
    try std.testing.expect(h.shell.notebook.entries.items[2] == .user_turn);

    try std.testing.expect(id_a < id_assistant);
    try std.testing.expect(id_assistant < id_b);
}

test "streaming paint produces a minimal delta on unchanged rows" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "first line\n", true);
    try h.shell.writeTranscript(alloc, &h.metrics, "second line\n", true);

    h.shell.transcript_band_dirty = true;
    try h.renderTranscriptFrameIfDirty();
    try h.flush();
    const baseline_end = try h.file.length(io_mod.getIo());

    try h.shell.writeTranscript(alloc, &h.metrics, "x", true);
    h.shell.transcript_band_dirty = true;
    try h.renderTranscriptFrameIfDirty();
    const delta_end = try h.file.length(io_mod.getIo());

    const delta_bytes: usize = @intCast(delta_end - baseline_end);
    try std.testing.expect(delta_bytes < 1024);
}

test "partial-tail emission fills top rows when an entry overflows the band" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 30, 10, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);

    const assistant_id = try transcript_store.appendAssistantTurnEntryForTest(&h.shell, alloc);
    const segs = transcript_store.lookupAssistantSegments(&h.shell, assistant_id) orelse unreachable;
    const body = text_utils.repeat("abcdefghijklmnopqrstuvwxyz0123456789", 6);
    try segs.text.appendSlice(alloc, body[0..200]);

    try h.renderTranscriptFrame();
    try h.flush();

    var r: u16 = 1;
    var filled_rows: u16 = 0;
    while (r <= h.shell.layout.content_bottom) : (r += 1) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try h.vt.rowTextTrimmed(r, &buf);
        if (buf.items.len > 0) filled_rows += 1;
    }
    try std.testing.expect(filled_rows >= h.shell.layout.content_bottom - 1);
}

test "partial-tail emission drops SGR state from the oldest-visible line" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 30, 10, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);

    const line = "\x1b[1m" ++ text_utils.repeat("X", 200) ++ "\x1b[0m\n";
    try h.shell.writeTranscript(alloc, &h.metrics, line, true);
    try h.flush();

    try h.renderTranscriptFrame();
    try h.flush();

    var filled_rows: u16 = 0;
    var r: u16 = 1;
    while (r <= h.shell.layout.content_bottom) : (r += 1) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try h.vt.rowTextTrimmed(r, &buf);
        if (std.mem.find(u8, buf.items, "X") != null) filled_rows += 1;
    }
    try std.testing.expect(filled_rows >= h.shell.layout.content_bottom - 1);

    const top_cell = h.vt.cellAt(1, 1) orelse {
        std.debug.print("expected cell at row 1 col 1\n", .{});
        return error.TestMissingTopCell;
    };
    try std.testing.expectEqual(@as(u21, 'X'), top_cell.codepoint);
    try std.testing.expect(top_cell.style.eql(.{}));
}

test "assistant text preserves SGR across wrap boundaries at narrow cols" {
    const alloc = std.testing.allocator;

    const input = "\x1b[1mHELLO WORLD THIS IS A LONG LINE\x1b[0m";
    const wrapped = try @import("render_engine/assistant_wrap.zig").wrapAssistantTextWithBaseGutter(alloc, input, 10, 0, .kept, .prose, null, null, null, .closed, null);
    defer alloc.free(wrapped);

    var line_it = std.mem.splitScalar(u8, wrapped, '\n');
    var first = true;
    var wrapped_lines: usize = 0;
    while (line_it.next()) |line| {
        if (line.len == 0) continue;
        if (!first) {
            if (std.mem.find(u8, line, "\x1b[1m") == null) {
                std.debug.print("wrapped line missing bold reopen: '{s}'\n", .{line});
                return error.TestMissingBoldReopen;
            }
        }
        first = false;
        wrapped_lines += 1;
    }
    try std.testing.expect(wrapped_lines > 1);
}

test "narrow-drag resize pins overflowing content to content_bottom" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 120, 40, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    try h.shell.writeTranscript(alloc, &h.metrics, text_utils.repeat("A", 3000) ++ "\n", true);
    try h.shell.writeTranscript(alloc, &h.metrics, text_utils.repeat("B", 3000) ++ "\n", true);
    try h.shell.writeTranscript(alloc, &h.metrics, text_utils.repeat("C", 3000) ++ "\n", true);
    try h.flush();

    try h.driveResize(30, 40, 4, true);

    const band_top: u16 = 1;
    const band_bot: u16 = h.shell.layout.content_bottom;

    var last_content: ?u16 = null;
    var r: u16 = band_top;
    while (r <= band_bot) : (r += 1) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try h.vt.rowTextTrimmed(r, &buf);
        if (buf.items.len > 0) last_content = r;
    }
    if (last_content) |last| {
        if (last + 1 < band_bot) {
            std.debug.print("content not pinned: last content row={d}, content_bottom={d} (gap of {d})\n", .{ last, band_bot, band_bot - last });
            return error.ContentNotPinnedToBottom;
        }
    } else {
        std.debug.print("no content in band after resize\n", .{});
        return error.NoVisibleContent;
    }

    var state: enum { pre_content, in_content, post_content } = .pre_content;
    r = band_top;
    while (r <= band_bot) : (r += 1) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try h.vt.rowTextTrimmed(r, &buf);
        const has_content = buf.items.len > 0;
        switch (state) {
            .pre_content => if (has_content) {
                state = .in_content;
            },
            .in_content => if (!has_content) {
                state = .post_content;
            },
            .post_content => if (has_content) {
                std.debug.print("phantom blank-row check: content resumed at row {d} after blank gap\n", .{r});
                return error.PhantomBlankRow;
            },
        }
    }
}

test "external transcript mutator is rejected during paint" {
    var h = try Harness.init(std.testing.allocator, 40, 12, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 5);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "hello world\n", true);

    h.shell.painting = true;
    defer h.shell.painting = false;

    try std.testing.expectError(
        error.PaintGuardViolated,
        h.shell.writeTranscript(h.alloc, &h.metrics, "late write\n", true),
    );
}

test "snapshot paint survives direct-backing mutation after snapshot" {
    var baseline = try Harness.init(std.testing.allocator, 40, 12, 4);
    defer baseline.deinit();

    try baseline.shell.initViewport(&baseline.metrics, 5);
    try baseline.shell.writeTranscript(baseline.alloc, &baseline.metrics, "hello world\n", true);
    try baseline.renderTranscriptFrameIfDirty();
    try baseline.flush();
    const expected_row = baseline.shell.cursor_row;
    const expected_col = baseline.shell.cursor_col;

    var h = try Harness.init(std.testing.allocator, 40, 12, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 5);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "hello world\n", true);

    try h.renderTranscriptFrameIfDirty();
    try h.flush();

    try std.testing.expectEqual(expected_row, h.shell.cursor_row);
    try std.testing.expectEqual(expected_col, h.shell.cursor_col);
}

const CapacityWritePath = enum {
    write_transcript,
    append_replaceable,
    replace_trailing,
    entries_rebuild,
};

fn prepareCapacityHarness() !Harness {
    var h = try Harness.init(std.testing.allocator, 40, 12, 4);
    h.shell.notebook.transcript.clearAndFree(h.alloc);
    h.shell.notebook.max_transcript_bytes = 8 * 1024;
    try h.shell.initBacking(h.alloc);
    return h;
}

fn assertCapacityInvariantUnderWrites(path: CapacityWritePath) !void {
    var h = try prepareCapacityHarness();
    defer h.deinit();

    const cap = h.shell.notebook.max_transcript_bytes;
    try h.shell.initViewport(&h.metrics, 5);
    try std.testing.expect(h.shell.notebook.transcript.capacity >= cap);
    const initial_capacity = h.shell.notebook.transcript.capacity;

    const chunk = text_utils.repeat("x", 512) ++ "\n";
    var i: usize = 0;
    while (i < cap * 10 / chunk.len) : (i += 1) {
        switch (path) {
            .write_transcript => try h.shell.writeTranscript(h.alloc, &h.metrics, chunk, true),
            .append_replaceable => _ = try transcript_store.appendReplaceableTranscriptLineSilent(&h.shell, h.alloc, chunk),
            .replace_trailing => {
                if (i == 0) _ = try transcript_store.appendReplaceableTranscriptLineSilent(&h.shell, h.alloc, chunk);
                _ = try transcript_store.replaceTrailingTranscriptLineSilent(&h.shell, h.alloc, chunk);
            },
            .entries_rebuild => {
                try h.shell.writeTranscript(h.alloc, &h.metrics, chunk, true);
                try h.renderTranscriptFrameIfDirty();
            },
        }
        try std.testing.expectEqual(initial_capacity, h.shell.notebook.transcript.capacity);
        try std.testing.expect(h.shell.notebook.transcript.items.len <= cap);
    }
}

test "transcript capacity stable across writeTranscript" {
    try assertCapacityInvariantUnderWrites(.write_transcript);
}

test "transcript capacity stable across appendReplaceableTranscriptLine" {
    try assertCapacityInvariantUnderWrites(.append_replaceable);
}

test "transcript capacity stable across replaceTrailingTranscriptLine" {
    try assertCapacityInvariantUnderWrites(.replace_trailing);
}

test "transcript capacity stable across entries-rebuild paint path" {
    try assertCapacityInvariantUnderWrites(.entries_rebuild);
}

test "transcript handles oversized single write without underflow" {
    var h = try prepareCapacityHarness();
    defer h.deinit();

    const cap = h.shell.notebook.max_transcript_bytes;
    const oversized = try std.testing.allocator.alloc(u8, cap + 1024);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'y');

    _ = try transcript_store.appendReplaceableTranscriptLineSilent(&h.shell, h.alloc, oversized);
    try std.testing.expectEqual(cap, h.shell.notebook.transcript.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.shell.notebook.replaceable_start);
    try std.testing.expect(h.shell.notebook.replaceable_start <= h.shell.notebook.transcript.items.len);
}

test "transcript oversized-write leaves cursor and viewport valid" {
    var h = try prepareCapacityHarness();
    defer h.deinit();

    const cap = h.shell.notebook.max_transcript_bytes;
    try h.shell.initViewport(&h.metrics, 5);
    try h.shell.writeTranscript(h.alloc, &h.metrics, "prefix line\n", true);

    const oversized = try std.testing.allocator.alloc(u8, cap + 1024);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'z');
    const raw_cut = oversized.len - cap;
    oversized[raw_cut + 50] = '\n';
    const expected_retained_len = oversized.len - (raw_cut + 51);

    try h.shell.writeTranscript(h.alloc, &h.metrics, oversized, true);
    try h.renderTranscriptFrameIfDirty();
    try h.flush();

    try std.testing.expect(h.shell.notebook.transcript.items.len <= cap);
    try std.testing.expectEqual(expected_retained_len, h.shell.notebook.transcript.items.len);
    try std.testing.expect(h.shell.cursor_row >= 1);
    try std.testing.expect(h.shell.cursor_row <= h.shell.layout.content_bottom);
    try std.testing.expect(h.shell.cursor_col >= 1);
    try std.testing.expect(h.shell.cursor_col <= h.shell.layout.cols);
    try std.testing.expect(h.shell.viewport_top_row >= 1);
    try std.testing.expect(h.shell.viewport_top_row <= h.shell.layout.content_bottom);
}

fn commandOutputStyles() transcript_runtime.Styles {
    return .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
    };
}

fn commandOutputAnsiStyles() transcript_runtime.Styles {
    return .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "\x1b[0m",
        .dim_style = "\x1b[2m",
    };
}

fn expectGridOccurrenceCount(h: *Harness, needle: []const u8, expected: usize) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);

    var count: usize = 0;
    var r: u16 = 1;
    while (r <= h.vt.rows) : (r += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(r, &buf);

        var offset: usize = 0;
        while (offset < buf.items.len) {
            const rel = std.mem.find(u8, buf.items[offset..], needle) orelse break;
            count += 1;
            offset += rel + needle.len;
        }
    }

    if (count != expected) {
        std.debug.print("expected '{s}' {d} time(s), found {d}\n", .{ needle, expected, count });
        return error.TestUnexpectedGridText;
    }
}

test "orphan command output does not leak into current compact rows" {
    var h = try Harness.init(std.testing.allocator, 64, 16, 4);
    defer h.deinit();

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputStyles(), .stdout, "dedupe-command-row\n", true);
    try h.renderTranscriptFrameIfDirty();
    try h.flush();
    try expectGridOccurrenceCount(&h, "dedupe-command-row", 0);
    try std.testing.expectEqualStrings("dedupe-command-row", h.shell.notebook.command_output_blocks.items[0].lines.items[0].text);

    try h.shell.flushCommandOutputSummary(h.alloc, &h.metrics, commandOutputStyles(), true);
    try h.renderTranscriptFrameIfDirty();
    try h.flush();
    try expectGridOccurrenceCount(&h, "dedupe-command-row", 0);

    try shell_runtime.requestRedraw(&h.shell, &h.metrics, .replay_viewport);
    try h.renderTranscriptFrame();
    try h.flush();
    try h.driveResize(58, 16, 4, true);

    try expectGridOccurrenceCount(&h, "dedupe-command-row", 0);
}

test "fresh session publishes the last visible transcript rows before clearing" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 12, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(60, 12);
    defer probe.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "old 01\nold 02\nold 03\nold 04\nold 05\nold 06\n" ++
            "old 07\nold 08\nold 09\nold 10\nold 11\n" ++
            "workspace=/tmp/fx\nhistory_turns=0\nagent_step_limit=0\n",
        true,
    );
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try capturePhysicalFrame(&h, &probe);
    try input.textReplacementState().replace(alloc, "/new");
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try capturePhysicalFrame(&h, &probe);
    try expectGridContains(&h, "agent_step_limit=0");
    try std.testing.expect(std.mem.find(u8, probe.history.items, "agent_step_limit=0") == null);

    try h.shell.commitVisibleTranscriptBeforeFreshSession(alloc, &h.metrics, false);
    try capturePhysicalFrame(&h, &probe);
    try std.testing.expect(std.mem.find(u8, probe.history.items, "agent_step_limit=0") != null);
    try std.testing.expect(std.mem.find(u8, probe.history.items, "Commands 1") == null);

    h.shell.clearTranscript(alloc);
    input.inputResetState().clearCurrent(alloc);
    try h.shell.writeTranscript(alloc, &h.metrics, "new session header\n", true);
    try shell_runtime.requestRedraw(&h.shell, &h.metrics, .replay_viewport);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try capturePhysicalFrame(&h, &probe);
    try expectGridContains(&h, "new session header");
    try expectGridOccurrenceCount(&h, "agent_step_limit=0", 0);
}

/// Frames until the flow is written and no byte is owed, then the rows that
/// scrollback and the screen hold, from the top.
fn fillRowsOnceWritten(h: *Harness, screen: *FillScrollback, input: *const InputRuntime, approval: *const approval_prompt.ApprovalPrompt) !std.ArrayList([]u8) {
    var frames: usize = 0;
    while (!try fillWritten(h) or h.shell.hasOwedBytes()) : (frames += 1) {
        if (frames >= 60) return error.TestRowsNeverWritten;
        try h.shell.drainOwedBytes(&h.metrics);
        try fillFrame(h, screen, input, approval);
    }
    try capturePhysicalFrameInto(h, screen);
    return screen.allRows(h.alloc, h.shell.committed_frame_layout.transcript_area.bottom);
}

test "a fresh session on a 30x5 terminal writes the rows above its first view once" {
    // `/new` scrolls the old session's rows into scrollback, then clears the
    // transcript, so the new flow starts with none of it on the terminal. The
    // new session's first view starts below the welcome rows that a 1-row
    // area cannot hold; they were counted as in scrollback and never written.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 30, 5, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(30, 5);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "old 1\nold 2\nold 3\n", true);
    try fillFrame(&h, &screen, &input, &approval);
    var before = try fillRowsOnceWritten(&h, &screen, &input, &approval);
    freeFillRows(alloc, &before);

    try h.shell.commitVisibleTranscriptBeforeFreshSession(alloc, &h.metrics, false);
    try capturePhysicalFrameInto(&h, &screen);
    h.shell.clearTranscript(alloc);
    try h.shell.writeTranscript(alloc, &h.metrics, "new 1\nnew 2\nnew 3\nnew 4\nnew 5\n", true);
    try shell_runtime.requestRedraw(&h.shell, &h.metrics, .replay_viewport);
    h.frame_redraw = true;
    try fillFrame(&h, &screen, &input, &approval);
    var rows = try fillRowsOnceWritten(&h, &screen, &input, &approval);
    defer freeFillRows(alloc, &rows);

    try expectNamedRowsOnceInOrder(rows.items, &.{ "old 1", "old 2", "old 3", "new 1", "new 2", "new 3", "new 4", "new 5" });
}

test "a fresh session that a launch opens in place of a resume on a 30x5 terminal writes the rows above its first view once" {
    // A host that cannot open the resumed session starts a fresh one at
    // launch (`continueWithFreshJsHostSession`): the viewport just started,
    // then the transcript is cleared, and no row of the new flow is on the
    // terminal yet.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 30, 5, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(30, 5);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    h.shell.clearTranscript(alloc);
    try h.shell.writeTranscript(alloc, &h.metrics, "new 1\nnew 2\nnew 3\nnew 4\nnew 5\n", true);
    try shell_runtime.requestRedraw(&h.shell, &h.metrics, .replay_viewport);
    h.frame_redraw = true;
    try fillFrame(&h, &screen, &input, &approval);
    var rows = try fillRowsOnceWritten(&h, &screen, &input, &approval);
    defer freeFillRows(alloc, &rows);
    try expectNamedRowsOnceInOrder(rows.items, &.{ "new 1", "new 2", "new 3", "new 4", "new 5" });
}

/// Each of `named` is one of `rows`, once, in order.
fn expectNamedRowsOnceInOrder(rows: []const []u8, named: []const []const u8) !void {
    var next: usize = 0;
    for (rows) |row| {
        const text = std.mem.trim(u8, row, " ");
        for (named, 0..) |name, index| {
            if (!std.mem.eql(u8, text, name)) continue;
            errdefer std.debug.print("row {s} shown out of order or twice\n", .{name});
            try std.testing.expectEqual(next, index);
            next += 1;
        }
    }
    errdefer std.debug.print("rows shown {d} of {d}; scrollback and screen:\n", .{ next, named.len });
    errdefer for (rows) |row| std.debug.print("  [{s}]\n", .{row});
    try std.testing.expectEqual(named.len, next);
}

test "fresh session scrollback handoff releases pre-fx rows before the transcript" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(40, 12);
    defer probe.deinit();

    const pre_fx = "\x1b[1;1Hpre-fx first\r\npre-fx second";
    try h.vt.feed(pre_fx);
    try h.shell.shadow_vt.?.feed(pre_fx);
    try probe.feed(pre_fx);
    try h.shell.initViewport(&h.metrics, 5);
    try h.shell.writeTranscript(alloc, &h.metrics, "owned first\nowned second\nowned last\n", true);
    try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);
    try expectGridContains(&h, "pre-fx first");
    try expectGridContains(&h, "owned last");

    try h.shell.commitVisibleTranscriptBeforeFreshSession(alloc, &h.metrics, false);
    try capturePhysicalFrame(&h, &probe);
    try std.testing.expect(std.mem.find(u8, probe.history.items, "pre-fx first") != null);
    try std.testing.expect(std.mem.find(u8, probe.history.items, "owned last") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, probe.history.items, "owned last"));
}

test "fresh session handoff waits for an admitted resize" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "old session visible\n", true);
    try h.renderTranscriptFrame();
    try h.flush();
    const before = try h.file.length(io_mod.getIo());

    h.shell.render_requests.observeResizeSignal(100, 100);
    try std.testing.expectError(
        error.SessionScrollbackHandoffUnavailable,
        h.shell.commitVisibleTranscriptBeforeFreshSession(alloc, &h.metrics, false),
    );
    try std.testing.expectEqual(before, try h.file.length(io_mod.getIo()));
    try std.testing.expect(std.mem.find(u8, h.shell.notebook.transcript.items, "old session visible") != null);
}

test "partial fresh session scrollback handoff does not duplicate committed rows" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(40, 12);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "old first\nold second\nold third\n", true);
    try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);

    const PartialSink = struct {
        file: std.Io.File,
        writes: usize = 0,

        fn write(ctx: *anyopaque, _: *Metrics, bytes: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.writes += 1;
            const accepted = if (self.writes == 1)
                (std.mem.findScalar(u8, bytes, '\n') orelse return .{ .partial = .{ .accepted_bytes = 0, .err = error.TestMissingScroll } }) + 1
            else
                bytes.len;
            self.file.writeStreamingAll(io_mod.getIo(), bytes[0..accepted]) catch |err| {
                return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
            };
            return if (self.writes == 1)
                .{ .partial = .{ .accepted_bytes = accepted, .err = error.TestPartialFrame } }
            else
                .complete;
        }
    };
    var sink = PartialSink{ .file = h.file };
    h.shell.test_frame_sink = .{ .ctx = &sink, .write_frame = PartialSink.write };
    try std.testing.expectError(
        error.SessionScrollbackHandoffIncomplete,
        h.shell.commitVisibleTranscriptBeforeFreshSession(alloc, &h.metrics, false),
    );
    try capturePhysicalFrame(&h, &probe);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, probe.history.items, "old first"));
    try std.testing.expect(std.mem.find(u8, h.shell.notebook.transcript.items, "old third") != null);

    try std.testing.expect(h.shell.sessionScrollbackHandoffPending());
    h.shell.test_frame_sink = null;
    try h.shell.commitVisibleTranscriptBeforeFreshSession(alloc, &h.metrics, false);
    try capturePhysicalFrame(&h, &probe);
    try std.testing.expect(!h.shell.sessionScrollbackHandoffPending());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, probe.history.items, "old first"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, probe.history.items, "old third"));
}

test "a handoff that gives way after pushing rows leaves each row once in scrollback" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(40, 12);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "old first\nold second\nold third\n", true);
    try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);

    // The first frame of the handoff pushes one row into scrollback, then
    // the terminal stops taking bytes.
    const PartialSink = struct {
        file: std.Io.File,
        writes: usize = 0,

        fn write(ctx: *anyopaque, _: *Metrics, bytes: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.writes += 1;
            const accepted = if (self.writes == 1)
                (std.mem.findScalar(u8, bytes, '\n') orelse return .{ .partial = .{ .accepted_bytes = 0, .err = error.TestMissingScroll } }) + 1
            else
                bytes.len;
            self.file.writeStreamingAll(io_mod.getIo(), bytes[0..accepted]) catch |err| {
                return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
            };
            return if (self.writes == 1)
                .{ .partial = .{ .accepted_bytes = accepted, .err = error.TestPartialFrame } }
            else
                .complete;
        }
    };
    var sink = PartialSink{ .file = h.file };
    h.shell.test_frame_sink = .{ .ctx = &sink, .write_frame = PartialSink.write };
    try std.testing.expectError(
        error.SessionScrollbackHandoffIncomplete,
        h.shell.commitVisibleTranscriptBeforeFreshSession(alloc, &h.metrics, false),
    );
    h.shell.test_frame_sink = null;
    try capturePhysicalFrame(&h, &probe);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, probe.history.items, "old first"));
    try std.testing.expect(h.shell.sessionScrollbackHandoffPending());

    // A turn starts on the agent on screen: the handoff gives way, and the
    // terminal is cleared and printed again, as after a resize.
    h.shell.cancelSessionScrollbackHandoff("agent_busy");
    try h.shell.requestTerminalReset(&h.metrics);
    try h.shell.writeTranscript(alloc, &h.metrics, "turn output\n", true);
    try h.renderTranscriptFrame();
    const end = try h.file.length(std.testing.io);
    const reset_frame = try alloc.alloc(u8, @intCast(end - h.read_offset));
    defer alloc.free(reset_frame);
    _ = try h.file.readPositionalAll(std.testing.io, reset_frame, h.read_offset);
    // The probe keeps no scrollback of its own past a clear, so it drops
    // what the terminal drops.
    const clear_scrollback = "\x1b[3J";
    const cut = (std.mem.find(u8, reset_frame, clear_scrollback) orelse return error.TestExpectedScrollbackClear) + clear_scrollback.len;
    try probe.feed(reset_frame[0..cut]);
    probe.history.clearRetainingCapacity();
    try probe.feed(reset_frame[cut..]);
    try h.flush();

    // Once the agent is idle, the switch hands every row off again.
    try h.shell.commitVisibleTranscriptBeforeFreshSession(alloc, &h.metrics, false);
    try capturePhysicalFrame(&h, &probe);
    try std.testing.expect(!h.shell.sessionScrollbackHandoffPending());
    for ([_][]const u8{ "old first", "old second", "old third", "turn output" }) |row| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, probe.history.items, row));
    }
}

test "resizing after a partial session handoff cancels without clearing transcript" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "old session retained\n", true);
    try h.renderTranscriptFrame();
    try h.flush();

    h.shell.pending_session_scrollback_handoff = .{
        .remaining_rows = 1,
        .total_rows = 2,
        .terminal_cols = 40,
        .terminal_rows = 12,
    };
    h.shell.layout.cols = 39;
    try std.testing.expectError(
        error.SessionScrollbackHandoffGeometryChanged,
        h.shell.commitVisibleTranscriptBeforeFreshSession(alloc, &h.metrics, false),
    );
    h.shell.cancelSessionScrollbackHandoff("geometry_changed");
    try std.testing.expect(!h.shell.sessionScrollbackHandoffPending());
    try std.testing.expect(std.mem.find(u8, h.shell.notebook.transcript.items, "old session retained") != null);
    try std.testing.expect(h.shell.render_requests.hasReason(.footer));
}

test "failed fresh session scrollback handoff keeps the old transcript" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "old transcript still owned\n", true);
    try h.renderTranscriptFrame();
    try h.flush();

    const FailSink = struct {
        fn write(_: *anyopaque, _: *Metrics, _: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
            return .{ .partial = .{ .accepted_bytes = 0, .err = error.TestWriteFailure } };
        }
    };
    var sink_context: u8 = 0;
    h.shell.test_frame_sink = .{ .ctx = &sink_context, .write_frame = FailSink.write };
    try std.testing.expectError(
        error.TerminalSyncRecoveryFailed,
        h.shell.commitVisibleTranscriptBeforeFreshSession(alloc, &h.metrics, false),
    );
    try std.testing.expect(std.mem.find(u8, h.shell.notebook.transcript.items, "old transcript still owned") != null);
    try std.testing.expectEqual(@as(usize, 1), h.shell.notebook.entries.items.len);
}

/// Test-only physical eviction observer, including automatic wraps.
pub const PhysicalHistoryProbe = struct {
    grid: Grid,
    history: std.ArrayList(u8) = .empty,

    pub fn init(cols: u16, rows: u16) !PhysicalHistoryProbe {
        var grid = try Grid.init(std.testing.allocator, cols, rows);
        grid.defer_sync_updates = false;
        return .{ .grid = grid };
    }

    pub fn deinit(self: *PhysicalHistoryProbe) void {
        self.history.deinit(std.testing.allocator);
        self.grid.deinit();
    }

    pub fn feed(self: *PhysicalHistoryProbe, bytes: []const u8) !void {
        var top: std.ArrayList(u8) = .empty;
        defer top.deinit(std.testing.allocator);
        for (bytes) |byte| {
            top.clearRetainingCapacity();
            try self.grid.rowTextTrimmed(1, &top);
            var stats: vt_emulator.FeedStats = .{};
            try self.grid.feedWithStats(&.{byte}, &stats);
            if (stats.scroll_rows != 0) {
                try std.testing.expectEqual(@as(u16, 1), stats.scroll_rows);
                try std.testing.expectEqual(@as(u16, 1), self.grid.scroll_top);
                try std.testing.expectEqual(self.grid.rows, self.grid.scroll_bottom);
                try self.history.appendSlice(std.testing.allocator, top.items);
                try self.history.append(std.testing.allocator, '\n');
            }
        }
    }
};

fn capturePhysicalFrame(h: *Harness, probe: *PhysicalHistoryProbe) !void {
    const end = try h.file.length(std.testing.io);
    const bytes = try h.alloc.alloc(u8, @intCast(end - h.read_offset));
    defer h.alloc.free(bytes);
    try std.testing.expectEqual(bytes.len, try h.file.readPositionalAll(std.testing.io, bytes, h.read_offset));
    try probe.feed(bytes);
    try h.flush();
}

test "append pending wrap physical observer includes automatic eviction" {
    var probe = try PhysicalHistoryProbe.init(8, 4);
    defer probe.deinit();
    try probe.feed("A\r\nB\r\nC\r\n12345678");
    try std.testing.expect(probe.grid.pending_wrap);
    try probe.feed("X\r\nY\r\nZ\r\nW\r\n");
    try std.testing.expectEqualStrings("A\nB\nC\n12345678\nX\n", probe.history.items);
}

test "append pending wrap continuous recorded frames preserve published text" {
    const cases = [_]struct { old: []const u8, suffix: []const u8, history: []const u8 }{
        .{ .old = "12345678", .suffix = "X\nY\nZ\nW\n", .history = "A\nB\nC\n12345678\n" },
        .{ .old = "123456", .suffix = "X\nY\nZ\nW\n", .history = "A\nB\nC\n" },
        .{ .old = "12345678", .suffix = "\r\nX\nY\nZ\nW\n", .history = "A\nB\nC\n12345678\n" },
    };
    for (cases) |case| {
        var h = try Harness.init(std.testing.allocator, 8, 8, 4);
        defer h.deinit();
        var probe = try PhysicalHistoryProbe.init(8, 8);
        defer probe.deinit();
        try h.shell.initViewport(&h.metrics, 1);
        try h.shell.writeTranscriptBytes(h.alloc, &h.metrics, "A\nB\nC\n", true);
        try h.shell.writeTranscriptBytes(h.alloc, &h.metrics, case.old, true);
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
        try expectGridContains(&h, case.old);
        try std.testing.expectEqualStrings("", probe.history.items);
        try h.shell.writeTranscriptBytes(h.alloc, &h.metrics, case.suffix, true);
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
        try std.testing.expectEqualStrings(case.history, probe.history.items);
        try h.shell.writeTranscriptBytes(h.alloc, &h.metrics, "later\ninput\nproof\n", true);
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
        try std.testing.expect(std.mem.startsWith(u8, probe.history.items, case.history));
        try std.testing.expect(std.mem.find(u8, probe.history.items, "1234567X") == null);
        try std.testing.expectEqual(render_engine.terminal_diff.ShadowCommitState.committed, h.last_frame.shadow_state);
    }
}

test "append pending wrap repeated recorded continuations retain every old margin" {
    var h = try Harness.init(std.testing.allocator, 8, 8, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(8, 8);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscriptBytes(h.alloc, &h.metrics, "A\nB\nC\n12345678", true);
    try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);
    const expected = "A\nB\nC\n12345678\n" ++ text_utils.repeat("X\nY\nZ\n12345678\n", 3);
    for (0..4) |i| {
        try h.shell.writeTranscriptBytes(h.alloc, &h.metrics, "X\nY\nZ\n12345678", true);
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
        try std.testing.expectEqualStrings(expected[0 .. "A\nB\nC\n12345678\n".len + i * "X\nY\nZ\n12345678\n".len], probe.history.items);
        try expectGridContains(&h, "12345678");
    }
}

test "an installed flow of soft wrapped rows with a pending wrap writes each row once" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 8, 8, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(8, 8);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    var flow: std.ArrayList(u8) = .empty;
    defer flow.deinit(alloc);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..300) |i| {
        var row: [8]u8 = undefined;
        const text = try std.mem.print(&row, "{d:0>8}", .{i});
        try flow.appendSlice(alloc, text);
        if (i < 296) {
            try expected.appendSlice(alloc, text);
            try expected.append(alloc, '\n');
        }
    }
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, flow.items, .unknown_raw);
    var installed = try h.shell.prepareTranscriptSource(alloc, null);
    errdefer installed.deinit(alloc);
    try installed.ensureLineIndex(alloc);
    h.shell.adoptInstalledFlowSource(alloc, installed);
    var frames: usize = 0;
    while (frames < 10) : (frames += 1) {
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
        if (h.shell.transcriptCommitDiagnostic().state == .stable and !h.shell.historyCatchupPending()) break;
    }
    try std.testing.expect(frames > 0 and frames < 10);
    try std.testing.expectEqualStrings(expected.items, probe.history.items);
    try expectGridContains(&h, "00000299");
}

test "recorded tool rows enter physical history when the viewport advances" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 12, 4);
    defer h.deinit();
    const entry_id = try h.shell.appendRawTranscriptEntryClassified(alloc, "● Wrote receipt.txt\n", .tool_status);
    try h.shell.attachHistoricalToolDetailWithLifecycle(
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
        .{ .turn_id = 2, .call_id = "saved-write" },
    );
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "Saved response\n", .unknown_raw);
    try h.renderTranscriptFrame();
    try h.flush();
    try expectGridContains(&h, "Wrote receipt.txt");
    try expectGridContains(&h, "Saved response");

    var committed_rows: usize = 0;
    for (0..16) |i| {
        var buf: [48]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "Continuation row {d}\n", .{i}), .unknown_raw);
        try h.renderTranscriptFrame();
        try h.flush();
        committed_rows += h.last_frame.committed_scroll_rows;
        try std.testing.expect(h.last_frame.transcript_history_floor_respected);
    }
    try expectGridContains(&h, "Continuation row 15");
    try std.testing.expect(committed_rows > 0);
    const anchor = h.shell.transcript_commit_state.stable;
    try std.testing.expectEqual(anchor.visual_offset, anchor.history_visual_offset);
}

fn captureRetentionFrame(h: *Harness, probe: *PhysicalHistoryProbe) !void {
    try capturePhysicalFrame(h, probe);
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(h.alloc);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(h.alloc);
    for (1..@as(usize, h.vt.rows) + 1) |r| {
        row.clearRetainingCapacity();
        expected.clearRetainingCapacity();
        try probe.grid.rowTextTrimmed(@intCast(r), &row);
        try h.vt.rowTextTrimmed(@intCast(r), &expected);
        try std.testing.expectEqualStrings(expected.items, row.items);
    }
    try std.testing.expectEqual(h.vt.cursor_row, probe.grid.cursor_row);
    try std.testing.expectEqual(h.vt.cursor_col, probe.grid.cursor_col);
}

fn expectRetentionRows(self: *PhysicalHistoryProbe, h: *Harness, count: usize) !void {
    const grid = try captureTrimmedGrid(h, h.alloc);
    defer h.alloc.free(grid);
    const full = try std.mem.concat(h.alloc, u8, &.{ self.history.items, grid });
    defer h.alloc.free(full);
    var previous: usize = 0;
    for (0..count) |id| {
        var buffer: [32]u8 = undefined;
        const marker = try std.mem.print(&buffer, "ROW_{d:0>4}", .{id});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, full, marker));
        const position = std.mem.find(u8, full, marker).?;
        try std.testing.expect(position >= previous);
        previous = position;
    }
}
fn paintRetentionFrame(h: *Harness, probe: *PhysicalHistoryProbe, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt) !void {
    for (0..3) |_| {
        try renderTestFooter(h, input, approval, &h.frame_redraw);
        try captureRetentionFrame(h, probe);
    }
}

fn retentionRow(alloc: Allocator, id: usize) ![]u8 {
    return alloc.print("ROW_{d:0>4} immutable sentinel\n", .{id});
}

fn expectDroppedPrefixPreservesHistory(retention: bool) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 168, 75, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var input: InputRuntime = .{};
    defer input.deinit(alloc);
    var approval: approval_prompt.ApprovalPrompt = .{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    h.frame_redraw = true;
    try paintRetentionFrame(&h, &probe, &input, &approval);
    var old_id: ?u32 = null;
    for (0..120) |id| {
        const text = try retentionRow(alloc, id);
        defer alloc.free(text);
        const entry_id = try h.shell.streamAssistantChunk(alloc, &h.metrics, text);
        if (old_id) |expected| try std.testing.expectEqual(expected, entry_id) else old_id = entry_id;
        if (id % 4 == 3 or id == 0) try paintRetentionFrame(&h, &probe, &input, &approval);
        if (id == 0) try expectGridContains(&h, "ROW_0000");
    }
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "\n", .unknown_raw);
    for (120..240) |id| {
        const text = try retentionRow(alloc, id);
        defer alloc.free(text);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, text, .unknown_raw);
        if (id % 4 == 3) try paintRetentionFrame(&h, &probe, &input, &approval);
    }
    try paintRetentionFrame(&h, &probe, &input, &approval);
    try expectRetentionRows(&probe, &h, 240);
    try std.testing.expect(std.mem.find(u8, probe.history.items, "ROW_0000") != null);
    const published = try alloc.dupe(u8, probe.history.items);
    defer alloc.free(published);
    const append = try retentionRow(alloc, 240);
    defer alloc.free(append);
    try std.testing.expectEqual(@as(u32, 288), h.shell.transcriptCommitDiagnostic().history_visual_offset);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, append);
    if (retention) {
        // The transcript window drops the oldest entry, already in terminal
        // history; its physical rows stay and the anchor rebases.
        try std.testing.expect(try @import("transcript/store.zig").dropEntriesAtomic(&h.shell, alloc, &.{old_id.?}));
        const rebased = h.shell.transcriptCommitDiagnostic();
        try std.testing.expectEqual(@as(u32, 167), rebased.history_visual_offset);
        try std.testing.expectEqual(@as(u32, 167), rebased.visual_offset);
    }
    try std.testing.expectEqual(!retention, transcript_store.lookupAssistantSegments(&h.shell, old_id.?) != null);
    try paintRetentionFrame(&h, &probe, &input, &approval);
    try expectRetentionRows(&probe, &h, 241);
    try expectGridContains(&h, "ROW_0240");
    for (241..331) |id| {
        const text = try retentionRow(alloc, id);
        defer alloc.free(text);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, text, .unknown_raw);
        if (id % 4 == 2) try paintRetentionFrame(&h, &probe, &input, &approval);
    }
    try paintRetentionFrame(&h, &probe, &input, &approval);
    try expectRetentionRows(&probe, &h, 331);
    try std.testing.expect(std.mem.startsWith(u8, probe.history.items, published));
    try std.testing.expectEqual(@as(u16, 73), h.vt.cursor_row);
}

test "a dropped prefix preserves physical rows control" {
    try expectDroppedPrefixPreservesHistory(false);
}

test "a dropped prefix preserves physical rows" {
    try expectDroppedPrefixPreservesHistory(true);
}

test "a dropped prefix keeps an unpainted paragraph identity control" {
    try expectDroppedPrefixUnpaintedIdentity(false);
}

test "a dropped prefix keeps an unpainted paragraph reflow physical append identity" {
    try expectDroppedPrefixUnpaintedIdentity(true);
}

fn expectDroppedPrefixUnpaintedIdentity(reflow: bool) !void {
    const alloc = std.testing.allocator;
    const cols: u16 = if (reflow) 18 else 22;
    var h = try Harness.init(alloc, cols, 12, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(cols, 12);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    const old_id = try h.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("old\n", 20), .unknown_raw);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, if (reflow) "alpha beta gamma delta" else "alpha beta gamma");
    try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);
    try expectGridContains(&h, if (reflow) "gamma delta" else "alpha beta gamma");
    const committed = try alloc.dupe(u8, h.shell.transcript_commit_state.stable.flow);
    defer alloc.free(committed);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, if (reflow) " epsilon" else " delta epsilon");
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "\nzeta\n");
    // The transcript window drops the oldest entry; the rebase must not label
    // an unpainted reflow as the physical endpoint.
    try std.testing.expect(try @import("transcript/store.zig").dropEntriesAtomic(&h.shell, alloc, &.{old_id}));
    const anchor = h.shell.transcript_commit_state.stable;
    try std.testing.expect(std.mem.endsWith(u8, committed, anchor.flow));
    try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "eta\ntheta\niota\nkappa\nlambda\nmu\n");
    for (0..3) |_| {
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
    }
    const grid = try captureTrimmedGrid(&h, alloc);
    defer alloc.free(grid);
    const full = try std.mem.concat(alloc, u8, &.{ probe.history.items, grid });
    defer alloc.free(full);
    var last: usize = 0;
    for ([_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota", "kappa", "lambda", "mu" }) |word| {
        // eta also occurs inside zeta/theta; use token boundaries below.
        var tokens = std.mem.tokenizeAny(u8, full, " \n\r");
        var count: usize = 0;
        while (tokens.next()) |token| if (std.mem.eql(u8, token, word)) {
            count += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), count);
        const position = std.mem.findPos(u8, full, last, word) orelse return error.TestUnexpectedResult;
        try std.testing.expect(position >= last);
        last = position + word.len;
    }
}

test "a dropped soft wrapped entry preserves the next physical rows" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 12, 12, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(12, 12);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    const retired_id = try h.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("abcdefghijkl", 10), .unknown_raw);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "KEEP00000001KEEP00000002KEEP00000003", .unknown_raw);
    try h.renderTranscriptFrame();
    // The first frame owes the rows above its view; later frames write them.
    while (h.shell.historyCatchupPending()) try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);
    const old_history = h.shell.transcriptCommitDiagnostic().history_visual_offset;
    try std.testing.expect(old_history > 0 and old_history < 10);
    const before_grid = try captureTrimmedGrid(&h, alloc);
    defer alloc.free(before_grid);
    const before_full = try std.mem.concat(alloc, u8, &.{ probe.history.items, before_grid });
    defer alloc.free(before_full);
    const published_old_rows = std.mem.count(u8, before_full, "abcdefghijkl");
    try std.testing.expect(published_old_rows > 0);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "tail\n");
    // The transcript window drops the soft-wrapped entry; its published rows stay.
    try std.testing.expect(try @import("transcript/store.zig").dropEntriesAtomic(&h.shell, alloc, &.{retired_id}));
    try std.testing.expectEqual(old_history, h.shell.transcriptCommitDiagnostic().history_visual_offset);
    try std.testing.expect(std.mem.findScalar(u32, h.shell.committedRetentionIdentity().?.publication_entries, retired_id) != null);
    try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, text_utils.repeat("next\n", 12));
    for (0..3) |_| {
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
    }
    const grid = try captureTrimmedGrid(&h, alloc);
    defer alloc.free(grid);
    const full = try std.mem.concat(alloc, u8, &.{ probe.history.items, grid });
    defer alloc.free(full);
    for ([_][]const u8{ "KEEP00000001", "KEEP00000002", "KEEP00000003" }) |marker| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, full, marker));
    }
    try std.testing.expectEqual(published_old_rows, std.mem.count(u8, full, "abcdefghijkl"));
    try std.testing.expect(std.mem.findScalar(u32, h.shell.committedRetentionIdentity().?.publication_entries, retired_id) == null);
}

test "a dropped compact group child preserves surviving physical children" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 12, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(60, 12);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    h.shell.collapse_tool_calls = false;
    for (0..16) |index| {
        const text = try alloc.print("● CHILD_{d:0>4}\n", .{index});
        defer alloc.free(text);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, text, .tool_status);
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
    }
    try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);
    const initial_grid = try captureTrimmedGrid(&h, alloc);
    defer alloc.free(initial_grid);
    const initial_full = try std.mem.concat(alloc, u8, &.{ probe.history.items, initial_grid });
    defer alloc.free(initial_full);
    for (0..16) |index| {
        const marker = try alloc.print("CHILD_{d:0>4}", .{index});
        defer alloc.free(marker);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, initial_full, marker));
    }
    const history = h.shell.transcriptCommitDiagnostic().history_visual_offset;
    try std.testing.expect(history > 2 and history < 16);
    const first_id = h.shell.notebook.entries.items[0].id();
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "after\n");
    // The transcript window drops the group's first child.
    try std.testing.expect(try @import("transcript/store.zig").dropEntriesAtomic(&h.shell, alloc, &.{first_id}));
    try std.testing.expect(h.shell.notebook.entries.items[0].id() != first_id);
    try std.testing.expectEqual(history - 1, h.shell.transcriptCommitDiagnostic().history_visual_offset);
    try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, text_utils.repeat("later\n", 16));
    for (0..3) |_| {
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
    }
    const grid = try captureTrimmedGrid(&h, alloc);
    defer alloc.free(grid);
    const full = try std.mem.concat(alloc, u8, &.{ probe.history.items, grid });
    defer alloc.free(full);
    var last: usize = 0;
    for (0..16) |index| {
        const marker = try alloc.print("CHILD_{d:0>4}", .{index});
        defer alloc.free(marker);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, full, marker));
        const position = std.mem.find(u8, full, marker).?;
        try std.testing.expect(position >= last);
        last = position;
    }
}

fn expectDroppedPrefixPreservesToolProjection(collapsed: bool) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 12, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(60, 12);
    defer probe.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    h.shell.collapse_tool_calls = collapsed;
    const prefix_id = try h.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("PRUNE\n", 20), .unknown_raw);
    try h.renderTranscriptFrame();
    try capturePhysicalFrame(&h, &probe);
    for ([_][]const u8{ "● CHILD_ONE\n", "● CHILD_TWO\n", "● CHILD_THREE\n" }) |text| {
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, text, .tool_status);
    }
    for (0..24) |id| {
        const text = try retentionRow(alloc, id);
        defer alloc.free(text);
        _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, text);
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
    }
    try expectRetentionRows(&probe, &h, 24);
    try std.testing.expect(h.shell.transcriptCommitDiagnostic().history_visual_offset > 21);
    const append = try retentionRow(alloc, 24);
    defer alloc.free(append);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, append);
    // The transcript window drops the prefix entry before the tool group.
    try std.testing.expect(try @import("transcript/store.zig").dropEntriesAtomic(&h.shell, alloc, &.{prefix_id}));
    try std.testing.expect(h.shell.notebook.entries.items[0].id() != prefix_id);
    for (0..3) |_| {
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
    }
    try expectRetentionRows(&probe, &h, 25);
    for (25..40) |id| {
        const text = try retentionRow(alloc, id);
        defer alloc.free(text);
        _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, text);
        try h.renderTranscriptFrame();
        try capturePhysicalFrame(&h, &probe);
    }
    try expectRetentionRows(&probe, &h, 40);
    const grid = try captureTrimmedGrid(&h, alloc);
    defer alloc.free(grid);
    const full = try std.mem.concat(alloc, u8, &.{ probe.history.items, grid });
    defer alloc.free(full);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, full, "3 tool calls"));
    for ([_][]const u8{ "CHILD_ONE", "CHILD_TWO", "CHILD_THREE" }) |marker| {
        try std.testing.expectEqual(@as(usize, if (collapsed) 0 else 1), std.mem.count(u8, full, marker));
        try std.testing.expectEqual(!collapsed, std.mem.find(u8, h.shell.transcript_commit_state.stable.flow, marker) != null);
    }
}

test "a dropped prefix preserves collapsed tool projection rows" {
    try expectDroppedPrefixPreservesToolProjection(true);
}

test "a dropped prefix preserves expanded tool projection rows" {
    try expectDroppedPrefixPreservesToolProjection(false);
}

test "command tool rows reproject frozen phrases across lifecycle states" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 200, 30, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);

    // A 152-byte command: past the 120-byte compact activity bound, so its
    // status phrases carry the frozen "..." marker at generation time.
    const command = "printf '" ++ text_utils.repeat("x", 60) ++ "' && sleep 1 && printf '" ++ text_utils.repeat("y", 60) ++ "'";
    const frozen_command = command[0..117] ++ "...";
    const full_tail = text_utils.repeat("y", 60);
    // A long command shows its steps in short form; Ctrl+O keeps it whole.
    const short = "printf, sleep, printf";

    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "cmd-live" };
    const args_json = try alloc.print("{{\"command\":{f}}}", .{std.json.fmt(command, .{})});
    defer alloc.free(args_json);
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = args_json,
    } });
    // Start-time metadata store, mirroring the worker callback: the full
    // reflow-bound command plus the predicted completed label.
    try h.shell.setToolCommandMetadata(alloc, id, command, "Ran");
    // The active status phrase is generated at the compact bound.
    _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{
        .id = id,
        .text = "● Running " ++ frozen_command,
    } });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    // The active row drops the frozen phrase and keeps its own label.
    try expectGridContains(&h, "Running " ++ short);
    try expectGridNotContains(&h, frozen_command);

    // Settled success: the frozen "Ran" phrase reclips the same way.
    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran " ++ frozen_command },
    } });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectGridContains(&h, "Ran " ++ short);
    try expectGridNotContains(&h, frozen_command);

    // Settled with a nonzero exit: the settled label carries the exit code,
    // which the start-time predicted label ("Ran") cannot know.
    const failed_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "cmd-failed" };
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = failed_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = args_json,
    } });
    try h.shell.setToolCommandMetadata(alloc, failed_id, command, "Ran");
    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = failed_id,
        .outcome = .{ .kind = .completed, .summary = "Exited 1 " ++ frozen_command },
    } });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectGridContains(&h, "Exited 1 " ++ short);
    try expectGridNotContains(&h, frozen_command);

    // The rows keep the short form through a resize, and the full command
    // never returns to the main view.
    try h.driveResize(90, 30, 4, true);
    try expectGridNotContains(&h, full_tail);
    try h.driveResize(200, 30, 4, true);
    try expectGridContains(&h, "Exited 1 " ++ short);
    try expectGridNotContains(&h, full_tail);
}

test "full transcript shows terminal session launch commands in full across widths" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 30, 4);
    defer h.deinit();

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);

    // `interact` has no command argument: the session's launch command is
    // known only through the stored command display, and the status phrase
    // was frozen at the compact activity bound.
    const launch = "cd . && python3 - <<'PYEOF' import pathlib led = pathlib.Path(\"docs/workflows/ledger.md\"); " ++
        "s = led.read_text() old = \"Fixed in draft (b226cd28e,\" assert old in s LAUNCH_COMMAND_TAIL";
    const frozen = launch[0..100] ++ "...";
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "observe-session" };
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-922\"}",
    } });
    try h.shell.setToolCommandMetadata(alloc, id, launch, "Observed");
    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Observed " ++ frozen },
    } });
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    // The main view still trails a row that does not fit. The check came
    // back while the command runs on, so its row still waits for it.
    try expectGridContains(&h, "Waiting for python3");
    try expectGridNotContains(&h, "Observed");
    try expectGridNotContains(&h, "LAUNCH_COMMAND_TAIL");

    // Ctrl+O shows the whole launch command at every width.
    try std.testing.expect(h.shell.setTranscriptPresentationDepth(.full));
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    try expectGridContains(&h, "Observed cd . && python3");
    try expectGridContains(&h, "LAUNCH_COMMAND_TAIL");
    try expectGridContains(&h, "session_id: shell-922");
    try expectGridNotContains(&h, "…");
    try h.driveResize(60, 30, 4, true);
    try expectGridContains(&h, "LAUNCH_COMMAND_TAIL");
    try expectGridNotContains(&h, "…");
    try h.driveResize(140, 30, 4, true);
    try expectGridContains(&h, "LAUNCH_COMMAND_TAIL");

    // Leaving Ctrl+O restores the trailing main view.
    try std.testing.expect(h.shell.setTranscriptPresentationDepth(.inline_mode));
    try h.driveResize(100, 30, 4, true);
    try expectGridContains(&h, "Waiting for python3");
    try expectGridNotContains(&h, "LAUNCH_COMMAND_TAIL");
}

fn renderToolRows(h: *Harness, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt) !void {
    h.frame_redraw = true;
    try renderTestFooter(h, input, approval, &h.frame_redraw);
    try h.flush();
}

const CompactCall = struct {
    tool: []const u8,
    kind: types.ToolActivityKind,
    args: []const u8,
    progress: []const u8,
    summary: []const u8,
    outcome: types.ToolOutcomeKind = .completed,
};

fn paintCompactGroup(h: *Harness, minimum: usize) !usize {
    try h.renderTranscriptFrame();
    try h.flush();
    const grid = try captureTrimmedGrid(h, h.alloc);
    defer h.alloc.free(grid);
    var lines = std.mem.splitScalar(u8, grid, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        const text = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, text, "● ") or std.mem.startsWith(u8, text, "├ ") or std.mem.startsWith(u8, text, "└ ")) count += 1;
    }
    errdefer std.debug.print("tool group: {d} -> {d}\n{s}\n", .{ minimum, count, grid });
    try std.testing.expect(count >= minimum);
    return count;
}

fn checkCompactGroup(cols: u16, calls: []const CompactCall, parallel: bool, expected: usize, marker: []const u8) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, cols, 15, 3);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f" };
    var height: usize = 1;
    for (calls, 0..) |call, i| {
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = ids[i] };
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 1 },
            .reconciles_provisional_call_id = null,
            .tool_name = call.tool,
            .activity_kind = call.kind,
            .arguments_json = call.args,
        } });
        if (call.kind == .command) try h.shell.setToolCommandMetadata(alloc, id, call.summary["Ran ".len..], "Ran");
        _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = call.progress } });
        height = try paintCompactGroup(&h, height);
        if (!parallel) {
            _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = id, .outcome = .{ .kind = call.outcome, .summary = call.summary } } });
            height = try paintCompactGroup(&h, height);
        }
    }
    if (parallel) for (0..calls.len) |index| {
        const i = calls.len - 1 - index;
        _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = .{ .turn_id = 1, .call_id = ids[i] },
            .outcome = .{ .kind = calls[i].outcome, .summary = calls[i].summary },
        } });
        height = try paintCompactGroup(&h, height);
    };
    try std.testing.expectEqual(expected, height);
    try expectGridContains(&h, marker);
    try h.driveResize(80, 18, 3, true);
    try std.testing.expectEqual(expected, try paintCompactGroup(&h, height));
    try expectGridContains(&h, marker);
}

test "compact tool rows survive the handoff from streamed input to execution" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 92, 15, 3);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    try applyCompletedReadForGroupFinalityResizeTest(&h, 1, "read", group);
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "search" };
    const args = "{\"pattern\":\"needle\"}";
    _ = try h.shell.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .presentation_group_id = group,
        .tool_name = "grep_files",
        .activity_kind = .read,
        .arguments_json = args,
    } });
    _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = "● Searching needle" } });
    _ = try paintCompactGroup(&h, 3);
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "grep_files",
        .activity_kind = .read,
        .arguments_json = args,
    } });
    _ = try paintCompactGroup(&h, 3);
    try expectGridContains(&h, "└ Searching needle");
    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = id, .outcome = .{ .kind = .deferred, .summary = "Reading project instructions before continuing: needle" } } });
    _ = try paintCompactGroup(&h, 3);
    try expectGridContains(&h, "Reading project instructions");
}

test "a second read shares the first row through preparation, execution and redraw" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 40, 80, 155 }) |cols| {
        var h = try Harness.init(alloc, cols, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);
        const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
        const calls = [_]CompactCall{
            .{ .tool = "read_file", .kind = .read, .args = "{\"path\":\"one.md\"}", .progress = "● Preparing to read one.md", .summary = "Read one.md" },
            .{ .tool = "grep_files", .kind = .read, .args = "{\"pattern\":\"needle\"}", .progress = "● Preparing to search needle", .summary = "Searched needle" },
            .{ .tool = "read_file", .kind = .read, .args = "{\"path\":\"界é.md\"}", .progress = "● Preparing to read 界é.md", .summary = "Read 界é.md" },
        };
        const ids = [_][]const u8{ "read-1", "search", "read-2" };
        for (calls, ids) |call, call_id| {
            const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = call_id };
            _ = try h.shell.applyToolLifecycle(alloc, .{ .provisional = .{
                .id = id,
                .presentation_group_id = group,
                .tool_name = call.tool,
                .activity_kind = call.kind,
                .arguments_json = call.args,
            } });
            if (!std.mem.eql(u8, call_id, "search")) _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = call.progress } });
        }
        try std.testing.expectEqual(@as(usize, 3), try paintCompactGroup(&h, 3));
        const read = try findRowContaining(&h, "├ Preparing to read one.md, 界é.md");
        for (calls, ids) |call, call_id| {
            const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = call_id };
            _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = id,
                .presentation_group_id = group,
                .reconciles_provisional_call_id = null,
                .tool_name = call.tool,
                .activity_kind = call.kind,
                .arguments_json = call.args,
            } });
            try std.testing.expectEqual(@as(usize, 3), try paintCompactGroup(&h, 3));
            if (std.mem.eql(u8, call_id, "search")) try expectGridContains(&h, "└ Preparing to search");
            _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = id, .outcome = .{ .kind = .completed, .summary = call.summary } } });
            try std.testing.expectEqual(@as(usize, 3), try paintCompactGroup(&h, 3));
            try std.testing.expectEqual(read, try findRowContaining(&h, "界é.md"));
        }
        try h.driveResize(64, 24, 4, true);
        try h.driveResize(cols, 24, 4, true);
        try expectGridContains(&h, "├ Read one.md, 界é.md");
        try expectGridContains(&h, "└ Searched needle");
    }
}

test "edits finishing in any order keep their line next to the read and count only finished changes" {
    const alloc = std.testing.allocator;
    const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    const ids = [_][]const u8{ "edit-1", "edit-2", "edit-3" };
    const args = "{\"path\":\"界é.ts\"}";
    const orders = [_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
    for ([_]u16{ 44, 80, 156 }) |cols| for (orders) |order| {
        var h = try Harness.init(alloc, cols, 16, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);
        try applyCompletedReadForGroupFinalityResizeTest(&h, 1, "read", group);
        for (ids) |call_id| {
            const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = call_id };
            _ = try h.shell.applyToolLifecycle(alloc, .{ .provisional = .{
                .id = id,
                .presentation_group_id = group,
                .tool_name = "edit_file",
                .activity_kind = .edit,
                .arguments_json = args,
            } });
            _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = "● Writing an edit for 界é.ts" } });
            try expectEditFrame(&h, 0);
        }
        for (order, 0..) |i, done| {
            errdefer std.debug.print("cols={d}, order={any}, done={d}\n", .{ cols, order, done });
            const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = ids[i] };
            _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = id,
                .presentation_group_id = group,
                .reconciles_provisional_call_id = null,
                .tool_name = "edit_file",
                .activity_kind = .edit,
                .arguments_json = args,
            } });
            _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = "● Editing 界é.ts" } });
            try expectEditFrame(&h, done);
            _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = id, .outcome = .{ .kind = .completed, .summary = "Edited 界é.ts +1/-1" } } });
            try expectEditFrame(&h, done + 1);
            try h.driveResize(if (done == 1) cols else 54, 19, 4, true);
            try expectEditFrame(&h, done + 1);
        }
    };
}

fn expectEditFrame(h: *Harness, done: usize) !void {
    try std.testing.expectEqual(@as(usize, 3), try paintCompactGroup(h, 3));
    const grid = try captureTrimmedGrid(h, h.alloc);
    defer h.alloc.free(grid);
    errdefer std.debug.print("{s}\n", .{grid});
    const read = try findRowContaining(h, "├ Read");
    try std.testing.expectEqual(read + 1, try findRowContaining(h, "界é.ts"));
    const counts = [_][]const u8{ "", "+1/-1", "+2/-2", "+3/-3" };
    if (done > 0) try std.testing.expect(std.mem.find(u8, grid, counts[done]) != null);
    if (done < 3) {
        try std.testing.expect(std.mem.find(u8, grid, "└ Edited") == null);
        try std.testing.expect(std.mem.find(u8, grid, "└ Writing") != null or std.mem.find(u8, grid, "└ Editing") != null);
    } else try expectGridContains(h, "└ Edited 界é.ts +3/-3 · 3 edits");
}

test "compact tool rows keep the failed search beside the third and fourth matches" {
    for ([_]u16{ 40, 92, 160 }) |cols| {
        const search = CompactCall{ .tool = "grep_files", .kind = .read, .args = "{\"pattern\":\"界é\"}", .progress = "● Searching 界é", .summary = "Searched 界é" };
        const glob = CompactCall{ .tool = "glob_files", .kind = .list, .args = "{\"pattern\":\"*.txt\"}", .progress = "● Matching *.txt", .summary = "Matched *.txt" };
        for ([_]CompactCall{ search, glob }) |call| {
            var failed = call;
            failed.summary = "Failed to search";
            failed.outcome = .failed;
            try checkCompactGroup(cols, &.{ call, call, failed, call, failed, call }, false, 4, "×4");
        }
    }
}

test "compact tool rows keep one row per parallel lookup in call order" {
    const lookup = CompactCall{ .tool = "toolbox", .kind = .open, .args = "{\"open\":\"monitor\"}", .progress = "● Loading monitor tool", .summary = "Loaded monitor tool" };
    const search = CompactCall{ .tool = "toolbox", .kind = .read, .args = "{\"search\":\"monitor\"}", .progress = "● Searching skills and tools for monitor", .summary = "Searched skills and tools for monitor" };
    const web = CompactCall{ .tool = "exa_search", .kind = .read, .args = "{\"query\":\"help\"}", .progress = "● Searching help", .summary = "Searched help" };
    const history = CompactCall{ .tool = "read_tool_result", .kind = .read, .args = "{\"search\":[\"hello\"]}", .progress = "● Searching earlier conversation", .summary = "Searched earlier conversation" };
    for ([_]CompactCall{ lookup, search, web, history }) |call| {
        try checkCompactGroup(92, &.{ call, call, call, call }, true, 5, "└ ");
    }
}

test "compact tool rows keep the detail of a subagent when its next status has none" {
    const status = CompactCall{ .tool = "subagent", .kind = .subagent, .args = "{\"action\":\"status\"}", .progress = "● Checking agents", .summary = "Checked agents" };
    var detailed = status;
    detailed.summary = "Checked agents\n  scout · working";
    try checkCompactGroup(92, &.{ detailed, status }, false, 3, "scout · working");
}

test "compact tool rows keep failed edits after another edit lands" {
    const change = CompactCall{ .tool = "edit_file", .kind = .edit, .args = "{\"path\":\"a.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}", .progress = "● Editing a.txt", .summary = "Edited a.txt +1/-1" };
    var failed = change;
    failed.outcome = .failed;
    failed.summary = "Failed a.txt";
    try checkCompactGroup(92, &.{ change, failed, change }, false, 3, "2 edits");
}

test "compact tool rows keep a second sequence in call order after a read" {
    const pwd = CompactCall{ .tool = "shell", .kind = .command, .args = "{\"action\":\"run\",\"command\":\"pwd\"}", .progress = "● Running pwd", .summary = "Ran pwd" };
    const list = CompactCall{ .tool = "shell", .kind = .command, .args = "{\"action\":\"run\",\"command\":\"ls\"}", .progress = "● Running ls", .summary = "Ran ls" };
    const read = CompactCall{ .tool = "read_file", .kind = .read, .args = "{\"path\":\"a.txt\"}", .progress = "● Reading a.txt", .summary = "Read a.txt" };
    // The group stays open, so its last row still says Running; all 5 calls keep their own rows.
    try checkCompactGroup(92, &.{ pwd, list, read, pwd, list }, false, 6, "└ Running ls");
}

test "a command group holds its check mark until the reply shows, also from the assistant tail" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 92, 15, 3);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "printf-1" };
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf one\"}",
    } });
    try h.shell.setToolCommandMetadata(alloc, id, "printf one", "Ran");
    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = id, .outcome = .{ .kind = .completed, .summary = "Ran printf one" } } });
    // The command ended while fx waits for the model, which may add the next
    // call to the row.
    _ = try paintCompactGroup(&h, 1);
    try expectGridContains(&h, "● Running printf one");
    try expectGridNotContains(&h, "✓");

    // The reply's first words show from the assistant tail before they join
    // the transcript: the group is closed.
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("The check passed.\n") }};
    transcript_store.setAssistantTail(&h.shell, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    _ = try paintCompactGroup(&h, 1);
    try expectGridContains(&h, "● Ran printf one ✓");
    try expectGridContains(&h, "The check passed.");
}

/// Runs `printf one` as the only call of a live group, with its output.
fn runLiveGroupedPrintf(h: *Harness) !void {
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "printf-1" };
    _ = try h.shell.applyToolLifecycle(h.alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 1 },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf one\"}",
    } });
    try h.shell.setToolCommandMetadata(h.alloc, id, "printf one", "Ran");
    try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, commandOutputStyles(), .stdout, "one\n", true);
    _ = try h.shell.applyToolLifecycle(h.alloc, .{ .terminal = .{ .id = id, .outcome = .{ .kind = .completed, .summary = "Ran printf one" } } });
}

fn showReplyTail(h: *Harness) !void {
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("The check passed.\n") }};
    transcript_store.setAssistantTail(&h.shell, h.alloc, try transcript_store.tailEntriesFromEvents(h.alloc, &events));
}

test "a subagent's report after a live command group leaves the reply from the assistant tail to close it" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 92, 15, 3);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try runLiveGroupedPrintf(&h);
    // Core groups no report, so the group may still take the model's next
    // call.
    const report_call: types.ToolCall = .{ .id = "", .name = "subagent", .arguments_json = "{}" };
    const report_result: types.PersistedToolResult = .{
        .tool_call_id = @constCast(""),
        .tool_name = @constCast("subagent"),
        .status = .success,
        .output = @constCast("Reviewed."),
        .output_bytes = 9,
        .stored_output_bytes = 9,
    };
    const report_id = try h.shell.writeCompletedToolStatusReturningEntryId(alloc, &h.metrics, .completed, "reviewer completed · Reviewed.", true);
    try h.shell.attachSubagentReportDetail(alloc, report_id, report_call, report_result, false);
    _ = try paintCompactGroup(&h, 1);
    try expectGridContains(&h, "● Running printf one");
    try expectGridNotContains(&h, "✓");

    try showReplyTail(&h);
    _ = try paintCompactGroup(&h, 1);
    try expectGridContains(&h, "● Ran printf one ✓");
    try expectGridContains(&h, "The check passed.");
}

test "a late output append keeps the shown reply and the completed command mark" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 92, 15, 3);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try runLiveGroupedPrintf(&h);
    try showReplyTail(&h);
    _ = try paintCompactGroup(&h, 1);
    try expectGridContains(&h, "● Ran printf one ✓");
    _ = try transcript_store.writeRecordedTranscriptClassifiedAtomic(&h.shell, alloc, &h.metrics, "late output\n", .command_output);
    _ = try paintCompactGroup(&h, 1);
    try expectGridContains(&h, "● Ran printf one ✓");
    try expectGridContains(&h, "The check passed.");
}

test "a store write that keeps the shown reply projects the group it closes as the screen shows it" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 92, 15, 3);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try runLiveGroupedPrintf(&h);
    try showReplyTail(&h);
    _ = try paintCompactGroup(&h, 1);
    try expectGridContains(&h, "● Ran printf one ✓");

    // Releasing the call's pinned status line replaces the entries in a
    // shadow and changes no row, and its commit keeps the reply on screen,
    // which still closes the group.
    const status_id = h.shell.notebook.entries.items[0].id();
    try std.testing.expect(h.shell.notebook.entries.items[0].raw_bytes.lifecycle_pinned);
    try std.testing.expect(try transcript_store.releasePinnedLineAtomic(&h.shell, alloc, status_id));
    _ = try paintCompactGroup(&h, 1);
    try expectGridContains(&h, "● Ran printf one ✓");
    try expectGridContains(&h, "The check passed.");
}

test "a repeated short command label never adds a child while its arguments arrive" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 44, 80, 155 }) |cols| {
        var h = try Harness.init(alloc, cols, 79, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);
        const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
        const first = types.ToolLifecycleId{ .turn_id = 1, .call_id = "first" };
        const second = types.ToolLifecycleId{ .turn_id = 1, .call_id = "second" };
        const prefix = "python3 -c 'print(1)' --input desktop/src/long-path-to-the-source/";
        const a = prefix ++ "one.txt";
        const b = prefix ++ "界é.txt";
        const args = "{\"action\":\"run\",\"command\":\"" ++ b ++ "\"}";
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = first,
            .presentation_group_id = group,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"action\":\"run\",\"command\":\"" ++ a ++ "\"}",
        } });
        try h.shell.setToolCommandMetadata(alloc, first, a, "Ran");
        _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = first, .outcome = .{ .kind = .completed, .summary = "Ran " ++ a } } });
        try applyCompletedReadForGroupFinalityResizeTest(&h, 1, "read", group);
        try std.testing.expectEqual(@as(usize, 3), try paintCompactGroup(&h, 3));
        const row = try findRowContaining(&h, "├ Ran python3");
        for ([_]?[]const u8{ null, args }) |input| {
            _ = try h.shell.applyToolLifecycle(alloc, .{ .provisional = .{
                .id = second,
                .presentation_group_id = group,
                .tool_name = "shell",
                .activity_kind = .command,
                .arguments_json = input,
            } });
            _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = second, .text = "● Writing a command" } });
            if (input == null) {
                // Until its command comes, the call has no row, and earlier rows stay in place.
                try std.testing.expectEqual(@as(usize, 3), try paintCompactGroup(&h, 3));
                try std.testing.expectEqual(row, try findRowContaining(&h, "├ Ran python3"));
                try std.testing.expectEqual(row + 1, try findRowContaining(&h, "└ Read fixed-point fixture"));
            } else {
                // Once its arguments arrive, the second command gets its own row in call order (UI-4.2, UI-4.7).
                try std.testing.expectEqual(@as(usize, 4), try paintCompactGroup(&h, 4));
                try std.testing.expectEqual(row, try findRowContaining(&h, "├ Ran python3"));
                try std.testing.expectEqual(row + 1, try findRowContaining(&h, "├ Read fixed-point fixture"));
                try std.testing.expectEqual(row + 2, try findRowContaining(&h, "└ Writing a command: python3"));
            }
        }
        try expectGridContains(&h, "Writing a command: python3");
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = second,
            .presentation_group_id = group,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = args,
        } });
        try h.shell.setToolCommandMetadata(alloc, second, b, "Ran");
        // Promoting, running, and finishing update row + 2 in place without adding an extra child.
        try std.testing.expectEqual(@as(usize, 4), try paintCompactGroup(&h, 4));
        _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = second, .text = "● Running " ++ b } });
        try std.testing.expectEqual(@as(usize, 4), try paintCompactGroup(&h, 4));
        try std.testing.expectEqual(row + 2, try findRowContaining(&h, "└ Running python3"));
        _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = second, .outcome = .{ .kind = .completed, .summary = "Ran " ++ b } } });
        try std.testing.expectEqual(@as(usize, 4), try paintCompactGroup(&h, 4));
        try std.testing.expectEqual(row, try findRowContaining(&h, "├ Ran python3"));
        try std.testing.expectEqual(row + 1, try findRowContaining(&h, "├ Read fixed-point fixture"));
        try std.testing.expectEqual(row + 2, try findRowContaining(&h, "└ Running python3"));
        try showReplyTail(&h);
        try std.testing.expectEqual(@as(usize, 4), try paintCompactGroup(&h, 4));
        try std.testing.expectEqual(row + 2, try findRowContaining(&h, "└ Ran python3"));
        try h.driveResize(70, 22, 4, true);
        try expectGridContains(&h, "├ Read fixed-point fixture");
        try expectGridContains(&h, "└ Ran python3");
    }
}

test "compact tool rows join a plain progress command with an earlier running command before paint" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 15, 3);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    const first_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "send-1" };
    const first_cmd = "sh ./rexboard/send.sh 925 \"note\" | tail -1;";
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = first_id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"sh ./rexboard/send.sh 925 \\\"note\\\" | tail -1;\"}",
    } });
    try h.shell.setToolCommandMetadata(alloc, first_id, first_cmd, "Ran");
    _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{
        .id = first_id,
        .text = "Running " ++ first_cmd,
    } });
    try std.testing.expectEqual(@as(usize, 1), try paintCompactGroup(&h, 1));
    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = first_id,
        .outcome = .{ .kind = .completed, .summary = "Running " ++ first_cmd },
    } });
    try std.testing.expectEqual(@as(usize, 1), try paintCompactGroup(&h, 1));

    const second_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "send-2" };
    const second_cmd = "API_KEY=FAKEVALUE1234567890abc sh ./rexboard/send.sh 926 \"hi\"";
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = second_id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"API_KEY=[redacted] sh ./rexboard/send.sh 926 \\\"hi\\\"\"}",
        .own_arguments_json = "{\"action\":\"run\",\"command\":\"API_KEY=FAKEVALUE1234567890abc sh ./rexboard/send.sh 926 \\\"hi\\\"\"}",
    } });
    try h.shell.setToolCommandMetadata(alloc, second_id, second_cmd, "Ran");
    _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{
        .id = second_id,
        .text = "Running " ++ second_cmd,
    } });
    try std.testing.expectEqual(@as(usize, 3), try paintCompactGroup(&h, 3));
    try expectGridContains(&h, "└ Running sh send.sh");

    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = second_id,
        .outcome = .{ .kind = .completed, .summary = "Running " ++ second_cmd },
    } });
    try std.testing.expectEqual(@as(usize, 3), try paintCompactGroup(&h, 3));
    try expectGridContains(&h, "└ Running sh send.sh");
}

test "compact tool rows keep a refused command when a different command follows and Ctrl+O shows every attempt" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 92, 20, 3);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    const read_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "read-1" };
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = read_id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"a.txt\"}",
    } });
    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = read_id,
        .outcome = .{ .kind = .completed, .summary = "Read a.txt" },
    } });
    _ = try paintCompactGroup(&h, 1);

    const refused_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "refused-1" };
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = refused_id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf RETRY_OK\",\"profile\":\"clean\",\"tty\":true}",
    } });
    try h.shell.setToolCommandMetadata(alloc, refused_id, "printf RETRY_OK", "Ran");
    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = refused_id,
        .outcome = .{ .kind = .failed, .summary = "Failed printf RETRY_OK · 1 invalid field" },
        .result = "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"Choose either profile or shell.\"]}}",
    } });
    _ = try paintCompactGroup(&h, 3);
    try expectGridContains(&h, "Couldn't run printf RETRY_OK");

    const other_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "other-1" };
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = other_id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf OTHER_OK\"}",
    } });
    try h.shell.setToolCommandMetadata(alloc, other_id, "printf OTHER_OK", "Ran");
    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = other_id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf OTHER_OK" },
    } });
    try std.testing.expectEqual(@as(usize, 4), try paintCompactGroup(&h, 4));
    try expectGridContains(&h, "├ Couldn't run printf RETRY_OK");
    // The model may still add a call, so the group's last row says Running.
    try expectGridContains(&h, "└ Running printf OTHER_OK");

    const retry_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "retry-1" };
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = retry_id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf RETRY_OK\"}",
    } });
    try h.shell.setToolCommandMetadata(alloc, retry_id, "printf RETRY_OK", "Ran");
    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = retry_id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf RETRY_OK" },
    } });
    try std.testing.expectEqual(@as(usize, 5), try paintCompactGroup(&h, 5));
    try expectGridContains(&h, "├ Couldn't run printf RETRY_OK");
    try expectGridContains(&h, "└ Running printf RETRY_OK");

    var projection = try buildFullTranscriptProjectionForTest(&h.shell, alloc);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(alloc, &projection, null, h.shell.layout.cols, 64, 0, std.math.maxInt(usize), null);
    defer alloc.free(full);
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(alloc);
    var i: usize = 0;
    while (i < full.len) {
        const next = display_width.ansiSequenceEnd(full, i);
        if (next != i) {
            i = next;
            continue;
        }
        try plain.append(alloc, full[i]);
        i += 1;
    }
    errdefer std.debug.print("full plain:\n{s}\n", .{plain.items});
    try std.testing.expect(std.mem.find(u8, plain.items, "Failed printf RETRY_OK") != null);
    try std.testing.expect(std.mem.find(u8, plain.items, "Ran printf OTHER_OK") != null);
    try std.testing.expect(std.mem.find(u8, plain.items, "Ran printf RETRY_OK") != null);
}

test "a started call that core has not named yet shows no tool name on the grid" {
    const alloc = std.testing.allocator;
    const edit_args = "{\"path\":\"src/tool_host.zig\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const first = types.ToolLifecycleId{ .turn_id = 1, .call_id = "edit-1" };
    const second = types.ToolLifecycleId{ .turn_id = 1, .call_id = "edit-2" };
    const check = types.ToolLifecycleId{ .turn_id = 1, .call_id = "check-1" };
    for ([_]u16{ 40, 100 }) |cols| {
        var h = try Harness.init(alloc, cols, 30, 4);
        defer h.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try h.shell.initViewport(&h.metrics, 1);

        for ([_]types.ToolLifecycleId{ first, second }) |id| {
            _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = id,
                .reconciles_provisional_call_id = null,
                .tool_name = "edit_file",
                .activity_kind = .edit,
                .arguments_json = edit_args,
            } });
        }
        _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = first, .text = "● Editing src/tool_host.zig" } });
        // A check of a session has started too. Core has named neither it
        // nor the second edit, so each still reads as its tool's name.
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = check,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}",
        } });
        try renderToolRows(&h, &input, &approval);
        try expectGridContains(&h, "● Editing tool_host.zig");
        try expectGridNotContains(&h, "edit_file");
        try expectGridNotContains(&h, "● shell");
        try expectGridNotContains(&h, "└ shell");

        // Core names both calls.
        _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = second, .text = "● Editing src/tool_host.zig" } });
        _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = check, .text = "● Waiting for sleep 30" } });
        try renderToolRows(&h, &input, &approval);
        try expectGridContains(&h, "├ Editing tool_host.zig · 2 edits");
        try expectGridContains(&h, "└ Waiting for sleep 30");
        try expectGridNotContains(&h, "edit_file");
    }
}

test "a check row keeps one verb on the grid while Ctrl+O keeps each check's own line" {
    const alloc = std.testing.allocator;
    const command = "sleep 30; printf done";
    const run_args = "{\"action\":\"run\",\"command\":\"sleep 30; printf done\"}";
    const check_args = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}";
    for ([_]u16{ 40, 100 }) |cols| {
        var h = try Harness.init(alloc, cols, 30, 4);
        defer h.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try h.shell.initViewport(&h.metrics, 1);

        const calls = [_]struct { id: types.ToolLifecycleId, args: []const u8, label: []const u8, summary: []const u8, ended: bool = false }{
            .{ .id = .{ .turn_id = 1, .call_id = "run" }, .args = run_args, .label = "Ran", .summary = "● Still running " ++ command },
            .{ .id = .{ .turn_id = 1, .call_id = "check-1" }, .args = check_args, .label = "Observed", .summary = "● Observed " ++ command },
            .{ .id = .{ .turn_id = 2, .call_id = "check-2" }, .args = check_args, .label = "Observed", .summary = "● Observed " ++ command, .ended = true },
        };
        for (calls, 0..) |call, index| {
            // The second turn's check follows the first turn's summary.
            if (index == 2) {
                try renderToolRows(&h, &input, &approval);
                // The check came back while the command runs on.
                try expectGridContains(&h, "● Waiting for sleep, printf · 2 calls");
                try expectGridNotContains(&h, "Observed");
                _ = try h.shell.appendTurnSummaryEntry(h.alloc, .{ .turn_duration_ms = 1200 });
                try renderToolRows(&h, &input, &approval);
                try expectGridContains(&h, "● Waited for sleep, printf · 2 calls");
            }
            _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = call.id,
                .reconciles_provisional_call_id = null,
                .tool_name = "shell",
                .activity_kind = .command,
                .arguments_json = call.args,
            } });
            try h.shell.setToolCommandMetadata(alloc, call.id, command, call.label);
            _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
                .id = call.id,
                .outcome = .{ .kind = .completed, .summary = call.summary },
                .check_found_command_ended = call.ended,
            } });
        }
        // The next turn's check found the command ended.
        try renderToolRows(&h, &input, &approval);
        try expectGridContains(&h, "● Waited for sleep, printf · 2 calls");
        try expectGridContains(&h, "● Ran sleep, printf ✓");
        try expectGridNotContains(&h, "Observed");

        // Ctrl+O keeps each call's own line.
        try std.testing.expect(h.shell.setTranscriptPresentationDepth(.full));
        try renderToolRows(&h, &input, &approval);
        try expectGridContains(&h, "● Still running " ++ command);
        try expectGridContains(&h, "● Observed " ++ command);
        try expectGridNotContains(&h, "Waiting for");
        try expectGridNotContains(&h, "Waited for");
        try std.testing.expect(h.shell.setTranscriptPresentationDepth(.inline_mode));
        try h.driveResize(cols, 30, 4, true);
        try expectGridContains(&h, "● Waited for sleep, printf · 2 calls");
        try expectGridContains(&h, "● Ran sleep, printf ✓");
    }
}

test "a check of a command found ended keeps its row on Ran on the grid while it runs" {
    const alloc = std.testing.allocator;
    const command = "sleep 30; printf done";
    const check_args = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}";
    const run_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "run" };
    const ended_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "check-ended" };
    const recheck_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "check-again" };
    for ([_]u16{ 40, 100 }) |cols| {
        var h = try Harness.init(alloc, cols, 30, 4);
        defer h.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try h.shell.initViewport(&h.metrics, 1);

        const calls = [_]struct { id: types.ToolLifecycleId, args: []const u8, label: []const u8, summary: []const u8, ended: bool = false }{
            .{ .id = run_id, .args = "{\"action\":\"run\",\"command\":\"sleep 30; printf done\"}", .label = "Ran", .summary = "● Still running " ++ command },
            .{ .id = ended_id, .args = check_args, .label = "Observed", .summary = "● Observed " ++ command, .ended = true },
        };
        for (calls) |call| {
            _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = call.id,
                .reconciles_provisional_call_id = null,
                .tool_name = "shell",
                .activity_kind = .command,
                .arguments_json = call.args,
            } });
            try h.shell.setToolCommandMetadata(alloc, call.id, command, call.label);
            _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
                .id = call.id,
                .outcome = .{ .kind = .completed, .summary = call.summary },
                .check_found_command_ended = call.ended,
            } });
        }
        try renderToolRows(&h, &input, &approval);
        try expectGridContains(&h, "● Ran sleep, printf · 2 calls ✓");

        // The model checks the ended command again; the check runs a while.
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = recheck_id,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = check_args,
        } });
        try h.shell.setToolCommandMetadata(alloc, recheck_id, command, "Observed");
        _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = recheck_id, .text = "● Waiting for " ++ command } });
        try renderToolRows(&h, &input, &approval);
        try expectGridContains(&h, "● Ran sleep, printf · 3 calls ✓");
        try expectGridNotContains(&h, "Waiting for");

        _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = recheck_id,
            .outcome = .{ .kind = .completed, .summary = "● Observed " ++ command },
            .check_found_command_ended = true,
        } });
        try renderToolRows(&h, &input, &approval);
        try expectGridContains(&h, "● Ran sleep, printf · 3 calls ✓");
        try expectGridNotContains(&h, "Waiting for");
    }
}

test "transcript painting keeps the shadow terminal in step with the screen" {
    try std.testing.fuzz({}, fuzzTranscriptPaint, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").transcript_paint.*),
    });
}

const fuzz_transcript_pieces = [_][]const u8{
    "word",   " ",       "\n",         "\n\n",  "\u{754c}", "e\u{301}", "\u{2600}\u{fe0f}",                           "**bold**",
    "`code`", "- item ", "# heading ", "```\n", "\t",       "|a|b|\n",  "an-unbroken-token-longer-than-a-narrow-row",
};

fn appendFuzzTranscriptText(alloc: Allocator, smith: *std.testing.Smith, out: *std.ArrayList(u8)) !void {
    for (0..smith.valueRangeAtMost(u8, 0, 24)) |_| {
        try out.appendSlice(alloc, fuzz_transcript_pieces[smith.index(fuzz_transcript_pieces.len)]);
    }
}

fn fuzzTranscriptPaint(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var cols = smith.valueRangeAtMost(u16, 10, 80);
    var rows = smith.valueRangeAtMost(u16, 6, 24);
    // The test layout always draws a four-row footer.
    const footer_rows = 4;
    var h = try Harness.init(alloc, cols, rows, footer_rows);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    try h.flush();

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..smith.valueRangeAtMost(u8, 0, 24)) |_| {
        text.clearRetainingCapacity();
        switch (smith.valueRangeAtMost(u8, 0, 4)) {
            0, 1 => {
                try appendFuzzTranscriptText(alloc, smith, &text);
                _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, text.items);
            },
            2 => {
                try appendFuzzTranscriptText(alloc, smith, &text);
                try h.shell.writeTranscript(alloc, &h.metrics, text.items, true);
            },
            else => {
                cols = smith.valueRangeAtMost(u16, 10, 80);
                rows = smith.valueRangeAtMost(u16, 6, 24);
                // fx applies a resize it is still debouncing as unsettled,
                // then applies it again settled before more output lands.
                const debounced = smith.value(bool);
                if (debounced) try h.driveResize(cols, rows, footer_rows, false);
                try h.driveResize(cols, rows, footer_rows, true);
            },
        }
        try h.renderTranscriptFrameIfDirty();
        try h.flush();
        try expectFuzzShadowMatchesScreen(&h);
    }
}

/// The transcript runtime's model of the terminal must show what the bytes
/// it wrote actually drew: the same rows and the same cursor.
fn expectFuzzShadowMatchesScreen(h: *Harness) !void {
    const shadow = h.shell.shadow_vt orelse return error.TestMissingShadowTerminal;
    var screen_row: std.ArrayList(u8) = .empty;
    defer screen_row.deinit(h.alloc);
    var shadow_row: std.ArrayList(u8) = .empty;
    defer shadow_row.deinit(h.alloc);
    var mismatch = false;
    if (shadow.cols != h.vt.cols or shadow.rows != h.vt.rows) mismatch = true;
    var row: u16 = 1;
    while (row <= @min(h.vt.rows, shadow.rows)) : (row += 1) {
        screen_row.clearRetainingCapacity();
        shadow_row.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(row, &screen_row);
        try shadow.rowTextTrimmed(row, &shadow_row);
        if (!std.mem.eql(u8, screen_row.items, shadow_row.items)) {
            mismatch = true;
            std.debug.print("transcript_paint row {d}: screen=[{s}] shadow=[{s}]\n", .{ row, screen_row.items, shadow_row.items });
        }
    }
    if (shadow.cursor_row != h.vt.cursor_row or shadow.cursor_col != h.vt.cursor_col) mismatch = true;
    if (mismatch) {
        std.debug.print("transcript_paint: screen {d}x{d} at {d},{d}; shadow {d}x{d} at {d},{d}\n", .{ h.vt.cols, h.vt.rows, h.vt.cursor_row, h.vt.cursor_col, shadow.cols, shadow.rows, shadow.cursor_row, shadow.cursor_col });
        return error.TestShadowTerminalDiverged;
    }
}

test "a resumed history fill keeps its laws for fuzzed histories and steps" {
    try std.testing.fuzz({}, fuzzResumedHistoryFill, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            // 60x16, a 256-byte budget, twelve long raw entries, then frames.
            "\x28\x08\x00\x0c\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\x00\x00\x00",
            // Keys, a live row, a second prompt and Esc while it fills.
            "\x14\x04\x01\x10\x01\x80\x02\x40\x03\x90\x00\xc0\x01\x70\x03\x03\x09\x03\x06\x04\x03\x00",
            // A theme change and a resize while it fills.
            "\x3c\x0c\x00\x14\x05\xff\x00\x80\x01\x60\x05\xff\x04\xff\x00\x00\x07\x00\x08\x10\x06\x00\x00",
            // Ctrl+O, a storm of command output, and a session switch.
            "\x20\x06\x01\x10\x00\xa0\x04\x80\x03\x30\x05\x0a\x0a\x0a\x0b\x04\x00\x80\x00\x80\x02\x00\x00",
        }) ++ @import("fuzz_corpus").resumed_history_fill.*),
    });
}

test "every saved input of the resumed_history_fill fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").resumed_history_fill, resumed_history_fill_buffer_bytes);
}

/// The bytes one fuzzed fill reads in order; reads past the end give zeros.
const FillBytes = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(self: *FillBytes) u8 {
        if (self.at >= self.bytes.len) return 0;
        defer self.at += 1;
        return self.bytes[self.at];
    }

    fn below(self: *FillBytes, n: usize) usize {
        return self.next() % n;
    }

    fn done(self: *const FillBytes) bool {
        return self.at >= self.bytes.len;
    }
};

/// What a real terminal keeps: each row the top of the screen loses to a
/// scroll while the top margin is row one, outside the alternate screen, and
/// nothing from before an ED 3 (`ESC [ 3 J`), which clears the scrollback.
const FillScrollback = struct {
    grid: Grid,
    rows: std.ArrayList([]u8) = .empty,
    ed3_match: u8 = 0,

    fn init(cols: u16, rows: u16) !FillScrollback {
        var grid = try Grid.init(std.testing.allocator, cols, rows);
        grid.defer_sync_updates = false;
        return .{ .grid = grid };
    }

    fn deinit(self: *FillScrollback) void {
        self.clear();
        self.rows.deinit(std.testing.allocator);
        self.grid.deinit();
    }

    fn clear(self: *FillScrollback) void {
        for (self.rows.items) |row| std.testing.allocator.free(row);
        self.rows.clearRetainingCapacity();
    }

    fn feed(self: *FillScrollback, bytes: []const u8) !void {
        const alloc = std.testing.allocator;
        const ed3 = "\x1b[3J";
        var top: std.ArrayList(u8) = .empty;
        defer top.deinit(alloc);
        for (bytes) |byte| {
            // Only a line feed, the last byte of IND, NEL or SU, or a
            // character printed past a full last column scrolls.
            const may_scroll = self.grid.pending_wrap or switch (byte) {
                '\n', 0x0b, 0x0c, 'D', 'E', 'S' => true,
                else => false,
            };
            if (may_scroll) {
                top.clearRetainingCapacity();
                try self.grid.rowTextTrimmed(1, &top);
            }
            var stats: vt_emulator.FeedStats = .{};
            try self.grid.feedWithStats(&.{byte}, &stats);
            if (stats.scroll_rows != 0 and self.grid.scroll_top == 1 and self.grid.saved_normal_screen == null) {
                try std.testing.expect(may_scroll);
                // fx scrolls one row at a time with line feeds, so one byte
                // never moves more than one row off the top.
                try std.testing.expectEqual(@as(u16, 1), stats.scroll_rows);
                try self.rows.append(alloc, try alloc.dupe(u8, top.items));
            }
            self.ed3_match = if (byte == ed3[self.ed3_match]) self.ed3_match + 1 else if (byte == ed3[0]) 1 else 0;
            if (self.ed3_match == ed3.len) {
                self.ed3_match = 0;
                self.clear();
            }
        }
    }

    /// Every row a person can scroll through: the scrollback, then the
    /// screen's rows from the top through `last_row`, without trailing blanks.
    fn allRows(self: *FillScrollback, alloc: Allocator, last_row: u16) !std.ArrayList([]u8) {
        var out: std.ArrayList([]u8) = .empty;
        errdefer freeFillRows(alloc, &out);
        for (self.rows.items) |row| try out.append(alloc, try alloc.dupe(u8, row));
        var row: u16 = 1;
        while (row <= last_row) : (row += 1) {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(alloc);
            try self.grid.rowTextTrimmed(row, &text);
            try out.append(alloc, try alloc.dupe(u8, text.items));
        }
        while (out.items.len > 0 and out.items[out.items.len - 1].len == 0) alloc.free(out.pop().?);
        return out;
    }
};

fn freeFillRows(alloc: Allocator, rows: *std.ArrayList([]u8)) void {
    for (rows.items) |row| alloc.free(row);
    rows.deinit(alloc);
}

/// Reads one history from the fuzz bytes into `projection`. Each entry that
/// shows its first line in the compact view starts with a marker, `MK` and
/// five digits, appended to `markers` in order.
fn appendFuzzHistory(
    alloc: Allocator,
    in: *FillBytes,
    projection: *resume_projection.ResumeProjection,
    markers: *std.ArrayList(u32),
    first_marker: u32,
) !void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    const entries = in.below(48);
    for (0..entries) |index| {
        const marker = first_marker + @as(u32, @intCast(index));
        const kind = in.below(7);
        const size = in.next();
        text.clearRetainingCapacity();
        switch (kind) {
            // Plain rows, some longer than the screen is wide.
            0 => {
                try text.print(alloc, "MK{d:0>5} raw entry", .{marker});
                for (0..@as(usize, size % 8) + 1) |line| {
                    try text.print(alloc, " row {d} ", .{line});
                    // Characters of 2, 3, and 4 bytes give cuts inside a
                    // character to split.
                    const words = if (size & 0x20 != 0) "café € naïve 𝒇x " else "alpha beta gamma delta ";
                    for (0..@as(usize, size) % 5) |_| try text.appendSlice(alloc, words);
                    try text.append(alloc, '\n');
                }
                _ = try projection.appendRawClassified(text.items, .unknown_raw);
                try markers.append(alloc, marker);
            },
            // One very long unbroken row.
            1 => {
                try text.print(alloc, "MK{d:0>5} ", .{marker});
                for (0..@as(usize, size) * 8 + 40) |i| try text.append(alloc, 'a' + @as(u8, @intCast(i % 26)));
                try text.append(alloc, '\n');
                _ = try projection.appendRawClassified(text.items, .unknown_raw);
                try markers.append(alloc, marker);
            },
            2 => {
                try text.print(alloc, "MK{d:0>5} read file {d}", .{ marker, size });
                _ = try projection.appendToolStatus(.completed, text.items);
                try markers.append(alloc, marker);
            },
            3 => {
                try text.print(alloc, "MK{d:0>5} question {d}", .{ marker, size });
                _ = try projection.appendUserTurn(.{ .text = text.items });
                try markers.append(alloc, marker);
            },
            // Markdown: text, a table, and a code block.
            4 => {
                try text.print(alloc, "MK{d:0>5} answer with **bold** text.\n\n", .{marker});
                if (size & 1 != 0) try text.appendSlice(alloc, "| a | b |\n| --- | --- |\n| one | two |\n| three | four |\n\n");
                if (size & 2 != 0) try text.appendSlice(alloc, "```zig\nconst x: u32 = 1;\nconst y = x + 2;\n```\n\n");
                try text.appendSlice(alloc, "The end.\n");
                try projection.appendAssistantText(text.items);
                try markers.append(alloc, marker);
            },
            // Command output, which the compact view folds.
            5 => {
                for (0..@as(usize, size) + 1) |line| try text.print(alloc, "output line {d}\n", .{line});
                try projection.appendCommandOutput(null, .stdout, text.items);
                try projection.finishCommandOutput(null);
            },
            else => {
                try text.print(alloc, "MK{d:0>5} subagent helper reported\n", .{marker});
                _ = try projection.appendRawClassified(text.items, .subagent_status);
                try markers.append(alloc, marker);
            },
        }
    }
    try projection.finalize();
}

const FillLive = struct {
    /// The number of the newest prompt the person sent, or 0 for none.
    prompt: u32 = 0,
    /// Rows written under that prompt since it was sent.
    rows_after_prompt: usize = 0,
    /// The bytes of the live burst rows that busy frames since the burst may
    /// have left unwritten. fx writes live rows as they come, unsliced, so
    /// the next frame the terminal takes whole writes them all; 0 after it.
    burst_bytes: usize = 0,
    /// The text typed into the composer, not sent.
    typed: std.ArrayList(u8) = .empty,
    /// A draft that wraps the composer is typed after `typed`.
    long_draft: bool = false,
    /// Recovering frames in a row that made no progress (`fillFrameNotBusy`).
    idle_frames: usize = 0,
    /// The most rows any frame of this recovery proved from its progress.
    best_run: u16 = 0,
    /// The steps so far, printed when a check fails.
    log: std.ArrayList(u8) = .empty,

    fn note(self: *FillLive, comptime fmt: []const u8, args: anytype) !void {
        try self.log.print(std.testing.allocator, fmt ++ " ", args);
    }
};

fn dumpFillScreen(screen: *FillScrollback, live: *const FillLive) !void {
    std.debug.print("steps: {s}\nscreen:\n", .{live.log.items});
    var row: u16 = 1;
    while (row <= screen.grid.rows) : (row += 1) {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(std.testing.allocator);
        try screen.grid.rowTextTrimmed(row, &text);
        std.debug.print("  {d:>2}|{s}\n", .{ row, text.items });
    }
}

/// The most bytes of an input that `fuzzResumedHistoryFill` reads. A saved input past it
/// reads as empty.
const resumed_history_fill_buffer_bytes = 512;

/// One fuzzed resumed history fill over the real transcript runtime, as
/// `tests/tla/flow_ledger/FlowLedger.tla` models it. The bytes pick the
/// terminal's size, the byte budget of one history slice, and a history of
/// plain rows, very long rows, tool rows, prompts, markdown with tables and
/// code, folded command output and subagent rows. That history is installed
/// as a resume installs it, a prompt is sent, and each later byte is a step,
/// with one frame after it: a key, Esc, Ctrl+O opened and closed, a second
/// prompt, a theme change, a resize, a live tool row or raw row, a storm of
/// command output, a session switch, a frame the terminal takes only part of,
/// a burst of live rows whose frame the terminal takes only part of, or a
/// frame alone. After every frame:
///   - a key typed before it shows in the composer (one frame per key);
///   - the newest prompt is on screen while the rows under it fit
///     (LiveShown);
///   - no history slice is larger than one budget plus one row, except in a
///     resize's or a theme change's one-frame replay (FrameBudget); a live
///     burst's own rows are live rows, which fx writes as they come, so the
///     first frame the terminal takes whole after the burst may write them
///     on top of the budget, and only them.
/// At the end every owed row is written within a bounded number of frames
/// (Completes), and the rows a person can scroll through are the store's own
/// rows, each once and in order (ScrollbackOrdered): the scrollback plus the
/// screen equal the store's flow fed to a fresh terminal, and every marker
/// shows exactly once, in order.
/// Plants the bug `TranscriptRuntime.test_plant_busy_flip` in every fuzzed
/// fill.
var plant_busy_flip = false;

fn fuzzResumedHistoryFill(_: void, smith: *std.testing.Smith) !void {
    var buffer: [resumed_history_fill_buffer_bytes]u8 = undefined;
    var in = FillBytes{ .bytes = buffer[0..smith.slice(&buffer)] };
    const alloc = std.testing.allocator;
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    var cols: u16 = 20 + @as(u16, @intCast(in.below(81)));
    var rows: u16 = 8 + @as(u16, @intCast(in.below(23)));
    const footer_rows = 4;
    const budgets = [_]usize{ 256, 1024, 8192, transcript_runtime.history_bytes_per_frame };
    const budget = budgets[in.below(budgets.len)];

    var h = try Harness.init(alloc, cols, rows, footer_rows);
    defer h.deinit();
    h.shell.history_slice_bytes = budget;
    h.shell.test_plant_busy_flip = plant_busy_flip;
    var screen = try FillScrollback.init(cols, rows);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var terminal = shell_runtime.TerminalState{};
    try h.shell.initViewport(&h.metrics, 1);
    try fillFrame(&h, &screen, &input, &approval);

    var markers: std.ArrayList(u32) = .empty;
    defer markers.deinit(alloc);
    var next_marker: u32 = 1;
    {
        var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &h.shell, 0, 1);
        defer projection.deinit();
        try appendFuzzHistory(alloc, &in, &projection, &markers, next_marker);
        next_marker += 100;
        projection.install(&h.shell);
    }
    var live = FillLive{};
    defer live.typed.deinit(alloc);
    defer live.log.deinit(alloc);
    try live.note("{d}x{d} budget={d} markers={d}", .{ cols, rows, budget, markers.items.len });
    try sendFuzzPrompt(&h, &live);
    try fillFrame(&h, &screen, &input, &approval);
    try expectFillFrame(&h, &screen, &live, budget, false, false);

    var steps: usize = 0;
    while (!in.done() and steps < 96) : (steps += 1) {
        var reset_frame = false;
        var typed = false;
        const step = in.next() & 0x0f;
        try live.note("{s}", .{switch (step) {
            3 => "key",
            4 => "esc",
            5 => "ctrl_o",
            6 => "prompt",
            7 => "theme",
            8 => "resize",
            9 => "live_row",
            10 => "storm",
            11 => "switch",
            12 => "partial",
            13 => "raw_row",
            14 => "drains",
            15 => "live_cut",
            else => "frame",
        }});
        switch (step) {
            3 => if (live.typed.items.len < @min(cols - 8, 24)) {
                try input.insertionState().insertSlice(alloc, "k");
                try live.typed.append(alloc, 'k');
                typed = true;
            } else {
                // At its longest the draft grows until it wraps the composer,
                // which makes the transcript area shorter, maybe while fx
                // recovers from a cut, and the next byte can cut that frame:
                // a deferred frame cut in its paint. The next time the draft
                // goes and the area grows back; a footer that closes can
                // replay the flow, as a resize does
                // (`tests/tla/flow_ledger/FlowLedger.tla` AreaShrink,
                // GrowBack, CutDeferPaint).
                if (live.long_draft) {
                    input.deinit(alloc);
                    input = InputRuntime{};
                    live.typed.clearRetainingCapacity();
                    live.long_draft = false;
                    reset_frame = true;
                    try live.note("grow_back", .{});
                } else cut: {
                    for (0..2 * @as(usize, cols)) |_| try input.insertionState().insertSlice(alloc, "k");
                    live.long_draft = true;
                    try live.note("long_draft", .{});
                    const cut = in.next();
                    if (cut & 1 == 0) break :cut;
                    var partial = PartialFrameSink{ .file = h.file, .shell = &h.shell };
                    partial.accept = 1 + @as(usize, cut >> 1) * 16;
                    h.shell.test_frame_sink = partial.sink();
                    defer h.shell.test_frame_sink = null;
                    try fillFrame(&h, &screen, &input, &approval);
                    try live.note("accepted={d}", .{partial.accepted});
                    continue;
                }
            },
            4 => if (live.prompt != 0) {
                // Esc stops the turn; fx notes the cancellation.
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "Interrupted\n", .turn_cancellation);
                live.rows_after_prompt += 2;
            },
            5 => {
                // fx draws Ctrl+O's view from its own projection on the
                // alternate screen and seals no main-screen frame meanwhile
                // (`error.InvalidFullTranscriptRoute`), so the main screen
                // gets no frame until the view closes. A row may land while
                // it is open.
                try app_lifecycle.openFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
                try capturePhysicalFrameInto(&h, &screen);
                if (in.next() & 1 != 0) {
                    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "● Read while the view is open\n", .tool_status);
                    live.rows_after_prompt += 1;
                }
                try app_lifecycle.closeFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
            },
            6 => try sendFuzzPrompt(&h, &live),
            7 => {
                try h.shell.retintEntriesForTheme(alloc, shared_theme.fx_dark, shared_theme.fx_light);
                try h.shell.redrawEntriesInActiveStyles(alloc);
                h.shell.markTranscriptContentDirty();
                try h.shell.requestTerminalReset(&h.metrics);
                reset_frame = true;
            },
            8 => {
                cols = 20 + @as(u16, @intCast(in.below(81)));
                rows = 8 + @as(u16, @intCast(in.below(23)));
                try screen.grid.resize(cols, rows);
                try h.vt.resize(cols, rows);
                try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(cols, rows, footer_rows), true, null);
                try live.note("to {d}x{d}", .{ cols, rows });
                reset_frame = true;
            },
            9 => {
                var line_buf: [48]u8 = undefined;
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "● Read live {d}\n", .{steps}), .tool_status);
                live.rows_after_prompt += 1;
            },
            13 => {
                // A raw row, which extends the flow's last bytes instead of
                // adding an entry.
                var line_buf: [48]u8 = undefined;
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "live raw row {d}\n", .{steps}), .unknown_raw);
                live.rows_after_prompt += 1;
            },
            10 => {
                for (0..in.below(40) + 1) |line| {
                    var line_buf: [48]u8 = undefined;
                    try h.shell.writeCommandOutputChunk(alloc, &h.metrics, commandOutputStyles(), .stdout, try std.mem.print(&line_buf, "storm {d}\n", .{line}), true);
                    if (line % 8 == 7) try fillFrame(&h, &screen, &input, &approval);
                }
                try h.shell.flushCommandOutputSummary(alloc, &h.metrics, commandOutputStyles(), true);
                // The compact view folds the block to a few rows.
                live.rows_after_prompt += 8;
            },
            11 => {
                // A session switch installs another history and redraws.
                markers.clearRetainingCapacity();
                var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &h.shell, 0, 1);
                defer projection.deinit();
                try appendFuzzHistory(alloc, &in, &projection, &markers, next_marker);
                next_marker += 100;
                projection.install(&h.shell);
                try live.note("markers={d}", .{markers.items.len});
                try h.shell.requestTerminalReset(&h.metrics);
                live.prompt = 0;
                live.rows_after_prompt = 0;
            },
            12 => {
                // The terminal takes only the first bytes of this frame, as a
                // busy one does; the next steps run while fx recovers from
                // it, and the frames after them finish the work
                // (`tests/tla/flow_ledger/FlowLedger.tla` FramePartial,
                // WholeFrame). The top bit also refuses the cleanup after the
                // cut.
                const cut = in.next();
                var partial = PartialFrameSink{ .file = h.file, .block_cleanup = cut & 0x80 != 0, .shell = &h.shell };
                const amount: usize = (cut >> 1) & 0x3f;
                if (cut & 1 == 0) partial.accept = amount * 64 else partial.leave = amount;
                h.shell.test_frame_sink = partial.sink();
                defer h.shell.test_frame_sink = null;
                try fillFrame(&h, &screen, &input, &approval);
                try live.note("accepted={d}", .{partial.accepted});
                continue;
            },
            15 => {
                // A burst of live rows, then a frame the terminal takes only
                // the first bytes of: the cut falls inside the live rows'
                // append, or inside the catch-up of rows still owed behind
                // the view, and the next frames resume at the first row the
                // terminal did not take whole
                // (`tests/tla/flow_ledger/FlowLedger.tla` BusyFrame).
                const burst = in.below(60) + 20;
                for (0..burst) |line| {
                    var line_buf: [48]u8 = undefined;
                    const text = try std.mem.print(&line_buf, "live burst {d} {d}\n", .{ steps, line });
                    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, text, .unknown_raw);
                    live.burst_bytes += text.len + 64;
                }
                live.rows_after_prompt += burst;
                var partial = PartialFrameSink{ .file = h.file, .shell = &h.shell };
                partial.accept = 1 + @as(usize, in.next()) * 32;
                h.shell.test_frame_sink = partial.sink();
                defer h.shell.test_frame_sink = null;
                try fillFrame(&h, &screen, &input, &approval);
                try live.note("burst={d} accepted={d}", .{ burst, partial.accepted });
                continue;
            },
            14 => {
                // The terminal stays busy for a few frames and takes only a
                // few bytes of each, so the bytes fx owes drain across frames
                // while new cuts come (`tests/tla/flow_ledger/OwedQueue.tla`
                // OwedInOrder). Later frames find it reading again.
                var tty = transcript_io.TestTty{ .file = h.file };
                h.shell.test_tty = &tty;
                defer h.shell.test_tty = null;
                const frames = 1 + (in.next() & 3);
                for (0..frames) |_| {
                    tty.budget = in.next() & 0x1f;
                    try fillFrame(&h, &screen, &input, &approval);
                }
                try live.note("frames={d} owed={d}", .{ frames, h.shell.terminal_owed.len });
                continue;
            },
            else => {},
        }
        try fillFrameNotBusy(&h, &screen, &input, &approval, &live);
        try expectFillFrame(&h, &screen, &live, budget, reset_frame, typed);
        live.burst_bytes = 0;
    }

    // Completes: every owed row is written within the frames its bytes need.
    const flow_bytes = blk: {
        var source = try h.shell.prepareTranscriptSource(alloc, null);
        defer source.deinit(alloc);
        break :blk source.bytes.len;
    };
    const frame_limit = flow_bytes / budget + 64;
    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames > frame_limit) {
            try dumpFillScreen(&screen, &live);
            std.debug.print("resumed fill: rows still owed after {d} frames: {any}\n", .{ frames, h.shell.transcriptCommitDiagnostic() });
            return error.TestFillNeverFinished;
        }
        try fillFrameNotBusy(&h, &screen, &input, &approval, &live);
        try expectFillFrame(&h, &screen, &live, budget, false, false);
    }
    // A busy terminal can still be owed the tail of the last step's frame,
    // whose rows already count as written. fx sends that tail as soon as the
    // terminal takes bytes again (`pollInputOrWritable`, `drainOwedBytes`),
    // so the screen is read only once nothing is owed.
    try h.shell.drainOwedBytes(&h.metrics);
    try capturePhysicalFrameInto(&h, &screen);
    try std.testing.expect(!h.shell.hasOwedBytes());
    try expectFillScrollbackIsStore(&h, &screen, markers.items);
}

/// Fails when the shadow, which the screen proof reads, differs from the
/// terminal while fx knows of no difference: no stale range is owed and the
/// terminal owes no byte, so it has every byte the shadow took
/// (`tests/tla/screen_proof/ScreenProof.tla` ShadowFollows).
fn expectShadowFollowsTerminal(h: *Harness, screen: *FillScrollback, live: *FillLive) !void {
    if (h.shell.hasOwedBytes()) return;
    if (h.shell.render_requests.shadowStaleFrom() != std.math.maxInt(u16)) return;
    const shadow = h.shell.shadow_vt orelse return;
    if (shadow.rows != screen.grid.rows or shadow.cols != screen.grid.cols) return;
    var row: u16 = 1;
    while (row <= shadow.rows) : (row += 1) {
        if (Grid.rowsMatchAt(shadow.*, row, screen.grid, row)) continue;
        try dumpFillScreen(screen, live);
        std.debug.print("resumed fill: the shadow's row {d} is not the terminal's, and fx owes no repaint there\n", .{row});
        return error.TestShadowLeftTheTerminal;
    }
}

/// One frame of the fuzzed fill. It fails when recovering frames that ask
/// for the next frame make no progress twice in a row: fx would draw them
/// without end (`tests/tla/flow_ledger/FlowLedger.tla` NoBusyFrames). A
/// frame makes progress when it settles the recovery, moves its accepted
/// history or progress forward, or proves more rows from the progress than
/// any frame of this recovery did before. A frame that only changes what the
/// screen shows, as a deferred frame does, is no progress, and one alone is
/// allowed: the frame after it must move. Only reads the requests: the ones
/// pending before the frame stay pending.
fn fillFrameNotBusy(
    h: *Harness,
    screen: *FillScrollback,
    input: *const InputRuntime,
    approval: *const approval_prompt.ApprovalPrompt,
    live: *FillLive,
) !void {
    const before = h.shell.transcriptCommitDiagnostic();
    if (before.state != .recovering) live.best_run = 0;
    if (before.state == .recovering) live.best_run = @max(live.best_run, try recoveryRunProven(h));
    const pending = h.shell.render_requests.pending_reasons;
    h.shell.render_requests.pending_reasons = .empty;
    try fillFrame(h, screen, input, approval);
    const asked = h.shell.render_requests.pending_reasons;
    h.shell.render_requests.pending_reasons = pending.unionWith(asked);
    const after = h.shell.transcriptCommitDiagnostic();
    try expectShadowFollowsTerminal(h, screen, live);
    if (before.state != .recovering or !asked.contains(.transcript)) {
        live.idle_frames = 0;
        return;
    }
    const after_run: u16 = if (after.state == .recovering) try recoveryRunProven(h) else 0;
    const progressed = after.state != .recovering or
        after.history_visual_offset > before.history_visual_offset or
        after.visual_offset > before.visual_offset or
        after_run > live.best_run;
    live.best_run = @max(live.best_run, after_run);
    if (progressed) {
        live.idle_frames = 0;
        return;
    }
    live.idle_frames += 1;
    if (live.idle_frames > 1) {
        try dumpFillScreen(screen, live);
        std.debug.print("resumed fill: recovering frames made no progress and asked again: {any}\n", .{after});
        return error.TestBusyFrame;
    }
}

/// A terminal that takes only part of a frame. Its writes go through fx's
/// own writer (`transcript_io.writeFrameBytes`), so every byte fx still owes
/// goes out before any byte of the frame, as on a real terminal; only how
/// many bytes of the frame the terminal takes is the sink's. It keeps no
/// frame tail (`owe_frame_bytes` is null), so a cut frame recovers by its
/// cleanup, the path fx takes when it cannot keep the tail. With
/// `block_cleanup` it takes none of the cleanup write after the cut.
const PartialFrameSink = struct {
    file: std.Io.File,
    /// The most bytes of the frame it takes, after the owed bytes.
    accept: usize = std.math.maxInt(usize),
    /// The bytes it leaves, counted from the end of the write.
    leave: usize = 0,
    block_cleanup: bool = false,
    shell: ?*TranscriptRuntime = null,
    accepted: usize = 0,
    /// The length of the write it took part of.
    offered: usize = 0,
    writes: usize = 0,

    fn sink(self: *PartialFrameSink) vt_emulator_frame_sink {
        return .{ .ctx = self, .write_frame = writeFrame, .owe_bytes = oweBytes };
    }

    fn oweBytes(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *PartialFrameSink = @ptrCast(@alignCast(ctx));
        const shell = self.shell orelse return false;
        return transcript_io.oweFrameBytes(shell, bytes);
    }

    fn writeFrame(ctx: *anyopaque, metrics: *Metrics, bytes: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
        const self: *PartialFrameSink = @ptrCast(@alignCast(ctx));
        self.writes += 1;
        const first = self.writes == 1;
        const take: usize = if (first)
            @min(self.accept, bytes.len - @min(self.leave, bytes.len))
        else if (self.writes == 2 and self.block_cleanup)
            0
        else
            std.math.maxInt(usize);
        const shell = self.shell orelse return .{ .partial = .{ .accepted_bytes = 0, .err = error.TestSinkHasNoShell } };
        const result = writeToTerminalTaking(shell, self.file, metrics, bytes, take);
        if (first) {
            self.accepted = switch (result) {
                .complete => bytes.len,
                .partial => |partial| partial.accepted_bytes,
            };
            self.offered = bytes.len;
        }
        return result;
    }
};

/// Writes a frame through fx's own writer (`transcript_io.writeFrameBytes`)
/// to a terminal that takes every byte fx still owes it, then at most `take`
/// bytes of the frame. A test sink decides only `take`, so none can write a
/// frame ahead of owed bytes.
fn writeToTerminalTaking(shell: *TranscriptRuntime, file: std.Io.File, metrics: *Metrics, bytes: []const u8, take: usize) render_engine.terminal_diff.FrameSinkWriteResult {
    var tty = transcript_io.TestTty{ .file = file, .budget = shell.terminal_owed.totalOwed() +| take };
    const before = shell.test_tty;
    shell.test_tty = &tty;
    defer shell.test_tty = before;
    return transcript_io.writeFrameBytes(shell, metrics, bytes);
}

const vt_emulator_frame_sink = render_engine.terminal_diff.FrameSink;

fn sendFuzzPrompt(h: *Harness, live: *FillLive) !void {
    live.prompt += 1;
    live.rows_after_prompt = 0;
    const text = try h.alloc.print("LIVE PROMPT {d}", .{live.prompt});
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, h.alloc, .{ .text = text });
}

fn fillFrame(
    h: *Harness,
    screen: *FillScrollback,
    input: *const InputRuntime,
    approval: *const approval_prompt.ApprovalPrompt,
) !void {
    var ctx = defaultFooterContext(input);
    ctx.transcript_depth = h.shell.transcriptPresentationDepth();
    try renderTestFooterWithContext(h, approval, &h.frame_redraw, ctx);
    try capturePhysicalFrameInto(h, screen);
}

fn capturePhysicalFrameInto(h: *Harness, screen: *FillScrollback) !void {
    const end = try h.file.length(std.testing.io);
    const bytes = try h.alloc.alloc(u8, @intCast(end - h.read_offset));
    defer h.alloc.free(bytes);
    try std.testing.expectEqual(bytes.len, try h.file.readPositionalAll(std.testing.io, bytes, h.read_offset));
    try screen.feed(bytes);
    try h.flush();
}

/// Every row of the store is written, or the store has no rows to write
/// (a switch to an empty session commits no transcript at all).
fn fillWritten(h: *Harness) !bool {
    var source = try h.shell.prepareTranscriptSource(h.alloc, null);
    defer source.deinit(h.alloc);
    if (source.bytes.len == 0) return true;
    const diagnostic = h.shell.transcriptCommitDiagnostic();
    return diagnostic.state == .stable and
        diagnostic.history_visual_offset == diagnostic.visual_offset and
        !h.shell.historyCatchupPending();
}

fn expectFillFrame(h: *Harness, screen: *FillScrollback, live: *const FillLive, budget: usize, reset_frame: bool, typed: bool) !void {
    const alloc = h.alloc;
    const layout = h.shell.layout;
    const committed = h.shell.committed_frame_layout;
    if (typed) {
        var found = false;
        var row = committed.footer_area.top;
        while (row != 0 and row <= committed.footer_area.bottom and !found) : (row += 1) {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(alloc);
            try screen.grid.rowTextTrimmed(row, &text);
            found = std.mem.find(u8, text.items, live.typed.items) != null;
        }
        if (!found) {
            try dumpFillScreen(screen, live);
            std.debug.print("resumed fill: the key waits past its frame: typed=[{s}] footer rows {d}-{d}\n", .{ live.typed.items, committed.footer_area.top, committed.footer_area.bottom });
            return error.TestKeyWaitedPastOneFrame;
        }
    }
    if (live.prompt != 0 and live.rows_after_prompt * 2 + 4 < layout.content_bottom) {
        var needle_buf: [32]u8 = undefined;
        const needle = try std.mem.print(&needle_buf, "LIVE PROMPT {d}", .{live.prompt});
        var shown = false;
        var row: u16 = 1;
        while (row <= committed.transcript_area.bottom and !shown) : (row += 1) {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(alloc);
            try screen.grid.rowTextTrimmed(row, &text);
            shown = std.mem.find(u8, text.items, needle) != null;
        }
        if (!shown) {
            try dumpFillScreen(screen, live);
            std.debug.print("resumed fill: {s} is not on screen; {any}\n", .{ needle, h.shell.transcriptCommitDiagnostic() });
            return error.TestLiveTurnHidden;
        }
    }
    if (!reset_frame) {
        // One slice of owed rows is at most one budget of flow bytes, or one
        // row longer than that; each row adds at most its style resume and
        // line ending.
        const row_bytes = @as(usize, layout.cols) * 4 + 64;
        const slack = row_bytes + 256;
        if (h.last_frame.document_append_bytes > budget + slack + live.burst_bytes and h.last_frame.document_append_bytes > row_bytes * 2) {
            std.debug.print("resumed fill: one frame wrote {d} history bytes for a {d}-byte budget\n", .{ h.last_frame.document_append_bytes, budget });
            return error.TestFrameOverBudget;
        }
    }
}

/// Whether `written` is a tool group row that `now` grew from: a header with
/// fewer calls, or a call row that was the group's last.
fn toolGroupRowGrew(written: []const u8, now: []const u8) bool {
    const header_prefix = "● ";
    const header_suffix = " tool calls";
    if (std.mem.startsWith(u8, written, header_prefix) and std.mem.endsWith(u8, written, header_suffix) and
        std.mem.startsWith(u8, now, header_prefix) and std.mem.endsWith(u8, now, header_suffix))
    {
        const before = std.fmt.parseInt(u32, written[header_prefix.len .. written.len - header_suffix.len], 10) catch return false;
        const after = std.fmt.parseInt(u32, now[header_prefix.len .. now.len - header_suffix.len], 10) catch return false;
        return before <= after;
    }
    return std.mem.startsWith(u8, written, "└") and std.mem.startsWith(u8, now, "├") and
        std.mem.eql(u8, written["└".len..], now["├".len..]);
}

/// The store's own rows: its flow at this width, fed to a fresh terminal.
fn fillStoreRows(h: *Harness) !std.ArrayList([]u8) {
    const alloc = h.alloc;
    var source = try h.shell.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    var fresh = try FillScrollback.init(h.shell.layout.cols, 4);
    defer fresh.deinit();
    var flow: std.ArrayList(u8) = .empty;
    defer flow.deinit(alloc);
    for (source.bytes) |byte| {
        if (byte == '\n') try flow.append(alloc, '\r');
        try flow.append(alloc, byte);
    }
    try fresh.feed(flow.items);
    return fresh.allRows(alloc, 4);
}

fn expectFillScrollbackIsStore(h: *Harness, screen: *FillScrollback, markers: []const u32) !void {
    const alloc = h.alloc;
    var actual = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
    defer freeFillRows(alloc, &actual);
    var expected = try fillStoreRows(h);
    defer freeFillRows(alloc, &expected);

    var same = actual.items.len == expected.items.len;
    if (same) {
        for (actual.items, expected.items, 0..) |a, e, index| {
            if (std.mem.eql(u8, a, e)) continue;
            // Scrollback keeps a row as it was written. A tool group can gain
            // calls after its rows were written, on main too, so its header
            // may show fewer calls and its last call may still draw as the
            // last one. Rows on screen must match.
            if (index < screen.rows.items.len and toolGroupRowGrew(a, e)) continue;
            same = false;
        }
    }
    if (!same) {
        std.debug.print("resumed fill: scrollback has {d} rows ({d} above the screen), the store {d}\n", .{ actual.items.len, screen.rows.items.len, expected.items.len });
        const limit = @max(actual.items.len, expected.items.len);
        var shown: usize = 0;
        for (0..limit) |i| {
            const a = if (i < actual.items.len) actual.items[i] else "<none>";
            const e = if (i < expected.items.len) expected.items[i] else "<none>";
            if (!std.mem.eql(u8, a, e) and shown < 8) {
                std.debug.print("  row {d}: scrollback=[{s}] store=[{s}]\n", .{ i, a, e });
                shown += 1;
            }
        }
        return error.TestScrollbackIsNotTheStore;
    }

    // Every marker once, in order.
    var seen: std.ArrayList(u32) = .empty;
    defer seen.deinit(alloc);
    for (actual.items) |row| {
        var at: usize = 0;
        while (std.mem.findPos(u8, row, at, "MK")) |found| {
            at = found + 2;
            if (found + 7 > row.len) break;
            const number = std.fmt.parseInt(u32, row[found + 2 .. found + 7], 10) catch continue;
            try seen.append(alloc, number);
        }
    }
    if (!std.mem.eql(u32, seen.items, markers)) {
        std.debug.print("resumed fill: markers {any}, expected {any}\n", .{ seen.items, markers });
        return error.TestMarkersNotOnceInOrder;
    }
}

test "a stable frame keeps the presentation states where its append started and ended" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 10, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    var kept: usize = 0;
    for (0..30) |index| {
        const text = try alloc.print("**bold {d}** and `code` with a tail that wraps past forty columns {d}\n", .{ index, index });
        defer alloc.free(text);
        _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, text);
        try h.renderTranscriptFrame();
        kept += try expectKeptBoundariesMatchFullFeed(&h);
    }
    try std.testing.expect(kept >= 20);
}

/// Checks every presentation state the stable anchor kept against a fresh
/// emulator fed its flow up to that offset; returns how many it checked.
fn expectKeptBoundariesMatchFullFeed(h: *Harness) !usize {
    const anchor = switch (h.shell.transcript_commit_state) {
        .stable => |value| value,
        .invalid, .recovering => return 0,
    };
    var checked: usize = 0;
    for ([_]@TypeOf(anchor.flow_boundaries.start){ anchor.flow_boundaries.replay, anchor.flow_boundaries.start, anchor.flow_boundaries.end }) |slot| {
        const boundary = slot orelse continue;
        try std.testing.expect(boundary.offset <= anchor.flow.len);
        try std.testing.expectEqual(h.shell.layout.cols, boundary.cols);
        var start = try transcript_painter.controlBoundaryAt(h.alloc, anchor.flow, boundary.cols, 0, null);
        defer start.deinit(h.alloc);
        var full = try transcript_painter.prepareResumeDocumentAppend(
            h.alloc,
            anchor.flow,
            boundary.cols,
            0,
            boundary.offset,
            false,
            .{ .resume_bytes = start.resume_bytes, .cursor_col = start.cursor_col, .pending_wrap = start.pending_wrap },
            true,
        );
        defer full.deinit(h.alloc);
        try std.testing.expectEqualStrings(full.endpoint_resume_bytes, boundary.resume_bytes);
        try std.testing.expectEqual(full.endpoint_cursor_col, boundary.cursor_col);
        try std.testing.expectEqual(full.endpoint_pending_wrap, boundary.pending_wrap);
        checked += 1;
    }
    return checked;
}

test "the kept presentation state follows a window drop and a rewrite of earlier rows" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 10, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    var first_ids: [6]u32 = undefined;
    var kept: usize = 0;
    // Plain rows append; the tool rows after the first six update in place
    // as one group, and grouping them later rewrites rows before the boundary.
    for (0..24) |index| {
        const text = try alloc.print("\x1b[1mrow {d}\x1b[0m output line that wraps past the forty column edge\n", .{index});
        defer alloc.free(text);
        const class: transcript_runtime.RawEntryClass = if (index >= 6 and index < 9) .tool_status else .unknown_raw;
        const id = try h.shell.appendRawTranscriptEntryClassified(alloc, text, class);
        if (index < first_ids.len) first_ids[index] = id;
        try h.renderTranscriptFrame();
        kept += try expectKeptBoundariesMatchFullFeed(&h);
    }
    // The window drops the oldest entries: the anchor's flow is rebuilt.
    try std.testing.expect(try @import("transcript/store.zig").dropEntriesAtomic(&h.shell, alloc, &first_ids));
    for (0..6) |_| {
        try h.renderTranscriptFrame();
        kept += try expectKeptBoundariesMatchFullFeed(&h);
    }
    // Rows before the boundary change: grouping the tool rows rewrites them.
    h.shell.collapse_tool_calls = !h.shell.collapse_tool_calls;
    h.shell.markTranscriptDirty();
    for (0..12) |index| {
        try h.renderTranscriptFrame();
        kept += try expectKeptBoundariesMatchFullFeed(&h);
        const text = try alloc.print("after {d}\n", .{index});
        defer alloc.free(text);
        _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, text);
    }
    try std.testing.expect(kept >= 20);
}

fn paintSlotTestFrame(h: *Harness, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt) !void {
    h.frame_redraw = true;
    try renderTestFooter(h, input, approval, &h.frame_redraw);
    try h.flush();
}

test "a hidden transcript slot takes an agent's writes without touching the attached one" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 16, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "main first\n", true);
    try paintSlotTestFrame(&h, &input, &approval);
    try expectGridContains(&h, "main first");

    // A hidden agent's event is handled with its slot swapped in, and the
    // slot is swapped back before anything paints.
    var hidden: transcript_runtime.TranscriptSlot = .{};
    defer TranscriptRuntime.deinitSlot(&hidden, alloc);
    h.shell.swapSlot(&hidden);
    try h.shell.writeTranscript(alloc, &h.metrics, "child first\n", true);
    h.shell.swapSlot(&hidden);

    try h.shell.writeTranscript(alloc, &h.metrics, "main second\n", true);
    try paintSlotTestFrame(&h, &input, &approval);
    try expectGridContains(&h, "main first");
    try expectGridContains(&h, "main second");
    try expectGridNotContains(&h, "child first");
    try std.testing.expect(std.mem.find(u8, h.shell.notebook.transcript.items, "child first") == null);
    try std.testing.expect(std.mem.find(u8, hidden.notebook.transcript.items, "child first") != null);
    try std.testing.expect(std.mem.find(u8, hidden.notebook.transcript.items, "main") == null);
}

test "attaching a transcript slot and resetting the terminal shows only that transcript" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 16, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(alloc, &h.metrics, "main first\nmain second\n", true);
    try paintSlotTestFrame(&h, &input, &approval);

    var hidden: transcript_runtime.TranscriptSlot = .{};
    defer TranscriptRuntime.deinitSlot(&hidden, alloc);
    h.shell.swapSlot(&hidden);
    try h.shell.writeTranscript(alloc, &h.metrics, "child first\n", true);
    h.shell.swapSlot(&hidden);

    // Switch to the child: attach its slot and reprint.
    h.shell.swapSlot(&hidden);
    try h.shell.requestTerminalReset(&h.metrics);
    try paintSlotTestFrame(&h, &input, &approval);
    try expectGridContains(&h, "child first");
    try expectGridNotContains(&h, "main first");

    // The child streams more while it is on screen.
    try h.shell.writeTranscript(alloc, &h.metrics, "child second\n", true);
    try paintSlotTestFrame(&h, &input, &approval);
    try expectGridContains(&h, "child second");

    // Switch back to main: its transcript returns exactly as it was.
    h.shell.swapSlot(&hidden);
    try h.shell.requestTerminalReset(&h.metrics);
    try paintSlotTestFrame(&h, &input, &approval);
    try expectGridContains(&h, "main first");
    try expectGridContains(&h, "main second");
    try expectGridNotContains(&h, "child");
    try std.testing.expect(std.mem.find(u8, hidden.notebook.transcript.items, "child second") != null);
}

fn expectAllToolItemsVisible(
    alloc: Allocator,
    h: *Harness,
    probe: *PhysicalHistoryProbe,
    item_count: usize,
) !void {
    const screen = try captureTrimmedGrid(h, alloc);
    defer alloc.free(screen);
    for (1..item_count + 1) |i| {
        var marker_buf: [24]u8 = undefined;
        const marker = try std.mem.print(&marker_buf, "item-{d:0>2}.txt", .{i});
        if (std.mem.find(u8, probe.history.items, marker) == null and
            std.mem.find(u8, screen, marker) == null)
        {
            std.debug.print(
                "missing {s}: history_offset={d} visual_offset={d}\n",
                .{
                    marker,
                    h.shell.transcriptCommitDiagnostic().history_visual_offset,
                    h.shell.transcriptCommitDiagnostic().visual_offset,
                },
            );
            return error.MissingTranscriptRow;
        }
    }
}

fn setupPickerClosePastToolFloor(
    alloc: Allocator,
    h: *Harness,
    probe: *PhysicalHistoryProbe,
    input: *InputRuntime,
    approval: *approval_prompt.ApprovalPrompt,
    item_count: usize,
) !void {
    try h.shell.initViewport(&h.metrics, 1);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "intro 01\nintro 02\nintro 03\nintro 04\n",
        true,
    );
    h.frame_redraw = true;
    try renderTestFooter(h, input, approval, &h.frame_redraw);
    try capturePhysicalFrame(h, probe);

    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;
    h.frame_redraw = true;
    try renderTestFooter(h, input, approval, &h.frame_redraw);
    try capturePhysicalFrame(h, probe);

    _ = input.deletionState(null).delete(alloc, .character_left);
    const group = types.ToolPresentationGroupId{ .turn_id = 99, .anchor_step_id = 1 };
    for (1..item_count + 1) |i| {
        var call_buf: [24]u8 = undefined;
        var tool_buf: [24]u8 = undefined;
        var summary_buf: [32]u8 = undefined;
        const call_id = try std.mem.print(&call_buf, "read-hold-{d:0>2}", .{i});
        const tool_name = try std.mem.print(&tool_buf, "tool_{d:0>2}", .{i});
        const summary = try std.mem.print(&summary_buf, "Checked item-{d:0>2}.txt", .{i});
        const id = types.ToolLifecycleId{ .turn_id = 99, .call_id = call_id };
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .presentation_group_id = if (i == 1) null else group,
            .reconciles_provisional_call_id = null,
            .tool_name = tool_name,
            .activity_kind = .mcp,
        } });
        _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .completed, .summary = summary },
        } });
    }
    h.frame_redraw = true;
    try renderTestFooter(h, input, approval, &h.frame_redraw);
    try capturePhysicalFrame(h, probe);
    try expectAllToolItemsVisible(alloc, h, probe, item_count);
}

test "a picker close past a tool finality floor keeps all rows visible during committed growth" {
    const alloc = std.testing.allocator;
    const item_count: usize = 30;
    var h = try Harness.init(alloc, 100, 32, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try setupPickerClosePastToolFloor(alloc, &h, &probe, &input, &approval, item_count);

    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        "COMMITTED_REPLY_01\nCOMMITTED_REPLY_02\nCOMMITTED_REPLY_03\n",
    );
    h.shell.notebook.transcript_release = h.shell.notebook.transcript_release.with_assistant_tail_writable(false);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try capturePhysicalFrame(&h, &probe);
    try expectAllToolItemsVisible(alloc, &h, &probe, item_count);
}

test "a picker close past a tool finality floor keeps all rows visible during provisional tail growth" {
    const alloc = std.testing.allocator;
    const item_count: usize = 30;
    var h = try Harness.init(alloc, 100, 32, 4);
    defer h.deinit();
    var probe = try PhysicalHistoryProbe.init(h.vt.cols, h.vt.rows);
    defer probe.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try setupPickerClosePastToolFloor(alloc, &h, &probe, &input, &approval, item_count);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    try processor.push(alloc, "PROVISIONAL_TAIL_LINE", &committed);
    try applyProvisionalTail(&h, &processor);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try capturePhysicalFrame(&h, &probe);
    try expectAllToolItemsVisible(alloc, &h, &probe, item_count);
}

fn expectGridExcludes(h: *Harness, needle: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(h.alloc);
    var r: u16 = 1;
    while (r <= h.vt.rows) : (r += 1) {
        buf.clearRetainingCapacity();
        try h.vt.rowText(r, &buf);
        try std.testing.expect(std.mem.find(u8, buf.items, needle) == null);
    }
}

fn expectGridJoinedContains(h: *Harness, needle: []const u8) !void {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(h.alloc);
    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(h.alloc);
    var r: u16 = 1;
    while (r <= h.vt.rows) : (r += 1) {
        row_buf.clearRetainingCapacity();
        try h.vt.rowTextTrimmed(r, &row_buf);
        if (row_buf.items.len > 0) {
            if (joined.items.len > 0) try joined.append(h.alloc, ' ');
            try joined.appendSlice(h.alloc, row_buf.items);
        }
    }
    if (std.mem.find(u8, joined.items, needle) != null) return;
    std.debug.print("joined grid did not contain '{s}':\n{s}\n", .{ needle, joined.items });
    return error.TestExpectedGridText;
}

test "a tall resumed transcript holds pending restore until its first frame commits, then renders notice and composer" {
    const alloc = std.testing.allocator;
    const app_session_runtime = @import("../core/app/app_session_runtime.zig");
    const restore_test_controls = @import("../core/app/restore_test_controls.zig");
    const session_adapter = @import("../core/session/session_adapter.zig");
    const session_persistence = @import("../core/session/session_persistence.zig");

    const VtRestoreApp = struct {
        alloc: Allocator,
        main_agent: struct {
            session_persistence: session_persistence.Persistence = .{},
            pending_images: std.ArrayList(types.ImageAttachment) = .empty,
            next_image_id: usize = 1,
        } = .{},
        input_runtime: InputRuntime = .{},
        shell: TranscriptRuntime,
        metrics: Metrics = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, flush_notice: bool) !void {
            try self.shell.writeNotice(self.alloc, &self.metrics, notice, flush_notice);
        }
    };

    for ([_]u16{ 40, 80, 120 }) |cols| {
        var h = try Harness.init(alloc, cols, 24, 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);

        try h.tmp.dir.createDir(io_mod.getIo(), "home", .default_dir);
        try h.tmp.dir.createDir(io_mod.getIo(), "ws", .default_dir);
        const home = try io_mod.dirRealpathAlloc(alloc, h.tmp.dir, "home");
        defer alloc.free(home);
        const ws = try io_mod.dirRealpathAlloc(alloc, h.tmp.dir, "ws");
        defer alloc.free(ws);

        var store = try session_adapter.Store.open(alloc, home);
        defer store.deinit(alloc);
        const sid = blk: {
            var model = "test-model".*;
            const writer = try session_adapter.Session.create(alloc, &store, ws, .app, .{
                .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
                .language = types.ConversationLanguage.default(),
                .permission_state = .{},
            });
            defer writer.close();
            try writer.commitTurn(.{ .assistant = .{
                .user = .{ .text = @constCast("turn one") },
                .assistant = @constCast("done"),
            } }, types.ConversationLanguage.default());
            _ = try writer.recordInputAccepted("P2");
            _ = try writer.recordInputAccepted("P3");
            break :blk try alloc.dupe(u8, writer.id());
        };
        defer alloc.free(sid);

        var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &h.shell, 0, 1);
        errdefer projection.deinit();
        for (0..80) |i| {
            var buf: [64]u8 = undefined;
            const line = try std.mem.print(&buf, "resumed history line {d}\n", .{i});
            _ = try projection.appendRawClassified(line, .unknown_raw);
        }
        try projection.finalize();
        projection.install(&h.shell);
        try std.testing.expect(h.shell.flow_unwritten);

        const reopened = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = sid }, ws, .app);
        var vt_app = VtRestoreApp{
            .alloc = alloc,
            .shell = h.shell,
        };
        h.shell = .{ .layout = h.shell.layout };
        defer {
            vt_app.input_runtime.deinit(alloc);
            for (vt_app.agent().pending_images.items) |img| types.freeImageAttachment(alloc, img);
            vt_app.agent().pending_images.deinit(alloc);
            vt_app.agent().session_persistence.pending_input_restore.deinit();
            if (vt_app.agent().session_persistence.v2) |v2| v2.close();
            h.shell = vt_app.shell;
        }
        vt_app.agent().session_persistence.v2 = reopened;
        try vt_app.agent().session_persistence.pending_input_restore.queue(
            reopened.id(),
            reopened.pendingInputsReader(),
        );

        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);

        // Start and await the background scan before the first frame: the
        // restore waits while the installed flow has no committed frame.
        try vt_app.agent().session_persistence.pending_input_restore.startQueued();
        restore_test_controls.awaitRunning(&vt_app.agent().session_persistence.pending_input_restore);
        try app_session_runtime.Runtime(VtRestoreApp).pollPendingInputRestore(&vt_app, vt_app.agent());
        try std.testing.expectEqualStrings("", vt_app.input_runtime.edit_state.input.items);

        // Frame 1 paints the live view and commits stable, owing the history.
        std.mem.swap(TranscriptRuntime, &h.shell, &vt_app.shell);
        try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, defaultFooterContext(&vt_app.input_runtime));
        std.mem.swap(TranscriptRuntime, &h.shell, &vt_app.shell);
        try h.flush();
        try std.testing.expectEqual(
            transcript_runtime.TranscriptCommitDiagnosticState.stable,
            vt_app.shell.transcriptCommitDiagnostic().state,
        );
        try std.testing.expect(!vt_app.shell.flow_unwritten);

        var settled = false;
        var frame: usize = 0;
        while (frame < 400) : (frame += 1) {
            try app_session_runtime.Runtime(VtRestoreApp).pollPendingInputRestore(&vt_app, vt_app.agent());
            std.mem.swap(TranscriptRuntime, &h.shell, &vt_app.shell);
            const render_result = renderTestFooterWithContext(&h, &approval, &h.frame_redraw, defaultFooterContext(&vt_app.input_runtime));
            std.mem.swap(TranscriptRuntime, &h.shell, &vt_app.shell);
            try render_result;
            try h.flush();

            const handoff_pending = vt_app.shell.flow_unwritten or
                vt_app.shell.transcriptCommitDiagnostic().state == .recovering;
            if (handoff_pending) {
                try std.testing.expectEqualStrings("", vt_app.input_runtime.edit_state.input.items);
                try expectGridExcludes(&h, "were not delivered.");
            } else if (vt_app.agent().session_persistence.pending_input_restore.state == .idle and
                vt_app.shell.transcriptCommitDiagnostic().state == .stable)
            {
                settled = true;
                break;
            }
        }
        try std.testing.expect(settled);

        try std.testing.expectEqualStrings("P2\n\nP3", vt_app.input_runtime.edit_state.input.items);
        try expectGridJoinedContains(&h, "were not delivered.");
        try expectGridContains(&h, "P2");
        try expectGridContains(&h, "P3");

        std.mem.swap(TranscriptRuntime, &h.shell, &vt_app.shell);
        const resize_result = h.driveResize(cols, 28, 4, true);
        if (resize_result) |_| {
            try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, defaultFooterContext(&vt_app.input_runtime));
        } else |err| {
            std.mem.swap(TranscriptRuntime, &h.shell, &vt_app.shell);
            return err;
        }
        std.mem.swap(TranscriptRuntime, &h.shell, &vt_app.shell);
        try h.flush();
        try expectGridJoinedContains(&h, "were not delivered.");
        try expectGridContains(&h, "P2");
        try expectGridContains(&h, "P3");
    }
}

test "a tall live tool group is measured in displayed rows, not tool calls" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 44, 14, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    for (0..20) |i| {
        var buf: [16]u8 = undefined;
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = try std.mem.print(&buf, "read-{d}", .{i}) };
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .presentation_group_id = group,
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
            .arguments_json = "{\"path\":\"café界.txt\"}",
        } });
        _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = id, .outcome = .{ .kind = .completed, .summary = "Read café界.txt" } } });
    }
    try std.testing.expectEqual(@as(usize, 1), try paintCompactGroup(&h, 1));
    var source = try h.shell.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), source.finality.tool_turn_floors.len);
    try std.testing.expectEqual(@as(usize, 0), source.finality.tool_turn_floors[0].start_byte);
}

test "a tall live tool group never commits a streaming status to scrollback" {
    try checkStreamingGroup(0);
    try checkStreamingGroup(8);
}

fn checkStreamingGroup(completed: usize) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 85, 16, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(85, 16);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, alloc, .{ .text = try alloc.dupe(u8, "Update these files.") });
    try fillFrame(&h, &screen, &input, &approval);
    for (0..completed) |i| {
        var name: [32]u8 = undefined;
        var arg: [64]u8 = undefined;
        var text: [64]u8 = undefined;
        const path = try std.mem.print(&name, "item-{d:0>2}.txt", .{i});
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = path };
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .presentation_group_id = group,
            .reconciles_provisional_call_id = null,
            .tool_name = "write_file",
            .activity_kind = .write,
            .arguments_json = try std.mem.print(&arg, "{{\"path\":\"{s}\"}}", .{path}),
        } });
        _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = id, .outcome = .{ .kind = .completed, .summary = try std.mem.print(&text, "Wrote {s}", .{path}) } } });
        try fillFrame(&h, &screen, &input, &approval);
    }
    var paths: [18]["file-00.txt".len]u8 = undefined;
    var args: [18]["{\"path\":\"file-00.txt\"}".len]u8 = undefined;
    for (&paths, &args, 0..) |*name, *arg, i| {
        const path = try std.mem.print(name, "file-{d:0>2}.txt", .{i});
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = path };
        _ = try h.shell.applyToolLifecycle(alloc, .{ .provisional = .{
            .id = id,
            .presentation_group_id = group,
            .tool_name = "write_file",
            .activity_kind = .write,
            .arguments_json = try std.mem.print(arg, "{{\"path\":\"{s}\"}}", .{path}),
        } });
        var text: [64]u8 = undefined;
        _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = try std.mem.print(&text, "● Writing {s}", .{path}) } });
        try fillFrame(&h, &screen, &input, &approval);
        try expectGridContains(&h, path);
        if (i > 0 and completed == 0) try expectGridContains(&h, "● Preparing");
        for (screen.rows.items) |line| {
            try std.testing.expect(std.mem.find(u8, line, "Writing") == null);
            try std.testing.expect(std.mem.find(u8, line, "Preparing") == null);
        }
    }
    if (completed == 0) {
        try expectGridContains(&h, "Preparing 18 tool calls · showing last");
    } else {
        try expectGridContains(&h, "Writing file-17.txt");
    }
    for (&paths, &args) |*name, *arg| {
        const path = name[0..];
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = path };
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .presentation_group_id = group,
            .reconciles_provisional_call_id = null,
            .tool_name = "write_file",
            .activity_kind = .write,
            .arguments_json = arg,
        } });
        var text: [64]u8 = undefined;
        _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = id, .outcome = .{ .kind = .completed, .summary = try std.mem.print(&text, "Wrote {s}", .{path}) } } });
    }
    // Close the turn so the single final header and all completed rows enter scrollback (UI-4.11).
    _ = try h.shell.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 1, .outcome = .completed } });
    try h.shell.finishLifecycleBatch(alloc);
    for (0..8) |_| try fillFrame(&h, &screen, &input, &approval);
    try expectFillScrollbackIsStore(&h, &screen, &.{});
    try expectLiveWrites(&h, &screen, completed);
    for (screen.rows.items) |line| {
        try std.testing.expect(std.mem.find(u8, line, "Writing") == null);
        try std.testing.expect(std.mem.find(u8, line, "Preparing") == null);
    }
    try expectGridContains(&h, "Wrote file-17.txt");
}

test "a settled resize reset during a tall live tool batch holds unfinalized rows out of scrollback" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 85, 16, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(85, 16);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, alloc, .{ .text = try alloc.dupe(u8, "Change the files.") });
    try fillFrame(&h, &screen, &input, &approval);

    var paths: [24]["file-00.txt".len]u8 = undefined;
    var args: [24]["{\"path\":\"file-00.txt\"}".len]u8 = undefined;
    for (&paths, &args, 0..) |*name, *arg, i| {
        const path = try std.mem.print(name, "file-{d:0>2}.txt", .{i});
        _ = try std.mem.print(arg, "{{\"path\":\"{s}\"}}", .{path});
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = path };
        if (i < 6) {
            _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = id,
                .presentation_group_id = group,
                .reconciles_provisional_call_id = null,
                .tool_name = "write_file",
                .activity_kind = .write,
                .arguments_json = arg,
            } });
            var text: [64]u8 = undefined;
            _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
                .id = id,
                .outcome = .{ .kind = .completed, .summary = try std.mem.print(&text, "Wrote {s}", .{path}) },
            } });
        } else {
            _ = try h.shell.applyToolLifecycle(alloc, .{ .provisional = .{
                .id = id,
                .presentation_group_id = group,
                .tool_name = "write_file",
                .activity_kind = .write,
                .arguments_json = arg,
            } });
            var text: [64]u8 = undefined;
            _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{
                .id = id,
                .text = try std.mem.print(&text, "● Writing {s}", .{path}),
            } });
        }
        try fillFrame(&h, &screen, &input, &approval);
    }

    // Complete through file-20 and leave file-21 running so the live group is
    // taller than the resized 99x22 viewport with a "Writing files" header.
    for (6..21) |i| {
        const path = paths[i][0..];
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = path };
        _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .presentation_group_id = group,
            .reconciles_provisional_call_id = path,
            .tool_name = "write_file",
            .activity_kind = .write,
            .arguments_json = args[i][0..],
        } });
        var text: [64]u8 = undefined;
        _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .completed, .summary = try std.mem.print(&text, "Wrote {s}", .{path}) },
        } });
    }
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = paths[21][0..] },
        .presentation_group_id = group,
        .reconciles_provisional_call_id = paths[21][0..],
        .tool_name = "write_file",
        .activity_kind = .write,
        .arguments_json = args[21][0..],
    } });
    try fillFrame(&h, &screen, &input, &approval);

    // Fire a settled resize reset mid-batch while file-21 is still running.
    try screen.grid.resize(99, 22);
    try h.vt.resize(99, 22);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(99, 22, 4), true, null);
    for (0..4) |_| try fillFrame(&h, &screen, &input, &approval);
    for (screen.rows.items) |line| {
        if (std.mem.find(u8, line, "Writing") != null or std.mem.find(u8, line, "Preparing") != null) {
            std.debug.print("unexpected live row in scrollback: {s}\n", .{line});
            return error.TestExpectedEqual;
        }
    }

    // Finish the remaining calls and close the turn; scrollback gets one final header.
    for (21..24) |i| {
        const path = paths[i][0..];
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = path };
        if (i > 21) {
            _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = id,
                .presentation_group_id = group,
                .reconciles_provisional_call_id = path,
                .tool_name = "write_file",
                .activity_kind = .write,
                .arguments_json = args[i][0..],
            } });
        }
        var text: [64]u8 = undefined;
        _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .completed, .summary = try std.mem.print(&text, "Wrote {s}", .{path}) },
        } });
    }
    _ = try h.shell.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 1, .outcome = .completed } });
    try h.shell.finishLifecycleBatch(alloc);
    for (0..8) |_| try fillFrame(&h, &screen, &input, &approval);

    try expectFillScrollbackIsStore(&h, &screen, &.{});
    var all = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
    defer freeFillRows(alloc, &all);
    var wrote_headers: usize = 0;
    for (all.items) |line| {
        if (std.mem.find(u8, line, "● Wrote files") != null) wrote_headers += 1;
        try std.testing.expect(std.mem.find(u8, line, "Writing") == null);
        try std.testing.expect(std.mem.find(u8, line, "Preparing") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), wrote_headers);
    try expectGridContains(&h, "Wrote file-23.txt");
}

fn expectLiveWrites(h: *Harness, screen: *FillScrollback, count: usize) !void {
    var rows = try screen.allRows(h.alloc, h.shell.committed_frame_layout.transcript_area.bottom);
    defer freeFillRows(h.alloc, &rows);
    var next: usize = 0;
    var follows_group = false;
    for (rows.items) |row| {
        const child = std.mem.startsWith(u8, row, "├") or std.mem.startsWith(u8, row, "└");
        if (child and !follows_group) {
            std.debug.print("{d} calls: orphan row {s}\n", .{ count, row });
            return error.MissingToolHeader;
        }
        follows_group = std.mem.startsWith(u8, row, "●") or std.mem.startsWith(u8, row, "├");
        if (std.mem.find(u8, row, "item-") == null) continue;
        var name: [32]u8 = undefined;
        const expected = try std.mem.print(&name, "item-{d:0>2}.txt", .{next});
        if (std.mem.find(u8, row, expected) == null) {
            std.debug.print("{d} calls: expected {s}, found {s}\n", .{ count, expected, row });
            return error.MissingTranscriptRow;
        }
        next += 1;
    }
    try std.testing.expectEqual(count, next);
}

test "a tall live tool group keeps one header and releases all rows when the turn ends" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 44, 92, 136 }) |cols| {
        var h = try Harness.init(alloc, cols, 14, 4);
        defer h.deinit();
        var screen = try FillScrollback.init(cols, 14);
        defer screen.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try h.shell.initViewport(&h.metrics, 1);
        _ = try transcript_store.appendUserTurnOwnedForTest(&h.shell, alloc, .{ .text = try alloc.dupe(u8, "Update these files.") });
        try fillFrame(&h, &screen, &input, &approval);
        const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
        for (0..24) |i| {
            var name: [32]u8 = undefined;
            var args: [64]u8 = undefined;
            var text: [64]u8 = undefined;
            const path = try std.mem.print(&name, "item-{d:0>2}.txt", .{i});
            const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = path };
            _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = id,
                .presentation_group_id = group,
                .reconciles_provisional_call_id = null,
                .tool_name = "write_file",
                .activity_kind = .write,
                .arguments_json = try std.mem.print(&args, "{{\"path\":\"{s}\"}}", .{path}),
            } });
            _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = try std.mem.print(&text, "● Writing {s}", .{path}) } });
            const burst = cols == 136;
            if (!burst or i == 23) try fillFrame(&h, &screen, &input, &approval);
            if (i == 23) {
                try expectGridContains(&h, "Writing item-23.txt");
                var live = try h.shell.prepareTranscriptSource(alloc, null);
                defer live.deinit(alloc);
                try std.testing.expectEqual(@as(usize, 1), live.finality.tool_turn_floors.len);
                const floor = live.finality.tool_turn_floors[0].start_byte;
                try std.testing.expect(std.mem.find(u8, live.bytes[floor..], "item-00.txt") != null);
                try std.testing.expect(std.mem.find(u8, live.bytes[floor..], "item-23.txt") != null);
            }
            _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{ .id = id, .outcome = .{
                .kind = .completed,
                .summary = try std.mem.print(&text, "Wrote {s}", .{path}),
            } } });
            if (!burst or i == 23) try fillFrame(&h, &screen, &input, &approval);
        }
        _ = try h.shell.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 1, .outcome = .completed } });
        try h.shell.finishLifecycleBatch(alloc);
        for (0..8) |_| try fillFrame(&h, &screen, &input, &approval);
        try expectGridContains(&h, "Wrote item-23.txt");
        try expectFillScrollbackIsStore(&h, &screen, &.{});
        try expectLiveWrites(&h, &screen, 24);
    }
}

test "a tool group that grows past the screen reaches scrollback with its final header" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 44, 13, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(44, 13);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    try fillFrame(&h, &screen, &input, &approval);
    // The group's header leaves the screen while more calls join it, so its
    // count changes on rows no screen shows.
    for (0..30) |i| {
        var buf: [48]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "● Read file {d}\n", .{i}), .tool_status);
        try fillFrame(&h, &screen, &input, &approval);
    }
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "● Read one more\n", .tool_status);
    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        try std.testing.expect(frames < 8);
        try fillFrame(&h, &screen, &input, &approval);
    }
    // A row reaches scrollback only once it stops changing, so the header a
    // person scrolls back to has the final count, once.
    var headers: usize = 0;
    for (screen.rows.items) |row| {
        if (std.mem.find(u8, row, "tool calls") == null) continue;
        headers += 1;
        try std.testing.expectEqualStrings("● 31 tool calls", row);
    }
    try std.testing.expectEqual(@as(usize, 1), headers);
    try expectFillScrollbackIsStore(&h, &screen, &.{});
}

/// Installs `lines` numbered rows as a resume does, with a slice budget that
/// takes several frames to write them all.
fn installNumberedHistoryForTest(h: *Harness, lines: usize) !void {
    var projection = try resume_projection.ResumeProjection.initEmpty(h.alloc, &h.shell, 0, 1);
    defer projection.deinit();
    for (0..lines) |i| {
        var buf: [64]u8 = undefined;
        _ = try projection.appendRawClassified(try std.mem.print(&buf, "history row {d:0>5} with some words\n", .{i}), .unknown_raw);
    }
    try projection.finalize();
    projection.install(&h.shell);
}

/// Runs a resumed fill the way fx's event loop does: after the first frame,
/// a frame runs only when one is asked for. After a frame the terminal took
/// only part of, the frame coordinator keeps the frame's requests, so the
/// next frame runs anyway. `partial_frame` names that frame, if any.
fn expectPartialFrameKeepsOwedRows(partial_frame: ?usize, cut: PartialFrameSink) !void {
    if (partial_frame) |frame| return expectFillSteps(&.{.{ .frame = frame, .cut = cut }});
    return expectFillSteps(&.{});
}

/// What happens before or at one frame of a resumed fill: live rows land
/// before it, and the terminal takes only part of it when `cut` is set.
const FillStepAt = struct {
    frame: usize,
    /// Tool rows, which land as their own entries.
    live_rows: usize = 0,
    /// Raw rows, which extend the flow's last bytes.
    raw_rows: usize = 0,
    /// The terminal's new width, applied before the frame as a resize is.
    resize_cols: ?u16 = null,
    /// Esc's lines: "Cancelling…" lands as the replaceable last row, and
    /// "Cancelled" replaces it in place.
    cancel: enum { none, cancelling, cancelled } = .none,
    /// Ctrl+O's full transcript opens (true) or closes (false) before the
    /// step's cancel.
    full_transcript: ?bool = null,
    /// The anchor is invalidated, as a rewrite that cannot keep it does.
    invalidate: bool = false,
    /// A line that lands as the replaceable last row, as a status line does.
    tail_append: ?[]const u8 = null,
    /// The replaceable last row's new text, replaced in place.
    tail: ?[]const u8 = null,
    /// The step's change lands while the anchor still holds a published
    /// projection, which a receipt releases after it.
    published: bool = false,
    cut: ?PartialFrameSink = null,
};

/// Whether `h`'s stable anchor owes rows behind the live view that only the
/// history replay writes.
fn fillRowsOwedBehindView(h: *const Harness) bool {
    return switch (h.shell.transcript_commit_state) {
        .stable => |anchor| anchor.history_catchup_pending and
            !anchor.normal_buffer_recovery_pending and
            anchor.visual_offset > anchor.history_visual_offset,
        .invalid, .recovering => false,
    };
}

fn committedRetentionIdentityForTest(h: *Harness) ?*source_preparation.RetentionIdentity {
    return switch (h.shell.transcript_commit_state) {
        .stable => |*anchor| &anchor.retention_identity,
        .recovering => |*receipt| &receipt.retention_identity,
        .invalid => null,
    };
}

/// Marks the store's last entry as published on the committed anchor, as a
/// projection that no receipt has released yet is.
fn publishLastEntryForTest(h: *Harness) !void {
    const entries = h.shell.notebook.entries.items;
    try std.testing.expect(entries.len > 0);
    const identity = committedRetentionIdentityForTest(h) orelse return error.TestNoCommittedAnchor;
    h.alloc.free(identity.publication_entries);
    identity.publication_entries = &.{};
    identity.publication_entries = try h.alloc.dupe(u32, &.{entries[entries.len - 1].id()});
}

/// Releases what `publishLastEntryForTest` published, as a receipt does.
fn releasePublishedForTest(h: *Harness) void {
    const identity = committedRetentionIdentityForTest(h) orelse return;
    h.alloc.free(identity.publication_entries);
    identity.publication_entries = &.{};
}

/// The screen's transcript rows are the store's last rows, with at most the
/// cursor's blank row below them, and fill every row above the footer. A
/// frame that holds the view on rows above the store's end shows fewer rows,
/// with the footer moved up under them or blank rows below them
/// (`tests/tla/flow_ledger/FlowLedger.tla` LiveShown).
fn expectFillLiveViewShown(h: *Harness, screen: *FillScrollback, frame: usize) !void {
    const alloc = h.alloc;
    var expected = try fillStoreRows(h);
    defer freeFillRows(alloc, &expected);
    const area = h.shell.committed_frame_layout.transcript_area;
    var shown: std.ArrayList([]u8) = .empty;
    defer freeFillRows(alloc, &shown);
    var row: u16 = area.top;
    while (row != 0 and row <= area.bottom) : (row += 1) {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try screen.grid.rowTextTrimmed(row, &text);
        try shown.append(alloc, try alloc.dupe(u8, text.items));
    }
    var blank_below: usize = 0;
    while (shown.items.len > 0 and shown.items[shown.items.len - 1].len == 0) {
        alloc.free(shown.pop().?);
        blank_below += 1;
    }
    var store_end = shown.items.len <= expected.items.len;
    if (store_end) {
        for (shown.items, expected.items[expected.items.len - shown.items.len ..]) |a, e| {
            if (!std.mem.eql(u8, a, e)) store_end = false;
        }
    }
    const full_area = area.bottom >= h.shell.layout.content_bottom or expected.items.len < h.shell.layout.content_bottom;
    if (store_end and blank_below <= 1 and full_area) return;
    std.debug.print("fill steps: frame {d} hides the live view: {d} rows shown, {d} blank below, store end shown={}, transcript rows {d}-{d} of {d}; {any}\n", .{ frame, shown.items.len, blank_below, store_end, area.top, area.bottom, h.shell.layout.content_bottom, h.shell.transcriptCommitDiagnostic() });
    for (shown.items, 0..) |text, index| std.debug.print("  screen {d}: [{s}]\n", .{ index, text });
    const tail_from = expected.items.len -| 4;
    for (expected.items[tail_from..], tail_from..) |text, index| std.debug.print("  store {d}: [{s}]\n", .{ index, text });
    return error.TestLiveViewHidden;
}

/// Runs a resumed fill with `steps`, frame by frame as fx's event loop does,
/// and checks that it ends `.stable` with every row once, in order, and that
/// no frame that leaves a recovery unchanged asks for another one
/// (`tests/tla/flow_ledger/FlowLedger.tla` NoBusyFrames, Completes).
fn expectFillSteps(steps: []const FillStepAt) !void {
    return expectFillStepsOver(400, steps);
}

/// `expectFillSteps` over a resumed history of `history_rows` rows.
fn expectFillStepsOver(history_rows: usize, steps: []const FillStepAt) !void {
    const alloc = std.testing.allocator;
    var last_step: usize = 0;
    for (steps) |step| last_step = @max(last_step, step.frame);
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    h.shell.history_slice_bytes = 1024;
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    try installNumberedHistoryForTest(&h, history_rows);
    var frames: usize = 0;
    var frame_due = true;
    var live: usize = 0;
    var cancel_line: u32 = 0;
    while (frames < 200) : (frames += 1) {
        if (frames > last_step and try fillWritten(&h)) break;
        // What lands before this frame asks for it as it does in fx.
        var cut: ?PartialFrameSink = null;
        for (steps) |step| if (step.frame == frames) {
            for (0..step.live_rows) |_| {
                live += 1;
                var line_buf: [48]u8 = undefined;
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "● Read live {d}\n", .{live}), .tool_status);
            }
            for (0..step.raw_rows) |_| {
                live += 1;
                var line_buf: [48]u8 = undefined;
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "live prefix row {d}\n", .{live}), .unknown_raw);
            }
            if (step.resize_cols) |cols| {
                try screen.grid.resize(cols, 12);
                try h.vt.resize(cols, 12);
                try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(cols, 12, 4), true, null);
            }
            if (step.full_transcript) |open| h.shell.full_transcript.depth = if (open) .full else .inline_mode;
            const owed_before = fillRowsOwedBehindView(&h);
            if (step.published) try publishLastEntryForTest(&h);
            switch (step.cancel) {
                .none => {},
                .cancelling => cancel_line = try h.shell.writeTurnCancelling(alloc, &h.metrics, .ask),
                .cancelled => try h.shell.finishTurnCancelling(alloc, &h.metrics, cancel_line, .ask),
            }
            if (step.invalidate) h.shell.invalidateTranscriptAnchor("fill_step");
            if (step.tail_append) |text| _ = try transcript_store.appendReplaceableTranscriptLine(&h.shell, alloc, &h.metrics, text);
            if (step.tail) |text| try std.testing.expect(try transcript_store.replaceTrailingTranscriptLine(&h.shell, alloc, &h.metrics, text));
            if (step.published) {
                // A rewrite that a published projection holds defers its
                // invalidation, and the deferral keeps the rows owed behind
                // the view owed too (`tests/tla/flow_ledger/FlowLedger.tla`
                // LiveShown, Completes).
                if (owed_before) try std.testing.expect(fillRowsOwedBehindView(&h));
                releasePublishedForTest(&h);
            }
            // A change while the full transcript is open keeps the rows owed
            // behind the view owed and takes no recovery, so the live view
            // shows again once it closes (`tests/tla/flow_ledger/FlowLedger.tla`
            // LiveShown, LiveReplace).
            if (h.shell.fullTranscriptActive() and owed_before) try std.testing.expect(fillRowsOwedBehindView(&h));
            cut = step.cut;
        };
        if (!frame_due and !h.shell.render_requests.hasPending()) {
            std.debug.print("fill steps: no frame asked for after frame {d}; {any}\n", .{ frames, h.shell.transcriptCommitDiagnostic() });
            return error.TestFillStalled;
        }
        frame_due = false;
        h.shell.render_requests.pending_reasons = .empty;
        h.shell.render_requests.clearPendingInvalidations();
        const before = h.shell.transcriptCommitDiagnostic();
        const resets = h.shell.terminal_reset_pending;
        if (cut) |taken| {
            var partial = taken;
            partial.file = h.file;
            partial.shell = &h.shell;
            h.shell.test_frame_sink = partial.sink();
            defer h.shell.test_frame_sink = null;
            fillFrame(&h, &screen, &input, &approval) catch |err| {
                std.debug.print("fill steps: the partial frame {d} failed: {s}; {any}\n", .{ frames, @errorName(err), h.shell.transcriptCommitDiagnostic() });
                return err;
            };
            try std.testing.expectEqual(.terminal_partial_write, h.last_frame.shadow_state);
            frame_due = true;
            continue;
        }
        fillFrame(&h, &screen, &input, &approval) catch |err| {
            std.debug.print("fill steps: frame {d} failed: {s}; {any}\n", .{ frames, @errorName(err), h.shell.transcriptCommitDiagnostic() });
            return err;
        };
        // The rows owed behind the view are on no screen, so the view can
        // always show the store's last rows.
        if (!h.shell.fullTranscriptActive() and fillRowsOwedBehindView(&h)) try expectFillLiveViewShown(&h, &screen, frames);
        // A frame that leaves a recovery as it was moved nothing, so it must
        // not ask for another frame: one that does spins.
        const after = h.shell.transcriptCommitDiagnostic();
        // A reset replays every row, so its stable anchor has written them all
        // (`tests/tla/flow_ledger/FlowLedger.tla` Resize, LedgerExact).
        if (resets and after.state == .stable) try std.testing.expectEqual(after.visual_offset, after.history_visual_offset);
        if (before.state == .recovering and after.state == .recovering and
            std.meta.eql(before, after) and h.shell.render_requests.hasPending())
        {
            std.debug.print("fill steps: frame {d} left the recovery unchanged and asked again; {any}\n", .{ frames, after });
            return error.TestBusyFrame;
        }
    }
    const diagnostic = h.shell.transcriptCommitDiagnostic();
    if (frames >= 200) std.debug.print("fill steps: rows still owed: {any}\n", .{diagnostic});
    try std.testing.expect(frames < 200);
    try std.testing.expectEqual(.stable, diagnostic.state);
    try expectFillScrollbackIsStore(&h, &screen, &.{});
    var markers: usize = 0;
    for (screen.rows.items) |row| {
        if (std.mem.startsWith(u8, row, "history row 00000")) markers += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), markers);
}

/// Runs the frames a resumed fill asks for, as fx's event loop does, until
/// none is asked for, and returns how many ran.
fn runAskedFillFrames(h: *Harness, screen: *FillScrollback, input: *const InputRuntime, approval: *const approval_prompt.ApprovalPrompt, limit: usize) !usize {
    var frames: usize = 0;
    while (h.shell.render_requests.hasPending()) : (frames += 1) {
        if (frames == limit) return error.TestFillDidNotPause;
        h.shell.render_requests.pending_reasons = .empty;
        h.shell.render_requests.clearPendingInvalidations();
        try fillFrame(h, screen, input, approval);
    }
    return frames;
}

/// How a pending Ctrl+O open ends without opening the screen.
const PendingOpenEnd = enum { cancelled, second_ctrl_o, failed };

test "a pending Ctrl+O open pauses a resumed fill after the frame it waits for, and an open that ends unopened resumes it" {
    // After fx reads Ctrl+O, at most one fill frame commits before the open:
    // the one already asked for, whose damage the open waits for. The page
    // the screen needs builds on its own, so more fill frames would only hold
    // the screen back (RULES.md H3).
    const alloc = std.testing.allocator;
    for ([_]PendingOpenEnd{ .cancelled, .second_ctrl_o, .failed }) |end| {
        var h = try Harness.init(alloc, 40, 12, 4);
        defer h.deinit();
        h.shell.history_slice_bytes = 1024;
        var screen = try FillScrollback.init(40, 12);
        defer screen.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try h.shell.initViewport(&h.metrics, 1);
        try installNumberedHistoryForTest(&h, 400);
        // The first frame shows the live view and asks for the frame that
        // writes the first slice, which asks for the next.
        try fillFrame(&h, &screen, &input, &approval);
        try fillFrame(&h, &screen, &input, &approval);
        try std.testing.expect(h.shell.historyCatchupPending());
        try std.testing.expect(h.shell.render_requests.hasPending());

        // No page for the screen is built yet, so the open waits for one.
        // The frame already asked for commits, and writes no history rows.
        const history_at_key = h.shell.transcriptCommitDiagnostic().history_visual_offset;
        try std.testing.expect(!h.shell.requestFullTranscriptOpen());
        try std.testing.expect(h.shell.full_transcript_open_request != null);
        try std.testing.expectEqual(@as(usize, 1), try runAskedFillFrames(&h, &screen, &input, &approval, 8));
        try std.testing.expect(h.shell.historyCatchupPending());
        try std.testing.expectEqual(history_at_key, h.shell.transcriptCommitDiagnostic().history_visual_offset);
        // A frame drawn for anything else meanwhile, such as the footer,
        // writes none either.
        h.shell.render_requests.request(.footer);
        _ = try runAskedFillFrames(&h, &screen, &input, &approval, 8);
        try std.testing.expectEqual(history_at_key, h.shell.transcriptCommitDiagnostic().history_visual_offset);

        switch (end) {
            // Esc before the screen opens.
            .cancelled => try std.testing.expect(h.shell.cancelPendingFullTranscriptOpen()),
            .second_ctrl_o => try std.testing.expect(!h.shell.requestFullTranscriptOpen()),
            .failed => {
                h.shell.full_transcript_failure_pending = true;
                try std.testing.expect(h.shell.takeFullTranscriptPreparationFailure());
            },
        }
        try std.testing.expect(h.shell.full_transcript_open_request == null);
        // The fill goes on by itself until every row is written once, in order.
        _ = try runAskedFillFrames(&h, &screen, &input, &approval, 200);
        try std.testing.expect(try fillWritten(&h));
        try std.testing.expectEqual(.stable, h.shell.transcriptCommitDiagnostic().state);
        try expectFillScrollbackIsStore(&h, &screen, &.{});
    }
}

test "a resumed fill asks for every frame it needs, from the first" {
    // The first frame paints the live view and writes no history row, so it
    // must ask for the frame that writes the first slice; an idle terminal
    // has no other event that would draw it.
    try expectPartialFrameKeepsOwedRows(null, .{ .file = undefined });
}

test "a partial frame in the middle of a resumed fill keeps every owed row owed" {
    // The terminal takes the history rows and all but the last bytes of the
    // live view behind them.
    try expectPartialFrameKeepsOwedRows(2, .{ .file = undefined, .leave = 16 });
}

test "a frame the terminal took none of in the middle of a resumed fill keeps every owed row owed" {
    // Nothing of the frame reaches the terminal, so its history slice never
    // reached scrollback; scrolling the live view cannot write it.
    try expectPartialFrameKeepsOwedRows(2, .{ .file = undefined, .accept = 0 });
}

test "a live row between a partial frame and its recovery: the fill still ends stable" {
    // The terminal takes the history rows and all but the last bytes of the
    // live view; a live row lands before the next frame.
    try expectFillSteps(&.{
        .{ .frame = 2, .cut = .{ .file = undefined, .leave = 16 } },
        .{ .frame = 3, .raw_rows = 1 },
    });
    try expectFillSteps(&.{
        .{ .frame = 2, .cut = .{ .file = undefined, .leave = 16 } },
        .{ .frame = 3, .live_rows = 1 },
    });
}

test "a live row after a frame the terminal took none of: the fill still ends stable" {
    try expectFillSteps(&.{
        .{ .frame = 2, .cut = .{ .file = undefined, .accept = 0 } },
        .{ .frame = 3, .raw_rows = 1 },
    });
}

test "two live rows during the recovery from a partial frame: no row is planned as a scroll" {
    try expectFillSteps(&.{
        .{ .frame = 2, .cut = .{ .file = undefined, .leave = 16 } },
        .{ .frame = 3, .raw_rows = 1 },
        .{ .frame = 4, .raw_rows = 1 },
    });
}

test "two partial frames in a row: the fill still ends stable" {
    try expectFillSteps(&.{
        .{ .frame = 2, .cut = .{ .file = undefined, .leave = 16 } },
        .{ .frame = 3, .cut = .{ .file = undefined, .accept = 0 } },
    });
}

test "a partial frame, a live row, a second partial frame while recovering, then more live rows" {
    try expectFillSteps(&.{
        .{ .frame = 2, .cut = .{ .file = undefined, .leave = 16 } },
        .{ .frame = 3, .raw_rows = 1, .cut = .{ .file = undefined, .accept = 0 } },
        .{ .frame = 4, .raw_rows = 2 },
        .{ .frame = 5, .live_rows = 1 },
    });
}

test "a live row while fx recovers from a cut after the last history slice: the rows the view passes stay owed" {
    // Frame 1 writes every owed row of a short history in one slice, and the
    // terminal takes all of them but not the repaint after them. The live
    // row that lands before the recovery moves the view past rows that
    // reached no scrollback; they stay owed and the fill still ends stable.
    try expectFillStepsOver(20, &.{
        .{ .frame = 1, .cut = .{ .file = undefined, .leave = 8 } },
        .{ .frame = 2, .raw_rows = 1 },
    });
    try expectFillStepsOver(20, &.{
        .{ .frame = 1, .cut = .{ .file = undefined, .leave = 8 } },
        .{ .frame = 2, .live_rows = 2 },
    });
}

test "two partial frames after the last history slice, then live rows: the rows the view passes stay owed" {
    // Frame 1 writes the last owed rows and is cut in its repaint; the
    // recovery frame is cut too, so a recovery recovers from a recovery.
    // Frame 1 leaves 64 bytes of its repaint, so the recovery has rows to
    // send: the last 8 bytes are only what the cut's cleanup restores.
    try expectFillStepsOver(20, &.{
        .{ .frame = 1, .cut = .{ .file = undefined, .leave = 64 } },
        .{ .frame = 2, .cut = .{ .file = undefined, .accept = 0 } },
        .{ .frame = 3, .raw_rows = 1 },
    });
    try expectFillStepsOver(20, &.{
        .{ .frame = 1, .cut = .{ .file = undefined, .leave = 64 } },
        .{ .frame = 2, .cut = .{ .file = undefined, .leave = 32 } },
        .{ .frame = 3, .live_rows = 2 },
    });
}

/// `n` partial frames in a row from `first`, the first cut `first_cut` and
/// the rest taking none or all but 32 bytes of their frame by `pattern`'s
/// bits, then raw and tool rows. A frame after a cut sends only what the
/// terminal did not take, and its last bytes are what the cut's cleanup
/// restores, so a cut that leaves more of it keeps rows for the next frame. With `rows_between` a raw row also lands
/// before each cut after the first.
fn expectCutsInARow(history_rows: usize, first: usize, first_cut: PartialFrameSink, n: usize, pattern: u8, rows_between: bool) !void {
    var steps: [8]FillStepAt = undefined;
    var len: usize = 0;
    steps[len] = .{ .frame = first, .cut = first_cut };
    len += 1;
    for (1..n) |k| {
        const cut: PartialFrameSink = if (pattern >> @intCast(k - 1) & 1 == 0)
            .{ .file = undefined, .accept = 0 }
        else
            .{ .file = undefined, .leave = 32 };
        steps[len] = .{ .frame = first + k, .cut = cut, .raw_rows = if (rows_between) 1 else 0 };
        len += 1;
    }
    steps[len] = .{ .frame = first + n, .raw_rows = 1, .live_rows = 1 };
    len += 1;
    steps[len] = .{ .frame = first + n + 1, .live_rows = 2 };
    len += 1;
    expectFillStepsOver(history_rows, steps[0..len]) catch |err| {
        std.debug.print("cuts in a row: history={d} first={d} n={d} pattern={b} rows_between={}\n", .{ history_rows, first, n, pattern, rows_between });
        return err;
    };
}

test "two to four partial frames in a row, after the last history slice and in the middle of a fill, then live rows: the fill ends stable" {
    for (2..5) |n| {
        for (0..@as(u8, 1) << @intCast(n - 1)) |pattern| {
            for ([_]bool{ false, true }) |rows_between| {
                try expectCutsInARow(20, 1, .{ .file = undefined, .leave = 64 }, n, @intCast(pattern), rows_between);
                try expectCutsInARow(400, 2, .{ .file = undefined, .leave = 64 }, n, @intCast(pattern), rows_between);
            }
        }
    }
}

test "a resize between a cut after the last history slice and its recovery, then live rows: every row lands once" {
    // The resize's one-frame replay writes every row at the new width, so
    // the recovery's debt at the old width is not carried over. Frame 1
    // leaves 64 bytes of its repaint, so the recovery has rows to send.
    try expectFillStepsOver(20, &.{
        .{ .frame = 1, .cut = .{ .file = undefined, .leave = 8 } },
        .{ .frame = 2, .resize_cols = 32 },
        .{ .frame = 3, .raw_rows = 1, .live_rows = 1 },
    });
    try expectFillStepsOver(20, &.{
        .{ .frame = 1, .cut = .{ .file = undefined, .leave = 64 } },
        .{ .frame = 2, .cut = .{ .file = undefined, .accept = 0 } },
        .{ .frame = 3, .resize_cols = 52, .raw_rows = 1 },
        .{ .frame = 4, .live_rows = 2 },
    });
}

test "Esc's Cancelling row replaced in the middle of a resumed fill keeps every owed row owed" {
    // "Cancelled" replaces the live "Cancelling…" row while history rows are
    // still owed above the view. Only the live view changes, so the debt
    // stays and every history row still lands once
    // (`tests/tla/flow_ledger/FlowLedger.tla` LiveReplace).
    try expectFillSteps(&.{
        .{ .frame = 1, .cancel = .cancelling },
        .{ .frame = 2, .cancel = .cancelled },
    });
    try expectFillSteps(&.{
        .{ .frame = 2, .cancel = .cancelling },
        .{ .frame = 3, .cancel = .cancelled, .live_rows = 1 },
        .{ .frame = 4, .live_rows = 2 },
    });
}

test "the /trace report shows that a rewrite kept the rows owed behind the view" {
    // A preserve, a reset, and a keep each leave a breadcrumb in the report.
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    // A replaceable tail line is the forced rewrite that keeps the owed rows.
    try expectFillSteps(&.{
        .{ .frame = 1, .tail_append = "status 1\n" },
        .{ .frame = 2, .tail = "status done\n" },
    });
    var events: [diagnostics.render_ring_capacity]diagnostics.RenderEvent = undefined;
    var kept: usize = 0;
    for (events[0..diagnostics.snapshotRenderEvents(&events)]) |*event| {
        if (event.kind == .source_rewrite and std.mem.startsWith(u8, event.detail(), "action=keep_owed ")) kept += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), kept);
    // Esc's "Cancelled" settles its own pinned line in the live view, and
    // that rewrite keeps the anchor too.
    diagnostics.resetForTest();
    try expectFillSteps(&.{
        .{ .frame = 1, .cancel = .cancelling },
        .{ .frame = 2, .cancel = .cancelled },
    });
    try std.testing.expectEqual(@as(usize, 1), anchorKeepingRewrites());
}

/// The rewrites in the `/trace` report that kept the anchor: Esc's
/// "Cancelled" settles its own pinned line in place, a live-view change
/// that keeps the anchor (`action=preserve`), and a forced rewrite keeps it
/// with the rows it owes (`action=keep_owed`).
fn anchorKeepingRewrites() usize {
    var events: [diagnostics.render_ring_capacity]diagnostics.RenderEvent = undefined;
    var kept: usize = 0;
    for (events[0..diagnostics.snapshotRenderEvents(&events)]) |*event| {
        if (event.kind != .source_rewrite) continue;
        if (std.mem.startsWith(u8, event.detail(), "action=keep_owed ") or
            std.mem.startsWith(u8, event.detail(), "action=preserve ")) kept += 1;
    }
    return kept;
}

test "Esc's Cancelled while the full transcript is open keeps every owed row and the live view" {
    // With Ctrl+O open, a deferred invalidation would take a recovery, and
    // after Ctrl+O closes, every frame of the fill would paint old history
    // over the live view.
    // The rewrite keeps the anchor itself, as it does with the full
    // transcript closed, and defers no invalidation.
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    try expectFillSteps(&.{
        .{ .frame = 1, .cancel = .cancelling },
        .{ .frame = 2, .full_transcript = true, .cancel = .cancelled },
        .{ .frame = 2, .full_transcript = false },
    });
    try expectFillSteps(&.{
        .{ .frame = 2, .cancel = .cancelling },
        .{ .frame = 3, .full_transcript = true, .cancel = .cancelled },
        .{ .frame = 3, .full_transcript = false, .live_rows = 1 },
        .{ .frame = 4, .live_rows = 2 },
    });
    try std.testing.expectEqual(@as(usize, 2), anchorKeepingRewrites());
    // An invalidation the full transcript defers keeps them owed the same way.
    try expectFillSteps(&.{
        .{ .frame = 2, .full_transcript = true, .invalidate = true },
        .{ .frame = 2, .full_transcript = false },
    });
}

test "a tall replaceable tail replaced by a short one while rows are owed: the next frame shows the live view" {
    // The rewrite keeps the rows owed behind the
    // view, and the view moves up by the rows the tail lost. The history
    // floor must not hold the view at the anchor's offset, as if the rows
    // above it were in scrollback, or the frame draws blank rows under the
    // new tail.
    // Rows owed behind the view are on no screen, so the view moves up as
    // far as the rows scrollback holds.
    const tall = "status 1\nstatus 2\nstatus 3\nstatus 4\nstatus 5\nstatus 6\n";
    for ([_]usize{ 120, 400 }) |history| {
        try expectFillStepsOver(history, &.{
            .{ .frame = 1, .tail_append = tall },
            .{ .frame = 2, .tail = "status done\n" },
        });
        try expectFillStepsOver(history, &.{
            .{ .frame = 1, .live_rows = 2 },
            .{ .frame = 2, .tail_append = tall },
            .{ .frame = 3, .tail = "status done\n" },
            .{ .frame = 4, .live_rows = 1 },
        });
    }
}

test "a replaceable tail rewritten to a longer one that starts with it, while rows are owed: every row lands once" {
    // The new flow starts with the one the
    // anchor committed, and the rewrite still keeps the rows owed behind the
    // view; the next frame repaints the view.
    for ([_]usize{ 120, 400 }) |history| {
        try expectFillStepsOver(history, &.{
            .{ .frame = 1, .tail_append = "status 1\n" },
            .{ .frame = 2, .tail = "status 1\nstatus 2\nstatus 3\n" },
        });
        try expectFillStepsOver(history, &.{
            .{ .frame = 1, .tail_append = "status 1\n" },
            .{ .frame = 2, .tail = "status 1\nstatus 2\nstatus 3\n" },
            .{ .frame = 3, .live_rows = 1 },
        });
    }
}

test "Esc's Cancelled while a published projection holds the anchor keeps every owed row owed" {
    // A rewrite that a published projection
    // holds does not keep the anchor itself but defers the invalidation,
    // and the deferral keeps the rows owed behind
    // the view owed instead of taking a recovery.
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    try expectFillSteps(&.{
        .{ .frame = 1, .cancel = .cancelling },
        .{ .frame = 2, .cancel = .cancelled, .published = true },
    });
    var events: [diagnostics.render_ring_capacity]diagnostics.RenderEvent = undefined;
    for (events[0..diagnostics.snapshotRenderEvents(&events)]) |*event| {
        try std.testing.expect(!(event.kind == .source_rewrite and std.mem.startsWith(u8, event.detail(), "action=keep_owed ")));
    }
}

test "a frame cut inside its history append keeps every owed row owed" {
    // A busy terminal takes the first 200 bytes, which end inside the rows
    // the frame writes behind the live view.
    try expectPartialFrameKeepsOwedRows(2, .{ .file = undefined, .accept = 200 });
}

test "a frame cut inside its history append whose cleanup the terminal refuses too keeps every owed row owed" {
    // The terminal is still busy when fx writes the cleanup after the cut,
    // so the cleanup goes out first in the next frame.
    try expectPartialFrameKeepsOwedRows(2, .{ .file = undefined, .accept = 200, .block_cleanup = true });
}

test "a live reply cut inside its history append lands every row once, in order, whether the cut scrolled no row, one, or many" {
    // The frame after a cut must not start its append again where the cut
    // frame's append started, since the rows the cut scrolled are already in
    // scrollback, and fx would end with InvalidFrameScrollPlan. A cut after
    // the whole append, in the paint after it, must not leave the next
    // append to start where the cut frame's append ended, or the rows the
    // paint half wrote scroll into scrollback before any frame repaints
    // them: the rows that land after the cut test that.
    const alloc = std.testing.allocator;
    var scrolled_seen: [3]bool = .{ false, false, false };
    var paint_cut_seen = false;
    for ([_]usize{ 0, 6 }) |rows_after| {
        var accept: usize = 0;
        while (accept <= 1500) : (accept += 25) {
            var h = try Harness.init(alloc, 40, 12, 4);
            defer h.deinit();
            var screen = try FillScrollback.init(40, 12);
            defer screen.deinit();
            var input = InputRuntime{};
            defer input.deinit(alloc);
            var approval = approval_prompt.ApprovalPrompt{};
            defer approval.deinit(alloc);
            try h.shell.initViewport(&h.metrics, 1);
            _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "live prompt\n", .unknown_raw);
            try fillFrame(&h, &screen, &input, &approval);
            for (0..30) |row| {
                var line_buf: [32]u8 = undefined;
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "reply row {d}\n", .{row}), .unknown_raw);
            }
            const before = screen.rows.items.len;
            var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
            h.shell.test_frame_sink = cut.sink();
            try fillFrame(&h, &screen, &input, &approval);
            h.shell.test_frame_sink = null;
            if (h.shell.transcriptCommitDiagnostic().state != .recovering) continue;
            errdefer std.debug.print("cut after {d} of {d} bytes, {d} rows after it\n", .{ cut.accepted, cut.offered, rows_after });
            const scrolled = screen.rows.items.len - before;
            scrolled_seen[@min(scrolled, 2)] = true;
            if (rows_after > 0 and cut.offered - cut.accepted <= 64) paint_cut_seen = true;
            for (30..30 + rows_after) |row| {
                var line_buf: [32]u8 = undefined;
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "reply row {d}\n", .{row}), .unknown_raw);
            }

            var frames: usize = 0;
            while (!try fillWritten(&h)) : (frames += 1) {
                try std.testing.expect(frames < 10);
                try fillFrame(&h, &screen, &input, &approval);
            }
            var rows = try screen.allRows(alloc, h.shell.layout.rows);
            defer freeFillRows(alloc, &rows);
            var next: usize = 0;
            var prompts: usize = 0;
            for (rows.items) |row| {
                if (std.mem.eql(u8, row, "live prompt")) prompts += 1;
                if (!std.mem.startsWith(u8, row, "reply row ")) continue;
                const number = std.fmt.parseInt(usize, row["reply row ".len..], 10) catch {
                    std.debug.print("accept={d} scrolled={d}: a damaged row reached the terminal: {s}\n", .{ accept, scrolled, row });
                    return error.TestReplyRowDamaged;
                };
                if (number != next) {
                    std.debug.print("accept={d} scrolled={d}: reply row {d} where {d} was due\n", .{ accept, scrolled, number, next });
                    return error.TestReplyRowsOutOfOrder;
                }
                next += 1;
            }
            try std.testing.expectEqual(30 + rows_after, next);
            try std.testing.expectEqual(@as(usize, 1), prompts);
        }
    }
    try std.testing.expect(scrolled_seen[0] and scrolled_seen[1] and scrolled_seen[2]);
    try std.testing.expect(paint_cut_seen);
}

test "a streamed reply that grows after a cut reaches scrollback whole, wherever the cut fell" {
    // The rows of one streamed paragraph are not final while it grows, so the
    // source after the cut is not the cut frame's flow with rows added: the
    // recovery rebases its projection, and the view moves past rows that no
    // scroll writes. Those rows are the stable anchor's to write
    // (`tests/tla/flow_ledger/FlowLedger.tla` SourceRewrite); without the
    // catch-up they never reach scrollback.
    const alloc = std.testing.allocator;
    var cuts: usize = 0;
    var accept: usize = 0;
    while (accept <= 3000) : (accept += 50) {
        var h = try Harness.init(alloc, 40, 12, 4);
        defer h.deinit();
        var screen = try FillScrollback.init(40, 12);
        defer screen.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try h.shell.initViewport(&h.metrics, 1);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "live prompt\n", .unknown_raw);
        try fillFrame(&h, &screen, &input, &approval);
        // Each burst ends inside a row, as a reply's chunks do, so the
        // paragraph's last row is still growing at each frame.
        var next_row: usize = 0;
        for (0..30) |_| {
            var line_buf: [32]u8 = undefined;
            _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, try std.mem.print(&line_buf, "reply row {d}\n", .{next_row}));
            next_row += 1;
        }
        _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "reply ro");
        var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
        h.shell.test_frame_sink = cut.sink();
        try fillFrame(&h, &screen, &input, &approval);
        h.shell.test_frame_sink = null;
        if (h.shell.transcriptCommitDiagnostic().state != .recovering) continue;
        errdefer std.debug.print("cut after {d} of {d} bytes\n", .{ cut.accepted, cut.offered });
        cuts += 1;
        for (0..3) |_| {
            for (0..20) |_| {
                var line_buf: [32]u8 = undefined;
                _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, try std.mem.print(&line_buf, "w {d}\nreply ro", .{next_row}));
                next_row += 1;
            }
            try fillFrame(&h, &screen, &input, &approval);
        }
        {
            var line_buf: [32]u8 = undefined;
            _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, try std.mem.print(&line_buf, "w {d}\n", .{next_row}));
            next_row += 1;
        }
        try h.shell.freezeAssistantTail(alloc, "test");
        try fillFrame(&h, &screen, &input, &approval);
        var frames: usize = 0;
        while (!try fillWritten(&h)) : (frames += 1) {
            if (frames >= 20) {
                std.debug.print("the fill did not finish: {any}\n", .{h.shell.transcriptCommitDiagnostic()});
                return error.TestFillNeverFinished;
            }
            try fillFrame(&h, &screen, &input, &approval);
        }
        var rows = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
        defer freeFillRows(alloc, &rows);
        var next: usize = 0;
        for (rows.items) |row| {
            const at = std.mem.find(u8, row, "reply row ") orelse continue;
            const number = std.fmt.parseInt(usize, std.mem.trim(u8, row[at + "reply row ".len ..], " "), 10) catch return error.TestReplyRowDamaged;
            if (number != next) {
                std.debug.print("reply row {d} where {d} was due\n", .{ number, next });
                return error.TestReplyRowsOutOfOrder;
            }
            next += 1;
        }
        try std.testing.expectEqual(next_row, next);
    }
    try std.testing.expect(cuts > 10);
}

test "a recovery whose transcript area shrinks after the cut still finishes" {
    // A tool row after raw rows adds a gap row above the footer, and a long
    // draft wraps the composer to more rows, so the transcript area is
    // shorter in the frames after the cut. The view moves down by those rows
    // as well as by any new rows; a recovery that counts only the new rows as
    // progress never reaches the view and waits for it forever, one
    // unchanged frame after another. Rows that land after the first deferred
    // frame can make the view fit again, but that frame painted the view
    // without the rows above it, and a scroll then would push the view's own
    // rows into scrollback in their place.
    const alloc = std.testing.allocator;
    // The transcript area of the cut frame's rows, as a frame that the
    // terminal takes whole commits it.
    const reply_area = blk: {
        var h = try Harness.init(alloc, 40, 12, 4);
        defer h.deinit();
        var screen = try FillScrollback.init(40, 12);
        defer screen.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try h.shell.initViewport(&h.metrics, 1);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "live prompt\n", .unknown_raw);
        for (0..30) |row| {
            var line_buf: [32]u8 = undefined;
            _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "reply row {d}\n", .{row}), .unknown_raw);
        }
        try fillFrame(&h, &screen, &input, &approval);
        break :blk h.shell.committed_frame_layout.transcript_area.height();
    };
    for ([_]enum { tool_row, draft, tool_row_then_rows }{ .tool_row, .draft, .tool_row_then_rows }) |trigger| {
        const draft = trigger == .draft;
        var cuts: usize = 0;
        var shrunk: usize = 0;
        var accept: usize = 0;
        while (accept <= 1500) : (accept += 25) {
            var h = try Harness.init(alloc, 40, 12, 4);
            defer h.deinit();
            var screen = try FillScrollback.init(40, 12);
            defer screen.deinit();
            var input = InputRuntime{};
            defer input.deinit(alloc);
            var approval = approval_prompt.ApprovalPrompt{};
            defer approval.deinit(alloc);
            try h.shell.initViewport(&h.metrics, 1);
            _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "live prompt\n", .unknown_raw);
            try fillFrame(&h, &screen, &input, &approval);
            for (0..30) |row| {
                var line_buf: [32]u8 = undefined;
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "reply row {d}\n", .{row}), .unknown_raw);
            }
            var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
            h.shell.test_frame_sink = cut.sink();
            try fillFrame(&h, &screen, &input, &approval);
            h.shell.test_frame_sink = null;
            if (h.shell.transcriptCommitDiagnostic().state != .recovering) continue;
            errdefer std.debug.print("trigger={t} cut after {d} of {d} bytes\n", .{ trigger, cut.accepted, cut.offered });
            cuts += 1;
            if (draft) {
                for (0..60) |_| try input.insertionState().insertSlice(alloc, "k");
            } else {
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "● Read after the cut\n", .tool_status);
            }
            try fillFrame(&h, &screen, &input, &approval);
            if (h.shell.committed_frame_layout.transcript_area.height() < reply_area) shrunk += 1;
            if (trigger == .tool_row_then_rows) {
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "after the tool row\n", .unknown_raw);
            }

            var frames: usize = 0;
            while (!try fillWritten(&h)) : (frames += 1) {
                if (frames >= 10) {
                    std.debug.print("the recovery did not finish: {any}\n", .{h.shell.transcriptCommitDiagnostic()});
                    return error.TestRecoveryNeverFinished;
                }
                try fillFrame(&h, &screen, &input, &approval);
            }
            var rows = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
            defer freeFillRows(alloc, &rows);
            var next: usize = 0;
            var tool_rows: usize = 0;
            for (rows.items) |row| {
                if (std.mem.eql(u8, row, "● Read after the cut")) tool_rows += 1;
                if (!std.mem.startsWith(u8, row, "reply row ")) continue;
                const number = std.fmt.parseInt(usize, row["reply row ".len..], 10) catch return error.TestReplyRowDamaged;
                if (number != next) {
                    std.debug.print("reply row {d} where {d} was due\n", .{ number, next });
                    return error.TestReplyRowsOutOfOrder;
                }
                next += 1;
            }
            try std.testing.expectEqual(@as(usize, 30), next);
            try std.testing.expectEqual(@as(usize, if (draft) 0 else 1), tool_rows);
        }
        errdefer std.debug.print("trigger={t}: {d} cuts, {d} with a shorter area\n", .{ trigger, cuts, shrunk });
        try std.testing.expect(cuts > 10 and shrunk == cuts);
    }
}

test "a live reply of characters terminals draw other than one cell each, cut anywhere, reaches scrollback whole" {
    // Each row is "w", its number, a space and the row's text. East Asian
    // Wide rows end exactly at the last of the 40 columns; the other rows
    // have emoji joined by ZWJ, flags, combining marks, or East Asian
    // Ambiguous characters. A cut anywhere in the frame that appends them
    // leaves every row whole in scrollback and on screen, as the shared
    // terminal engine draws them.
    const alloc = std.testing.allocator;
    const texts = [_][]const u8{
        "日本語テスト日本語テスト日本語テスト",
        "\u{1F469}\u{200D}\u{1F4BB} \u{2764}\u{FE0F} \u{1F1EF}\u{1F1F5} x",
        "e\u{0301}a\u{0308}o\u{0302} e\u{0301}a\u{0308}o\u{0302}",
        "\u{201C}q\u{201D} \u{2014} \u{00B1}\u{00D7} \u{2500}\u{2502} \u{2026}",
    };
    const rows_per_reply = 24;
    for (texts) |text| {
        var cuts: usize = 0;
        var accept: usize = 0;
        while (accept <= 2400) : (accept += 37) {
            var h = try Harness.init(alloc, 40, 12, 4);
            defer h.deinit();
            var screen = try FillScrollback.init(40, 12);
            defer screen.deinit();
            var input = InputRuntime{};
            defer input.deinit(alloc);
            var approval = approval_prompt.ApprovalPrompt{};
            defer approval.deinit(alloc);
            try h.shell.initViewport(&h.metrics, 1);
            _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "live prompt\n", .unknown_raw);
            try fillFrame(&h, &screen, &input, &approval);
            for (0..rows_per_reply) |row| {
                var line_buf: [96]u8 = undefined;
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "w{d:0>2} {s}\n", .{ row, text }), .unknown_raw);
            }
            var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
            h.shell.test_frame_sink = cut.sink();
            try fillFrame(&h, &screen, &input, &approval);
            h.shell.test_frame_sink = null;
            if (h.shell.transcriptCommitDiagnostic().state != .recovering) continue;
            cuts += 1;
            errdefer std.debug.print("cut after {d} of {d} bytes: {s}\n", .{ cut.accepted, cut.offered, text });
            var frames: usize = 0;
            while (!try fillWritten(&h)) : (frames += 1) {
                try std.testing.expect(frames < 10);
                try fillFrame(&h, &screen, &input, &approval);
            }
            var rows = try screen.allRows(alloc, h.shell.layout.rows);
            defer freeFillRows(alloc, &rows);
            var next: usize = 0;
            for (rows.items) |row| {
                if (row.len == 0 or row[0] != 'w') continue;
                var want_buf: [96]u8 = undefined;
                const want = try std.mem.print(&want_buf, "w{d:0>2} {s}", .{ next, text });
                if (!std.mem.eql(u8, row, want)) {
                    std.debug.print("row {d} reached the terminal as \"{s}\"\n", .{ next, row });
                    return error.TestReplyRowDamaged;
                }
                next += 1;
            }
            try std.testing.expectEqual(@as(usize, rows_per_reply), next);
        }
        try std.testing.expect(cuts > 10);
    }
}

test "a cut on a resize's redraw ends fx and counts no row as written" {
    // A settled resize redraws the whole flow in one frame. The terminal takes
    // none of it, this sink cannot keep the frame's tail owed as a terminal
    // that would block does (`tests/tla/flow_ledger/FlowLedger.tla`
    // ResizeCut), and the next frame would redraw it all again, so the frame
    // ends fx. It records no recovery: the commit state stays invalid, so no
    // row counts as written.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    for (0..25) |row| {
        var line_buf: [48]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "plain row {d}\n", .{row}), .unknown_raw);
    }
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expectEqual(.stable, h.shell.transcriptCommitDiagnostic().state);

    try screen.grid.resize(32, 12);
    try h.vt.resize(32, 12);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(32, 12, 4), true, null);
    try std.testing.expect(h.shell.terminal_reset_pending);
    var cut = PartialFrameSink{ .file = h.file, .accept = 0, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try std.testing.expectError(error.TerminalRedrawCut, fillFrame(&h, &screen, &input, &approval));
    h.shell.test_frame_sink = null;
    try std.testing.expectEqual(.invalid, h.shell.transcriptCommitDiagnostic().state);
    try std.testing.expect(h.shell.terminal_reset_pending);

    // Had fx gone on, the whole redraw would have written every row.
    try fillFrame(&h, &screen, &input, &approval);
    const diagnostic = h.shell.transcriptCommitDiagnostic();
    try std.testing.expectEqual(.stable, diagnostic.state);
    try std.testing.expectEqual(diagnostic.visual_offset, diagnostic.history_visual_offset);
}

test "after a frame a busy terminal cut, the terminal holds the committed frame only once the recovery commits" {
    // fx's native clear probe compares the cursor with the committed footer.
    // While a cut frame is recovered, or bytes are owed, the cursor is
    // elsewhere, so a report then would look like a clear that never happened.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    h.shell.history_slice_bytes = 1024;
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    try installNumberedHistoryForTest(&h, 400);
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.terminalHoldsCommittedFrame());

    var cut = PartialFrameSink{ .file = h.file, .accept = 200, .block_cleanup = true, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    try std.testing.expectEqual(.recovering, h.shell.transcriptCommitDiagnostic().state);
    try std.testing.expect(h.shell.terminal_owed.len > 0);
    try std.testing.expect(!h.shell.terminalHoldsCommittedFrame());

    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expectEqual(.stable, h.shell.transcriptCommitDiagnostic().state);
    try std.testing.expect(h.shell.terminalHoldsCommittedFrame());
}

test "a partial first frame of a resumed fill keeps every row owed" {
    // The terminal takes only the first 200 bytes of the first frame.
    try expectPartialFrameKeepsOwedRows(0, .{ .file = undefined, .accept = 200 });
}

/// Takes every byte of every write and keeps a copy of them.
const RecordFrameSink = struct {
    file: std.Io.File,
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(self: *RecordFrameSink) void {
        self.bytes.deinit(std.testing.allocator);
    }

    fn sink(self: *RecordFrameSink) vt_emulator_frame_sink {
        return .{ .ctx = self, .write_frame = writeFrame };
    }

    fn writeFrame(ctx: *anyopaque, _: *Metrics, bytes: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
        const self: *RecordFrameSink = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(std.testing.allocator, bytes) catch |err| return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
        self.file.writeStreamingAll(io_mod.getIo(), bytes) catch |err| return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
        return .complete;
    }
};

const LiveCutStart = enum { first_column, last_column };

/// A row of 40 characters, as wide as the test terminal.
const full_width_row = "x" ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";

/// A live prompt, then 30 reply rows that one frame appends; with
/// `.last_column` a row that fills every column comes before them, so the
/// append starts at the last column.
fn setUpLiveReplyAppend(h: *Harness, screen: *FillScrollback, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt, start: LiveCutStart) !void {
    const alloc = h.alloc;
    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "live prompt\n", .unknown_raw);
    if (start == .last_column) _ = try h.shell.appendRawTranscriptEntryClassified(alloc, full_width_row, .unknown_raw);
    try fillFrame(h, screen, input, approval);
    if (start == .last_column) _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "\n", .unknown_raw);
    for (0..30) |row| {
        var line_buf: [32]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "reply row {d}\n", .{row}), .unknown_raw);
    }
}

test "a live append cut at every byte up to its document's first rows lands every row once, in order" {
    // Before the document's first byte the terminal holds none of the
    // append's rows: a cut in its leading move or its clear must not count
    // the rows above the cursor as on screen. From the last column the clear
    // moves to the next row first.
    const alloc = std.testing.allocator;
    for ([_]LiveCutStart{ .first_column, .last_column }) |start| {
        const document_end = wire: {
            var h = try Harness.init(alloc, 40, 12, 4);
            defer h.deinit();
            var screen = try FillScrollback.init(40, 12);
            defer screen.deinit();
            var input = InputRuntime{};
            defer input.deinit(alloc);
            var approval = approval_prompt.ApprovalPrompt{};
            defer approval.deinit(alloc);
            try setUpLiveReplyAppend(&h, &screen, &input, &approval, start);
            var record = RecordFrameSink{ .file = h.file };
            defer record.deinit();
            h.shell.test_frame_sink = record.sink();
            try fillFrame(&h, &screen, &input, &approval);
            h.shell.test_frame_sink = null;
            if (start == .last_column) try std.testing.expect(std.mem.find(u8, record.bytes.items, ";40H\x1b[0m\x1b[") != null);
            break :wire (std.mem.find(u8, record.bytes.items, "reply row 0") orelse return error.TestDocumentNotFound) + 16;
        };
        var cuts: usize = 0;
        var accept: usize = 0;
        while (accept <= document_end) : (accept += 1) {
            var h = try Harness.init(alloc, 40, 12, 4);
            defer h.deinit();
            var screen = try FillScrollback.init(40, 12);
            defer screen.deinit();
            var input = InputRuntime{};
            defer input.deinit(alloc);
            var approval = approval_prompt.ApprovalPrompt{};
            defer approval.deinit(alloc);
            try setUpLiveReplyAppend(&h, &screen, &input, &approval, start);
            var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
            h.shell.test_frame_sink = cut.sink();
            try fillFrame(&h, &screen, &input, &approval);
            h.shell.test_frame_sink = null;
            if (h.shell.transcriptCommitDiagnostic().state != .recovering) continue;
            cuts += 1;
            errdefer std.debug.print("{t}: cut after {d} of {d} bytes\n", .{ start, cut.accepted, cut.offered });
            var frames: usize = 0;
            while (!try fillWritten(&h)) : (frames += 1) {
                try std.testing.expect(frames < 15);
                try fillFrame(&h, &screen, &input, &approval);
            }
            var rows = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
            defer freeFillRows(alloc, &rows);
            var next: usize = 0;
            var full_rows: usize = 0;
            for (rows.items) |row| {
                if (std.mem.eql(u8, row, full_width_row)) full_rows += 1;
                if (!std.mem.startsWith(u8, row, "reply row ")) continue;
                const number = std.fmt.parseInt(usize, row["reply row ".len..], 10) catch return error.TestReplyRowDamaged;
                if (number != next) {
                    std.debug.print("reply row {d} where {d} was due\n", .{ number, next });
                    return error.TestReplyRowsOutOfOrder;
                }
                next += 1;
            }
            try std.testing.expectEqual(@as(usize, 30), next);
            try std.testing.expectEqual(@as(usize, if (start == .last_column) 1 else 0), full_rows);
        }
        try std.testing.expect(cuts > 10);
    }
}

test "a history slice cut at every byte up to its document's first rows keeps every owed row owed" {
    // A slice clears the band before it writes its rows, so a cut in that
    // clear leaves rows erased that the frame before showed; none of the
    // slice's rows reached the terminal.
    var accept: usize = 0;
    while (accept <= 400) : (accept += 1) {
        errdefer std.debug.print("slice cut after {d} bytes\n", .{accept});
        try expectFillStepsOver(60, &.{.{ .frame = 2, .cut = .{ .file = undefined, .accept = accept } }});
    }
}

/// Takes `take` bytes of each frame's first write, but only up to inside its
/// last band clear while `cut_inside_clears` is set, and every byte of the
/// cleanup after it.
const ClearCutSink = struct {
    file: std.Io.File,
    shell: *TranscriptRuntime,
    take: usize,
    cut_inside_clears: bool,
    writes: usize = 0,
    cut_in_clears: bool = false,

    fn sink(self: *ClearCutSink) vt_emulator_frame_sink {
        return .{ .ctx = self, .write_frame = writeFrame, .owe_bytes = oweBytes };
    }

    fn oweBytes(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *ClearCutSink = @ptrCast(@alignCast(ctx));
        return transcript_io.oweFrameBytes(self.shell, bytes);
    }

    fn writeFrame(ctx: *anyopaque, metrics: *Metrics, bytes: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
        const self: *ClearCutSink = @ptrCast(@alignCast(ctx));
        self.writes += 1;
        var taken = bytes.len;
        if (self.writes == 1) {
            taken = @min(self.take, bytes.len);
            // Only a band clear erases two rows back to back; the cut falls
            // after it erased the first, inside the move to the second.
            const band_clear = "\x1b[1;1H\x1b[2K\x1b[2;1H\x1b[2K";
            if (self.cut_inside_clears) if (std.mem.find(u8, bytes, band_clear)) |clear| {
                taken = clear + "\x1b[1;1H\x1b[2K".len + 2;
                self.cut_in_clears = true;
            };
        }
        return writeToTerminalTaking(self.shell, self.file, metrics, bytes, taken);
    }
};

test "a resumed fill whose slices are cut inside their band clears, then on a terminal that takes 3000 bytes a write, ends with every row once" {
    // A cut in a slice's band clear leaves the endpoint unconfirmed, and the
    // next frame repaints before it resumes. That must not become a frame
    // that is cut the same way forever: once the terminal takes
    // its 3000 bytes a write again, the fill finishes in a bounded number
    // of frames.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    h.shell.history_slice_bytes = 1024;
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    try installNumberedHistoryForTest(&h, 200);
    var clear_cuts: usize = 0;
    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 80) {
            std.debug.print("rows still owed after {d} frames: {any}\n", .{ frames, h.shell.transcriptCommitDiagnostic() });
            return error.TestFillNeverFinished;
        }
        var cut = ClearCutSink{ .file = h.file, .shell = &h.shell, .take = 3000, .cut_inside_clears = clear_cuts < 5 };
        h.shell.test_frame_sink = cut.sink();
        defer h.shell.test_frame_sink = null;
        try fillFrame(&h, &screen, &input, &approval);
        if (cut.cut_in_clears) clear_cuts += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), clear_cuts);
    try expectFillScrollbackIsStore(&h, &screen, &.{});
    var first_rows: usize = 0;
    for (screen.rows.items) |row| {
        if (std.mem.startsWith(u8, row, "history row 00000")) first_rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), first_rows);
}

/// Takes each frame's first write up to the first character of its paint
/// on row `top` while `torn` is set, which leaves that row part what it
/// showed, part the frame's, and every other write whole; else `take` bytes
/// of the first write.
const TornTopSink = struct {
    file: std.Io.File,
    shell: *TranscriptRuntime,
    top: u16,
    torn: bool,
    take: usize,
    writes: usize = 0,
    /// Both shadows of the frame's first write, or neither.
    frame_rows: ?FrameRows = null,

    /// The shadow when the frame's first write came (`before`), and that
    /// shadow fed every byte of the frame (`painted`): what the area's top
    /// row held before the frame, and what the whole frame writes there
    /// (`deferredCutTop`).
    const FrameRows = struct { before: vt_emulator.Grid, painted: vt_emulator.Grid };

    fn deinit(self: *TornTopSink) void {
        if (self.frame_rows) |*rows| {
            rows.before.deinit();
            rows.painted.deinit();
        }
    }

    fn frameRows(shadow: *vt_emulator.Grid, bytes: []const u8) !FrameRows {
        var before = try shadow.duplicate(shadow.alloc);
        errdefer before.deinit();
        var painted = try shadow.duplicate(shadow.alloc);
        errdefer painted.deinit();
        try painted.feed(bytes);
        return .{ .before = before, .painted = painted };
    }

    fn sink(self: *TornTopSink) vt_emulator_frame_sink {
        return .{ .ctx = self, .write_frame = writeFrame, .owe_bytes = oweBytes };
    }

    fn oweBytes(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *TornTopSink = @ptrCast(@alignCast(ctx));
        return transcript_io.oweFrameBytes(self.shell, bytes);
    }

    fn writeFrame(ctx: *anyopaque, metrics: *Metrics, bytes: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
        const self: *TornTopSink = @ptrCast(@alignCast(ctx));
        self.writes += 1;
        var taken = bytes.len;
        if (self.writes == 1) {
            if (self.shell.shadow_vt) |shadow| {
                self.frame_rows = frameRows(shadow, bytes) catch return .{ .partial = .{ .accepted_bytes = 0, .err = error.OutOfMemory } };
            }
            taken = @min(self.take, bytes.len);
            if (self.torn) {
                var move_buf: [16]u8 = undefined;
                const move = std.mem.print(&move_buf, "\x1b[{d};", .{self.top}) catch unreachable;
                // The paint's move to the row is the frame's last one there.
                if (std.mem.findLast(u8, bytes, move)) |at| {
                    if (std.mem.findScalarPos(u8, bytes, at, 'H')) |end| taken = @min(end + 2, bytes.len);
                }
            }
        }
        return writeToTerminalTaking(self.shell, self.file, metrics, bytes, taken);
    }
};

fn tornTopFrameRowsAndFree(alloc: Allocator) !void {
    var shadow = try vt_emulator.Grid.init(alloc, 20, 5);
    defer shadow.deinit();
    try shadow.feed("row one\r\nrow two");
    var rows = try TornTopSink.frameRows(&shadow, "\x1b[1;1Hnew top");
    rows.before.deinit();
    rows.painted.deinit();
}

test "the torn-top sink keeps both of a frame's shadows or neither when memory runs out" {
    // With `before` made and `painted` not, the test that reads both after
    // the frame unwrapped an empty `painted`.
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, tornTopFrameRowsAndFree, .{});
}

test "a resumed fill whose deferred frames are cut inside the area's top row, then on a terminal that takes 3000 bytes a write, ends with every row once" {
    // A cut that leaves the area's top row half painted leaves no row known
    // there, so the next frame owes the rows behind the live view. That must
    // not become a frame that is cut the same way forever: once
    // the terminal takes its 3000 bytes a write again, the fill finishes in
    // a bounded number of frames.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    h.shell.history_slice_bytes = 1024;
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    try installNumberedHistoryForTest(&h, 200);
    var torn_cuts: usize = 0;
    var torn_unknown: usize = 0;
    var drafted = false;
    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 30) {
            std.debug.print("rows still owed after {d} frames: {any}\n", .{ frames, h.shell.transcriptCommitDiagnostic() });
            return error.TestFillNeverFinished;
        }
        // A draft that wraps the composer comes and goes, so the area gets
        // shorter again and again and the next frame defers its projection.
        const tearing = torn_cuts < 5 and frames < 20;
        if (tearing and frames % 2 == 0) {
            if (drafted) {
                input.deinit(alloc);
                input = InputRuntime{};
            } else {
                for (0..60) |_| try input.insertionState().insertSlice(alloc, "k");
            }
            drafted = !drafted;
        } else if (!tearing and drafted) {
            input.deinit(alloc);
            input = InputRuntime{};
            drafted = false;
        }
        var cut = TornTopSink{ .file = h.file, .shell = &h.shell, .top = h.shell.committed_frame_layout.transcript_area.top, .torn = tearing, .take = 3000 };
        defer cut.deinit();
        h.shell.test_frame_sink = cut.sink();
        defer h.shell.test_frame_sink = null;
        try fillFrame(&h, &screen, &input, &approval);
        const torn = if (cut.frame_rows) |*rows| deferredCutTop(
            h.last_frame,
            h.shell.shadow_vt orelse return error.TestNoShadow,
            &rows.before,
            &rows.painted,
            h.shell.committed_frame_layout.transcript_area.top,
        ) == .top_row_torn else false;
        if (torn) {
            torn_cuts += 1;
            if (try recoveryRunProven(&h) == 0) torn_unknown += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 5), torn_cuts);
    try std.testing.expectEqual(@as(usize, 5), torn_unknown);
    try expectFillScrollbackIsStore(&h, &screen, &.{});
    var first_rows: usize = 0;
    for (screen.rows.items) |row| {
        if (std.mem.startsWith(u8, row, "history row 00000")) first_rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), first_rows);
}

test "a recovery whose deferred frame painted past its progress, after the area grows back and a row lands, scrolls no row of the deferred view" {
    // Seven items are stable, an eighth lands, and the terminal takes none of
    // the frame. A long draft then makes the area two rows shorter, so the
    // next frame defers its projection and paints items 2 to 7 at the area's
    // top. The draft goes and a ninth row lands: the view is now above the
    // painted one, and scrolling the screen's rows from the progress would
    // put items 2 and 3 into scrollback where items 0 and 1 belong.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    try landItemsThroughFx(&h, &screen, &input, &approval);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "item 7\n", .unknown_raw);
    var cut = PartialFrameSink{ .file = h.file, .accept = 0, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    try std.testing.expectEqual(.recovering, h.shell.transcriptCommitDiagnostic().state);

    for (0..100) |_| try input.insertionState().insertSlice(alloc, "k");
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expectEqual(.recovering, h.shell.transcriptCommitDiagnostic().state);

    input.deinit(alloc);
    input = InputRuntime{};
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "item 8\n", .unknown_raw);
    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 15) return error.TestRecoveryNeverFinished;
        try fillFrame(&h, &screen, &input, &approval);
    }
    try expectItemsOnceInOrder(&h, &screen, 9);
}

test "a deferred frame whose shadow failed to feed, after the area grows back and a row lands, scrolls no row of its view" {
    // As above, but the terminal takes the whole deferred frame and fx's
    // shadow fails to follow it: fx does not know what the screen shows, so
    // no row on it may scroll to scrollback as the progress's next row.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    try landItemsThroughFx(&h, &screen, &input, &approval);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "item 7\n", .unknown_raw);
    var cut = PartialFrameSink{ .file = h.file, .accept = 0, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    try std.testing.expectEqual(.recovering, h.shell.transcriptCommitDiagnostic().state);

    for (0..100) |_| try input.insertionState().insertSlice(alloc, "k");
    render_engine.terminal_diff.failNextShadowFeedForTest();
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expectEqual(render_engine.terminal_diff.ShadowCommitState.shadow_feed_failed, h.last_frame.shadow_state);
    try std.testing.expectEqual(.recovering, h.shell.transcriptCommitDiagnostic().state);
    try std.testing.expect(h.shell.render_requests.shadowStaleFrom() <= h.shell.committed_frame_layout.transcript_area.top);
    try std.testing.expectEqual(@as(u16, 0), try recoveryRunProven(&h));

    input.deinit(alloc);
    input = InputRuntime{};
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "item 8\n", .unknown_raw);
    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 15) return error.TestRecoveryNeverFinished;
        try fillFrame(&h, &screen, &input, &approval);
    }
    try expectItemsOnceInOrder(&h, &screen, 9);
}

test "a history replay cut inside its document leaves no row known at the area's top" {
    // A replay slice clears the band, then writes its rows from the area's
    // top, so a cut after the clear leaves the top row part erased, part
    // written: it is not the row the frame before showed there.
    var asserted: usize = 0;
    var accept: usize = 0;
    while (accept <= 400) : (accept += 1) {
        errdefer std.debug.print("replay cut after {d} bytes\n", .{accept});
        if (try expectReplayCutLeavesTopUnknown(accept)) asserted += 1;
    }
    try std.testing.expect(asserted > 0);
}

/// Cuts the fill's first history slice after `accept` bytes, then fills to
/// the end with every row once. Returns whether the cut fell inside the
/// slice's document, where it checked that no top row is known.
fn expectReplayCutLeavesTopUnknown(accept: usize) !bool {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    h.shell.history_slice_bytes = 1024;
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    try installNumberedHistoryForTest(&h, 60);
    var checked = false;
    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 80) return error.TestFillNeverFinished;
        if (frames != 2) {
            try fillFrame(&h, &screen, &input, &approval);
            continue;
        }
        var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
        h.shell.test_frame_sink = cut.sink();
        try fillFrame(&h, &screen, &input, &approval);
        h.shell.test_frame_sink = null;
        const frame_cut = h.last_frame.cut orelse continue;
        if (h.last_frame.document_append_clear_rows == null) continue;
        switch (frame_cut) {
            .document_append, .after_document_append => {
                try std.testing.expectEqual(@as(u16, 0), try recoveryRunProven(&h));
                checked = true;
            },
            else => {},
        }
    }
    try expectFillScrollbackIsStore(&h, &screen, &.{});
    return checked;
}

test "a blank top row over erased rows proves only rows the terminal shows" {
    // A replay slice's band clear erases the band from the area's top. When
    // the top row was blank before the frame, it is blank after the clear
    // too, so the top row alone cannot tell that the rows below it were
    // erased: the proof reads every row from the shadow, and each row it
    // counts must be the terminal's own.
    var asserted: usize = 0;
    var accept: usize = 0;
    while (accept <= 400) : (accept += 1) {
        errdefer std.debug.print("replay cut after {d} bytes\n", .{accept});
        if (try expectBlankTopReplayCutProvesShownRows(accept)) asserted += 1;
    }
    try std.testing.expect(asserted > 0);
}

test "the proof's soundness check catches a proof that trusts every row" {
    // The planted bug trusts every row of the area without a look at the
    // shadow, so after some cut it counts a row the terminal does not show.
    screen_proof.test_plant = .every_row;
    defer screen_proof.test_plant = .none;
    var caught: usize = 0;
    var accept: usize = 0;
    while (accept <= 400) : (accept += 1) {
        _ = expectBlankTopReplayCutProvesShownRows(accept) catch |err| {
            if (err == error.TestProvenRowNotOnScreen) caught += 1;
        };
    }
    try std.testing.expect(caught > 0);
}

/// Cuts the fill's first history slice after `accept` bytes, over history
/// with a blank row after each numbered row, then fills to the end with
/// every row once. Returns whether the cut fell after the slice's band clear
/// began with the area's top row blank before and after it, where it
/// checked that every row the proof counts is on the terminal.
fn expectBlankTopReplayCutProvesShownRows(accept: usize) !bool {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    h.shell.history_slice_bytes = 1024;
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &h.shell, 0, 1);
    defer projection.deinit();
    for (0..60) |i| {
        var buf: [64]u8 = undefined;
        _ = try projection.appendRawClassified(try std.mem.print(&buf, "history row {d:0>5} with some words\n\n", .{i}), .unknown_raw);
    }
    try projection.finalize();
    projection.install(&h.shell);
    var checked = false;
    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 80) return error.TestFillNeverFinished;
        if (frames != 2) {
            try fillFrame(&h, &screen, &input, &approval);
            continue;
        }
        const top = h.shell.committed_frame_layout.transcript_area.top;
        const blank_before = try fillRowBlank(&screen, top);
        var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
        h.shell.test_frame_sink = cut.sink();
        try fillFrame(&h, &screen, &input, &approval);
        h.shell.test_frame_sink = null;
        const frame_cut = h.last_frame.cut orelse continue;
        if (h.last_frame.document_append_clear_rows == null) continue;
        if (frame_cut == .before_document_append or frame_cut == .paint) continue;
        if (!blank_before or !try fillRowBlank(&screen, top)) continue;
        try expectProvenRowsOnScreen(&h, &screen);
        checked = true;
    }
    try expectFillScrollbackIsStore(&h, &screen, &.{});
    return checked;
}

/// Fails when the proof the next frame reads counts a row the terminal does
/// not show: each row of the run, from the transcript area's top, must be
/// the flow's row the proof expects there, cell for cell, on the terminal.
fn expectProvenRowsOnScreen(h: *Harness, screen: *const FillScrollback) !void {
    const run = try recoveryRunProven(h);
    if (run == 0) return;
    const area = h.shell.committed_frame_layout.transcript_area;
    var source = try h.shell.prepareTranscriptSource(h.alloc, null);
    defer source.deinit(h.alloc);
    var expected = (try h.shell.recoveryProofExpectedForTest(h.alloc, &source, area)) orelse return error.TestProofExpectsNoRow;
    defer expected.deinit();
    var row: u16 = 0;
    while (row < run) : (row += 1) {
        if (!Grid.rowsMatchAt(expected, row + 1, screen.grid, area.top + row)) {
            std.debug.print("proven row {d} of {d} at screen row {d} is not on the terminal\n", .{ row + 1, run, area.top + row });
            return error.TestProvenRowNotOnScreen;
        }
    }
}

/// Whether `row` of the terminal shows no character.
fn fillRowBlank(screen: *FillScrollback, row: u16) !bool {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try screen.grid.rowTextTrimmed(row, &text);
    return text.items.len == 0;
}

/// The frames that replay history into the transcript band, each made the
/// way the planner makes it (`planTranscriptScroll`): the replay clears the
/// band's rows, writes the history rows, and the paint draws the view.
const BandReplayKind = enum {
    /// A resumed fill's slice of rows owed behind the live view.
    catch_up_behind_view,
    /// The repaint after a rewrite that a published projection held
    /// (`normal_buffer_recovery_pending`).
    normal_buffer_recovery,
    /// A taller footer that displaces rows into history (`geometry_rebase`).
    footer_growth,
    /// A taller footer on the first frame after a takeover, whose replay
    /// writes one history slice: fewer rows than the area holds.
    footer_growth_after_takeover,
    /// Rows owed to scrollback at the view, not behind it, as a finality
    /// hold leaves them (`history_catchup_pending`).
    catch_up_at_view,
};

/// The cases one kind's sweep ran: every cut, by the phase it fell in.
const BandReplaySweep = struct {
    cuts: usize = 0,
    phases: [std.enums.values(FrameCut).len]usize = @splat(0),
    /// What each cut that left fx recovering left in the area.
    areas: [std.enums.values(CutArea).len]usize = @splat(0),
};

/// What a cut frame left in the transcript area, as the next frame's proof
/// reads it: rows the shadow proves from the recovery's progress, other
/// rows, or no transcript row.
const CutArea = enum { proven, other_rows, blank };

fn cutAreaAfter(h: *Harness) !CutArea {
    if (try recoveryRunProven(h) > 0) return .proven;
    const area = h.shell.committed_frame_layout.transcript_area;
    const shadow = h.shell.shadow_vt orelse return error.TestNoShadow;
    var row = area.top;
    while (row <= area.bottom) : (row += 1) {
        var col: u16 = 1;
        while (col <= shadow.cols) : (col += 1) {
            const cell = shadow.cellAt(row, col) orelse continue;
            if (cell.codepoint != ' ' and cell.codepoint != 0) return .other_rows;
        }
    }
    return .blank;
}

/// Brings `h` to a stable anchor whose next frame is a band replay of
/// `kind`, over rows with a blank row after each, so the area's top row is
/// blank in some frames. `shifted` adds one more blank row first, which
/// moves every row of the view by one: of the two, one view starts at a
/// blank row.
fn setUpBandReplay(h: *Harness, screen: *FillScrollback, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt, kind: BandReplayKind, shifted: bool) !void {
    const alloc = h.alloc;
    try h.shell.initViewport(&h.metrics, 1);
    if (kind == .catch_up_behind_view) {
        h.shell.history_slice_bytes = 1024;
        var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &h.shell, 0, 1);
        defer projection.deinit();
        if (shifted) _ = try projection.appendRawClassified("\n", .unknown_raw);
        for (0..60) |i| {
            var buf: [64]u8 = undefined;
            _ = try projection.appendRawClassified(try std.mem.print(&buf, "history row {d:0>5} with some words\n\n", .{i}), .unknown_raw);
        }
        try projection.finalize();
        projection.install(&h.shell);
        var frames: usize = 0;
        while (h.shell.transcriptCommitDiagnostic().state != .stable or !fillRowsOwedBehindView(h)) : (frames += 1) {
            if (frames >= 5) return error.TestNoRowsOwedBehindView;
            try fillFrame(h, screen, input, approval);
        }
        return;
    }
    if (kind == .normal_buffer_recovery or kind == .footer_growth_after_takeover) {
        // While the full transcript owns the screen no inline frame runs,
        // so rows that land then reach no scrollback, and the anchor owes a
        // normal-buffer recovery when it closes. The first inline frame
        // after it replays them from the anchor's history offset.
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "item 0\n\n", .unknown_raw);
        try fillFrame(h, screen, input, approval);
        for (1..6) |i| {
            var buf: [32]u8 = undefined;
            const blank_after: []const u8 = if (shifted and i == 5) "" else "\n";
            _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "item {d}\n{s}", .{ i, blank_after }), .unknown_raw);
        }
        h.shell.transcript_commit_state.stable.normal_buffer_recovery_pending = true;
        if (kind == .footer_growth_after_takeover) {
            h.shell.history_slice_bytes = 24;
            for (0..2 * @as(usize, h.shell.layout.cols)) |_| try input.insertionState().insertSlice(alloc, "k");
        }
        return;
    }
    for (0..12) |i| {
        var buf: [32]u8 = undefined;
        const blank_after: []const u8 = if (shifted and i == 11) "" else "\n";
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "item {d}\n{s}", .{ i, blank_after }), .unknown_raw);
        if (i % 3 == 2) try fillFrame(h, screen, input, approval);
    }
    var frames: usize = 0;
    while (!try fillWritten(h)) : (frames += 1) {
        if (frames >= 20) return error.TestFillNeverFinished;
        try fillFrame(h, screen, input, approval);
    }
    switch (kind) {
        .catch_up_behind_view, .normal_buffer_recovery, .footer_growth_after_takeover => unreachable,
        .footer_growth => for (0..2 * @as(usize, h.shell.layout.cols)) |_| try input.insertionState().insertSlice(alloc, "k"),
        .catch_up_at_view => {
            const anchor = &h.shell.transcript_commit_state.stable;
            try std.testing.expectEqual(anchor.visual_offset, anchor.history_visual_offset);
            anchor.history_catchup_pending = true;
            _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "item 12\n\n", .unknown_raw);
        },
    }
}

/// After a cut frame, three live rows land, each with the frame it asks
/// for, so the first recovery frame appends them; then frames run until
/// every row is written, and scrollback and the screen must hold every row
/// of the store once, in order.
fn expectLiveRowsAfterCutLandOnce(h: *Harness, screen: *FillScrollback, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt) !void {
    for ([_][]const u8{ "live A\n", "live B\n", "live C\n" }) |row| {
        _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, row, .unknown_raw);
        try fillFrame(h, screen, input, approval);
    }
    var frames: usize = 0;
    while (!try fillWritten(h)) : (frames += 1) {
        if (frames >= 40) return error.TestLiveRowsNeverWritten;
        try fillFrame(h, screen, input, approval);
    }
    try expectFillScrollbackIsStore(h, screen, &.{});
}

/// As `expectLiveRowsAfterCutLandOnce`, but the three live rows land before
/// the first recovery frame, which then has more rows than free screen rows.
fn expectLiveRowsInOneFrameAfterCutLandOnce(h: *Harness, screen: *FillScrollback, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt) !void {
    for ([_][]const u8{ "live A\n", "live B\n", "live C\n" }) |row| {
        _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, row, .unknown_raw);
    }
    var frames: usize = 0;
    while (!try fillWritten(h)) : (frames += 1) {
        if (frames >= 40) return error.TestLiveRowsNeverWritten;
        try fillFrame(h, screen, input, approval);
    }
    try expectFillScrollbackIsStore(h, screen, &.{});
}

/// The length of the band replay of `kind`, the frame after
/// `setUpBandReplay`, taken whole on a fresh terminal.
fn bandReplayFrameLen(kind: BandReplayKind, shifted: bool) !usize {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try setUpBandReplay(&h, &screen, &input, &approval, kind, shifted);
    var record = RecordFrameSink{ .file = h.file };
    defer record.deinit();
    h.shell.test_frame_sink = record.sink();
    defer h.shell.test_frame_sink = null;
    try fillFrame(&h, &screen, &input, &approval);
    if (h.last_frame.document_append_clear_rows == null) return error.TestNotABandReplay;
    return record.bytes.items.len;
}

/// Part `index` of `count` of a sweep's cuts: the cuts after the byte
/// counts from `len * index / count` up to `len * (index + 1) / count`. The
/// `count` parts cut after every byte count below `len` once, so a sweep too
/// slow for one test runs as several.
const CutPart = struct {
    index: usize = 0,
    count: usize = 1,

    const whole: CutPart = .{};

    fn start(part: CutPart, len: usize) usize {
        return len * part.index / part.count;
    }

    fn end(part: CutPart, len: usize) usize {
        return len * (part.index + 1) / part.count;
    }
};

test "the parts of a sweep cut after every byte count once" {
    for ([_]usize{ 0, 1, 2, 3, 409, 1680 }) |len| for ([_]usize{ 1, 2, 4 }) |count| {
        var next: usize = 0;
        for (0..count) |index| {
            const part: CutPart = .{ .index = index, .count = count };
            try std.testing.expectEqual(next, part.start(len));
            try std.testing.expect(part.start(len) <= part.end(len));
            next = part.end(len);
        }
        try std.testing.expectEqual(len, next);
    };
}

/// Cuts the band replay of `kind` after every byte count of `part`, each on
/// a fresh terminal, and checks after each that live rows land once and
/// every row of the store is in scrollback or on screen once.
fn sweepBandReplayCuts(kind: BandReplayKind, shifted: bool, part: CutPart) !BandReplaySweep {
    const alloc = std.testing.allocator;
    const frame_len = try bandReplayFrameLen(kind, shifted);
    var sweep: BandReplaySweep = .{};
    var accept = part.start(frame_len);
    while (accept < part.end(frame_len)) : (accept += 1) {
        errdefer std.debug.print("{t} shifted={}: band replay cut after {d} of {d} bytes\n", .{ kind, shifted, accept, frame_len });
        var h = try Harness.init(alloc, 40, 12, 4);
        defer h.deinit();
        var screen = try FillScrollback.init(40, 12);
        defer screen.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try setUpBandReplay(&h, &screen, &input, &approval, kind, shifted);
        var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
        h.shell.test_frame_sink = cut.sink();
        try fillFrame(&h, &screen, &input, &approval);
        h.shell.test_frame_sink = null;
        try std.testing.expectEqual(frame_len, cut.offered);
        if (h.last_frame.document_append_clear_rows == null) return error.TestNotABandReplay;
        const frame_cut = h.last_frame.cut orelse return error.TestReplayNotCut;
        sweep.cuts += 1;
        sweep.phases[@backingInt(frame_cut)] += 1;
        if (h.shell.transcriptCommitDiagnostic().state == .recovering) sweep.areas[@backingInt(try cutAreaAfter(&h))] += 1;
        try expectLiveRowsAfterCutLandOnce(&h, &screen, &input, &approval);
    }
    return sweep;
}

test "a recovery appends under its proven rows whatever a cut band replay left in the area, and keeps every row once" {
    // A cut leaves the area with rows the shadow proves from the progress,
    // with other rows, or with no transcript row. In each, the next frame
    // appends from under the proven run, so a scroll pushes only rows the
    // append wrote (`tests/tla/screen_proof/ScreenProof.tla` FrameOps), and
    // after the live rows, scrollback and the screen hold every row once.
    // Each kind's sweep has its own test; these two kinds leave all three
    // in both row parities, so they show the rule for each.
    var areas: [std.enums.values(CutArea).len]usize = @splat(0);
    for ([_]BandReplayKind{ .normal_buffer_recovery, .footer_growth_after_takeover }) |kind| for ([_]bool{ false, true }) |shifted| {
        const sweep = try sweepBandReplayCuts(kind, shifted, .whole);
        for (&areas, sweep.areas) |*total, count| total.* += count;
    };
    errdefer std.debug.print("cuts by what they left in the area (proven, other rows, blank): {any}\n", .{areas});
    for (areas) |count| try std.testing.expect(count > 0);
}

/// Sweeps the band replay of `kind`, over both row parities, and checks
/// that the sweep reached the document and the paint.
fn expectBandReplaySweep(kind: BandReplayKind) !void {
    for ([_]bool{ false, true }) |shifted| {
        const sweep = try sweepBandReplayCuts(kind, shifted, .whole);
        errdefer std.debug.print("{t} shifted={}: {d} cuts, by phase {any}\n", .{ kind, shifted, sweep.cuts, sweep.phases });
        try std.testing.expect(sweep.phases[@backingInt(FrameCut.paint)] > 0);
        try std.testing.expect(sweep.phases[@backingInt(FrameCut.document_append)] > 0);
    }
}

// A band replay clears the band before its paint, so only the rows its
// paint left equal to the frame's target are on screen. A cut anywhere, in
// its paint too, must leave an endpoint at or above the first row that is
// not, so every row reaches scrollback once.

test "a replay after a takeover cut at the start of its paint over a blank top row keeps every row once" {
    // The replay writes the three rows the takeover left owed, which scroll
    // into scrollback, and its clear leaves the band erased under the
    // paint. A cut before the paint's first byte keeps the area's top row,
    // blank in both the band and the frame's view, and nothing below it:
    // the endpoint must be the row under it, not the view's last row.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try setUpBandReplay(&h, &screen, &input, &approval, .normal_buffer_recovery, false);
    var cut = PartialFrameSink{ .file = h.file, .accept = 98, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    const frame_cut = h.last_frame.cut orelse return error.TestReplayNotCut;
    const top = h.shell.committed_frame_layout.transcript_area.top;
    try std.testing.expect(h.last_frame.document_append_clear_rows != null);
    try std.testing.expectEqual(FrameCut.paint, frame_cut);
    // The shadow proves the blank top row and no row under it.
    try std.testing.expectEqual(@as(u16, 1), try recoveryRunProven(&h));
    try std.testing.expect(try fillRowBlank(&screen, top));
    try expectLiveRowsAfterCutLandOnce(&h, &screen, &input, &approval);
}

/// Sweeps one half of the cuts of a resumed fill's slice, in one row
/// parity, and checks that the half reached `phase`. Its frame is the
/// longest band replay, so its sweep runs as four tests. The first half of
/// its cuts reaches the document and the second half the paint, so together
/// they check what `expectBandReplaySweep` checks for each other kind.
fn expectResumedFillSliceSweep(shifted: bool, half: usize, phase: FrameCut) !void {
    const sweep = try sweepBandReplayCuts(.catch_up_behind_view, shifted, .{ .index = half, .count = 2 });
    errdefer std.debug.print("catch_up_behind_view shifted={} half {d}: {d} cuts, by phase {any}\n", .{ shifted, half, sweep.cuts, sweep.phases });
    try std.testing.expect(sweep.phases[@backingInt(phase)] > 0);
}

test "a resumed fill's slice cut after any byte of its first half, then live rows, keeps every row once" {
    try expectResumedFillSliceSweep(false, 0, .document_append);
}

test "a resumed fill's slice cut after any byte of its second half, then live rows, keeps every row once" {
    try expectResumedFillSliceSweep(false, 1, .paint);
}

test "a resumed fill's slice one row lower cut after any byte of its first half, then live rows, keeps every row once" {
    try expectResumedFillSliceSweep(true, 0, .document_append);
}

test "a resumed fill's slice one row lower cut after any byte of its second half, then live rows, keeps every row once" {
    try expectResumedFillSliceSweep(true, 1, .paint);
}

test "a replay after a takeover cut after any byte, then live rows, keeps every row once" {
    try expectBandReplaySweep(.normal_buffer_recovery);
}

test "a replay of rows a taller footer displaced cut after any byte, then live rows, keeps every row once" {
    try expectBandReplaySweep(.footer_growth);
}

test "a replay of rows a taller footer displaced after a takeover cut after any byte, then live rows, keeps every row once" {
    try expectBandReplaySweep(.footer_growth_after_takeover);
}

test "a replay of rows owed at the view cut after any byte, then live rows, keeps every row once" {
    try expectBandReplaySweep(.catch_up_at_view);
}

const FrameCut = render_engine.terminal_diff.FrameCut;

/// The shape of a rewrite that shrinks a six-row notice to two rows.
const RewriteShrink = struct {
    /// Raw rows after the notice.
    raw_rows: usize,
    old_body: []const u8 = "a\nb\nc\nd\ne\nf",
    new_body: []const u8 = "longer line one\nlonger line two",
    /// A two-row draft grows the footer before the next frame, so that
    /// frame also displaces rows into history (`geometry_rebase`).
    footer_growth: bool = true,
    /// The live rows after the cut land before one frame, so the first
    /// recovery frame scrolls rows from its progress.
    live_rows_in_one_frame: bool = false,
};

/// Brings `h` to a stable anchor that shows a six-row notice, then
/// `shape.raw_rows` rows, and rewrites the notice to `shape.new_body`. The
/// rewrite moves the anchor onto the new flow before any frame shows it:
/// the shadow does not show the anchor's view.
fn setUpRewriteShrink(h: *Harness, screen: *FillScrollback, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt, shape: RewriteShrink) !void {
    const alloc = h.alloc;
    try h.shell.initViewport(&h.metrics, 1);
    const notice = try transcript_store.appendPinnedSemanticNoticeForTest(&h.shell, alloc, .{ .topic = "t", .tone = .information, .body = shape.old_body });
    try fillFrame(h, screen, input, approval);
    for (0..shape.raw_rows) |i| {
        var buf: [32]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "row {d}\n", .{i}), .unknown_raw);
        try fillFrame(h, screen, input, approval);
    }
    // The notice keeps its pin, so its rows are never final and the fill
    // never counts as written: run frames until the anchor is stable.
    for (0..3) |_| try fillFrame(h, screen, input, approval);
    try std.testing.expectEqual(.stable, h.shell.transcriptCommitDiagnostic().state);
    const before = try alloc.dupe(u8, h.shell.transcript_commit_state.stable.flow);
    defer alloc.free(before);
    try transcript_store.replacePinnedSemanticNoticeForTest(&h.shell, alloc, notice, .{ .topic = "t", .tone = .information, .body = shape.new_body });
    if (shape.footer_growth) for (0..2 * @as(usize, h.shell.layout.cols)) |_| try input.insertionState().insertSlice(alloc, "k");
    var source = try h.shell.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(!std.mem.startsWith(u8, source.bytes, before));
    try std.testing.expect(!try h.shell.stableViewShownForTest(alloc));
}

/// Sets up `setUpRewriteShrink` and cuts its frame after `accept` bytes.
/// Returns how many bytes the frame offered.
fn cutRewriteShrink(h: *Harness, screen: *FillScrollback, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt, shape: RewriteShrink, accept: usize) !usize {
    try setUpRewriteShrink(h, screen, input, approval, shape);
    var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    defer h.shell.test_frame_sink = null;
    try fillFrame(h, screen, input, approval);
    return cut.offered;
}

test "a rewrite that shrinks a notice while the footer grows, cut in its paint, keeps a proven endpoint" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    // The paint wrote the view's two rows and stopped in the row under
    // them, so the endpoint is the view's end, not the old notice's end.
    _ = try cutRewriteShrink(&h, &screen, &input, &approval, .{ .raw_rows = 0 }, 56);
    const frame_cut = h.last_frame.cut orelse return error.TestFrameNotCut;
    try std.testing.expectEqual(FrameCut.paint, frame_cut);
    // The shadow proves the view's two rows, so the next append starts
    // under them.
    try std.testing.expectEqual(@as(u16, 2), try recoveryRunProven(&h));
    try expectLiveRowsAfterCutLandOnce(&h, &screen, &input, &approval);
}

test "a rewrite that shrinks a notice while the footer grows, cut before its first byte, puts no replaced row in scrollback" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    // The terminal took none of the frame, so the screen still shows the
    // notice's six old rows: no row of the rewritten flow is on it.
    _ = try cutRewriteShrink(&h, &screen, &input, &approval, .{ .raw_rows = 0 }, 0);
    if (h.last_frame.cut == null) return error.TestFrameNotCut;
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.committed_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), h.last_frame.unplanned_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), try recoveryRunProven(&h));
    try expectLiveRowsAfterCutLandOnce(&h, &screen, &input, &approval);
}

test "a rewrite that shrinks a notice while the footer grows, cut after any byte, then live rows, keeps every row once" {
    for ([_]usize{ 0, 3 }) |raw_rows| try sweepRewriteShrink(.{ .raw_rows = raw_rows });
}

test "a rewrite that shrinks a notice while the footer grows, cut after any byte, then live rows in one frame, keeps every row once" {
    // The sweep that catches a proof one row too long, without the plant.
    try sweepRewriteShrink(.{ .raw_rows = 0, .live_rows_in_one_frame = true });
}

test "a rewrite that shrinks a notice with no footer growth, cut after any byte, then live rows, keeps every row once" {
    // The frame replays the rows the anchor owes behind its view, and a cut
    // in its paint leaves them in scrollback: the next view must not start
    // above them, or a later scroll writes its top row there again.
    for ([_]usize{ 0, 3 }) |raw_rows| try sweepRewriteShrink(.{ .raw_rows = raw_rows, .new_body = "one\ntwo", .footer_growth = false });
}

test "a rewrite that keeps a notice's first row while the footer grows, cut after any byte, then live rows, keeps every row once" {
    // The view's first row is the same before and after the rewrite, so
    // only the rows the shadow shows tell which version is on the screen.
    try sweepRewriteShrink(.{ .raw_rows = 0, .old_body = "same\nb\nc\nd\ne\nf", .new_body = "same\nlonger line two" });
}

test "a rewrite of long notice rows to two short ones while the footer grows, cut after any byte, then live rows, keeps every row once" {
    try sweepRewriteShrink(.{
        .raw_rows = 0,
        .old_body = "aaaaaaaaaa\nbbbbbbbbbb\ncccccccccc\ndddddddddd\neeeeeeeeee\nffffffffff",
        .new_body = "x\ny",
    });
}

/// Cuts a frame after `first_accept` bytes while a six-row notice is on the
/// screen, rewrites the notice while fx recovers, cuts the frame that writes
/// the rewrite after `rewrite_accept` bytes when given, then checks that
/// live rows land once and scrollback holds the store's rows.
fn expectRewriteWhileRecoveringKeepsRows(first_accept: usize, rewrite_accept: ?usize) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    const notice = try transcript_store.appendPinnedSemanticNoticeForTest(&h.shell, alloc, .{ .topic = "t", .tone = .information, .body = "a\nb\nc\nd\ne\nf" });
    for (0..4) |_| try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expectEqual(.stable, h.shell.transcriptCommitDiagnostic().state);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "row 0\n", .unknown_raw);
    var cut = PartialFrameSink{ .file = h.file, .accept = first_accept, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    try std.testing.expectEqual(.recovering, h.shell.transcriptCommitDiagnostic().state);
    try transcript_store.replacePinnedSemanticNoticeForTest(&h.shell, alloc, notice, .{ .topic = "t", .tone = .information, .body = "longer line one\nlonger line two" });
    if (rewrite_accept) |accept| {
        var rewrite_cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
        h.shell.test_frame_sink = rewrite_cut.sink();
        try fillFrame(&h, &screen, &input, &approval);
        h.shell.test_frame_sink = null;
    }
    try expectLiveRowsAfterCutLandOnce(&h, &screen, &input, &approval);
}

test "a rewrite while fx recovers from a frame cut in its paint, then live rows, keeps every row once" {
    try expectRewriteWhileRecoveringKeepsRows(25, null);
}

test "a rewrite while fx recovers from a frame cut before its first byte, then live rows, keeps every row once" {
    try expectRewriteWhileRecoveringKeepsRows(0, null);
}

test "a rewrite while fx recovers, its own frame cut after any byte, then live rows, keeps every row once" {
    // The frame that writes the rewrite rebases the projection; a cut in it
    // leaves the rebase owed, and the next frame scrolls from the progress
    // with no append, so every row it pushes must be proven.
    for ([_]usize{ 0, 25 }) |first_accept| {
        var accept: usize = 0;
        while (accept < 400) : (accept += 3) {
            errdefer std.debug.print("first cut at {d}, rewrite frame cut at {d}\n", .{ first_accept, accept });
            try expectRewriteWhileRecoveringKeepsRows(first_accept, accept);
        }
    }
}

/// How much of the second frame after a cut band replay the terminal
/// takes. A second frame it takes whole is the first recovery frame of the
/// band replay sweeps (`sweepBandReplayCuts`), so only cut ones are here.
const SecondFrameTake = enum { none, part };

/// Cuts a band replay after `first` bytes, then lands a live row in a
/// second frame that the terminal takes none of or part of, then
/// checks that live rows land once and scrollback holds the store's rows.
fn expectBandReplayThenSecondFrameKeepsRows(kind: BandReplayKind, shifted: bool, first: usize, second: SecondFrameTake) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try setUpBandReplay(&h, &screen, &input, &approval, kind, shifted);
    var cut = PartialFrameSink{ .file = h.file, .accept = first, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "live A\n", .unknown_raw);
    var second_cut = PartialFrameSink{ .file = h.file, .accept = switch (second) {
        .none => 0,
        .part => 40,
    }, .shell = &h.shell };
    h.shell.test_frame_sink = second_cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    try expectLiveRowsAfterCutLandOnce(&h, &screen, &input, &approval);
}

/// Cuts the band replay of `kind` after every byte count of `part`, then
/// for each cut lands a live row in a second frame that the terminal takes
/// none of, and in one that it takes part of
/// (`expectBandReplayThenSecondFrameKeepsRows`).
fn expectBandReplayThenSecondFrameSweep(kind: BandReplayKind, shifted: bool, part: CutPart) !void {
    const frame_len = try bandReplayFrameLen(kind, shifted);
    var first = part.start(frame_len);
    while (first < part.end(frame_len)) : (first += 1) {
        for (std.enums.values(SecondFrameTake)) |second| {
            errdefer std.debug.print("band replay {t} shifted {} cut after {d} of {d} bytes, second frame takes {t}\n", .{ kind, shifted, first, frame_len, second });
            try expectBandReplayThenSecondFrameKeepsRows(kind, shifted, first, second);
        }
    }
}

// After two cuts the clear before the alignment scroll must not erase rows
// the shadow shows, or the scroll puts blank rows in scrollback. Each kind
// of band replay, in each row parity, has its own test, and the resumed
// fill's slice, the longest replay, runs as four, so that no test runs for
// minutes under ThreadSanitizer.

test "a resumed fill's slice cut after any byte of its first quarter, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.catch_up_behind_view, false, .{ .index = 0, .count = 4 });
}

test "a resumed fill's slice cut after any byte of its second quarter, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.catch_up_behind_view, false, .{ .index = 1, .count = 4 });
}

test "a resumed fill's slice cut after any byte of its third quarter, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.catch_up_behind_view, false, .{ .index = 2, .count = 4 });
}

test "a resumed fill's slice cut after any byte of its last quarter, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.catch_up_behind_view, false, .{ .index = 3, .count = 4 });
}

test "a resumed fill's slice one row lower cut after any byte of its first quarter, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.catch_up_behind_view, true, .{ .index = 0, .count = 4 });
}

test "a resumed fill's slice one row lower cut after any byte of its second quarter, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.catch_up_behind_view, true, .{ .index = 1, .count = 4 });
}

test "a resumed fill's slice one row lower cut after any byte of its third quarter, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.catch_up_behind_view, true, .{ .index = 2, .count = 4 });
}

test "a resumed fill's slice one row lower cut after any byte of its last quarter, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.catch_up_behind_view, true, .{ .index = 3, .count = 4 });
}

test "a replay after a takeover cut after any byte, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.normal_buffer_recovery, false, .whole);
}

test "a replay after a takeover one row lower cut after any byte, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.normal_buffer_recovery, true, .whole);
}

test "a replay of rows a taller footer displaced cut after any byte, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.footer_growth, false, .whole);
}

test "a replay of rows a taller footer displaced one row lower cut after any byte, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.footer_growth, true, .whole);
}

test "a replay of rows a taller footer displaced after a takeover cut after any byte, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.footer_growth_after_takeover, false, .whole);
}

test "a replay of rows a taller footer displaced after a takeover one row lower cut after any byte, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.footer_growth_after_takeover, true, .whole);
}

test "a replay of rows owed at the view cut after any byte, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.catch_up_at_view, false, .whole);
}

test "a replay of rows owed at the view one row lower cut after any byte, then a second frame cut, then live rows, keeps every row once" {
    try expectBandReplayThenSecondFrameSweep(.catch_up_at_view, true, .whole);
}

/// Streams rows through fx, cuts a frame, then lands live rows, with the
/// planted bug `plant` (`TranscriptRuntime.test_plant_kept`). Each frame's
/// proof and append resume from kept presentation states, and the recovery
/// after the cut resumes from the receipt's.
fn runWithKeptPlant(plant: @FieldType(transcript_runtime.TranscriptRuntime, "test_plant_kept")) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    for (0..20) |row| {
        var line_buf: [32]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "item {d}\n", .{row}), .unknown_raw);
        try fillFrame(&h, &screen, &input, &approval);
    }
    h.shell.test_plant_kept = plant;
    for (0..4) |row| {
        var line_buf: [32]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "more {d}\n", .{row}), .unknown_raw);
        try fillFrame(&h, &screen, &input, &approval);
    }
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "cut row\n", .unknown_raw);
    var cut = PartialFrameSink{ .file = h.file, .accept = 60, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    try std.testing.expectEqual(.recovering, h.shell.transcriptCommitDiagnostic().state);
    try expectLiveRowsAfterCutLandOnce(&h, &screen, &input, &approval);
}

test "the prefix oracle catches a wrong kept presentation state in the proof's slot and in the receipt's copy" {
    // Only test builds check a kept state against a feed of the whole flow
    // (`source_preparation.prefix_oracle`), on every use: by the proof and
    // by the append, for the anchor's states and for the receipt's.
    try runWithKeptPlant(.none);
    try std.testing.expectError(error.TranscriptOracleMismatch, runWithKeptPlant(.proof_slot));
    try std.testing.expectError(error.TranscriptOracleMismatch, runWithKeptPlant(.receipt_slot));
}

test "the test-build check catches a kept proof that answers other than the shadow" {
    // Each read of the frame's kept proof measures the shadow again in test
    // builds, so a proof kept wrong, or read after the screen changed,
    // fails the frame.
    try std.testing.expectError(error.FrameProofKeptStale, runWithKeptPlant(.wrong_proof));
}

/// Lands rows and folded command output shown in full, cuts the next frame
/// after `accept` bytes (or records its length in `record` and stops), then
/// lands live rows on a terminal that takes `per_write` bytes a write (0:
/// all), and checks that every row is in scrollback or on screen once.
fn expectFoldedOutputCutKeepsRows(accept: usize, per_write: usize, record: ?*usize) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    const styles = commandOutputStyles();
    try h.shell.initViewport(&h.metrics, 1);
    for (0..10) |row| {
        var line_buf: [32]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "prefix {d}\n", .{row}), .unknown_raw);
        if (row % 3 == 2) try fillFrame(&h, &screen, &input, &approval);
    }
    for (0..8) |row| {
        var line_buf: [32]u8 = undefined;
        try h.shell.writeCommandOutputChunk(alloc, &h.metrics, styles, if (row % 3 == 2) .stderr else .stdout, try std.mem.print(&line_buf, "out line {d}\n", .{row}), true);
    }
    try h.shell.flushCommandOutputSummary(alloc, &h.metrics, styles, true);
    _ = h.shell.setTranscriptPresentationDepth(.full);
    for (0..3) |_| try fillFrame(&h, &screen, &input, &approval);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "after output 0\n", .unknown_raw);
    if (record) |len| {
        var whole = RecordFrameSink{ .file = h.file };
        defer whole.deinit();
        h.shell.test_frame_sink = whole.sink();
        defer h.shell.test_frame_sink = null;
        try fillFrame(&h, &screen, &input, &approval);
        len.* = whole.bytes.items.len;
        return;
    }
    var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    var tty = transcript_io.TestTty{ .file = h.file, .budget = per_write };
    const busy = per_write > 0;
    if (busy) h.shell.test_tty = &tty;
    defer h.shell.test_tty = null;
    for ([_][]const u8{ "live A\n", "live B\n", "live C\n" }) |row| {
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, row, .unknown_raw);
        if (busy) {
            tty.budget = per_write;
            try h.shell.drainOwedBytes(&h.metrics);
        }
        try fillFrame(&h, &screen, &input, &approval);
    }
    var frames: usize = 0;
    while (true) : (frames += 1) {
        if (frames >= 40) return error.TestLiveRowsNeverWritten;
        if (busy) tty.budget = per_write;
        try h.shell.drainOwedBytes(&h.metrics);
        if (try fillWritten(&h) and !h.shell.hasOwedBytes()) break;
        if (h.shell.hasOwedBytes()) try capturePhysicalFrameInto(&h, &screen) else try fillFrame(&h, &screen, &input, &approval);
    }
    try capturePhysicalFrameInto(&h, &screen);
    // The prepared source holds the output folded, so `fillStoreRows` has
    // no row for each output line: count each row in what a person can
    // scroll through instead.
    var all = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
    defer freeFillRows(alloc, &all);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    for (0..10) |row| try names.append(alloc, try alloc.print("prefix {d}", .{row}));
    for (0..8) |row| try names.append(alloc, try alloc.print("out line {d}", .{row}));
    for ([_][]const u8{ "after output 0", "live A", "live B", "live C" }) |name| try names.append(alloc, try alloc.dupe(u8, name));
    for (names.items) |name| {
        var count: usize = 0;
        for (all.items) |row| {
            if (std.mem.eql(u8, std.mem.trim(u8, row, " "), name)) count += 1;
        }
        if (count != 1) {
            std.debug.print("folded output: row \"{s}\" is there {d} times\n", .{ name, count });
            return error.TestScrollbackIsNotTheStore;
        }
    }
}

test "folded command output shown in full, a frame cut after any byte, then live rows, keeps every row once" {
    // Command output folded in the store and drawn in full on screen: a cut
    // anywhere in the next frame, on an idle terminal or one that takes 3000
    // bytes a write, still writes every row once.
    var frame_len: usize = 0;
    try expectFoldedOutputCutKeepsRows(0, 0, &frame_len);
    for ([_]usize{ 0, 3000 }) |per_write| {
        var accept: usize = 0;
        while (accept < frame_len) : (accept += 1) {
            errdefer std.debug.print("folded output: frame cut after {d} of {d} bytes, {d} bytes a write\n", .{ accept, frame_len, per_write });
            try expectFoldedOutputCutKeepsRows(accept, per_write, null);
        }
    }
}

/// Lands more rows than the screen holds, makes the screen `pushed` rows
/// shorter, with the cursor probe's answer, then lands live rows on a
/// terminal that takes `per_write` bytes a write, and checks that scrollback
/// and the screen hold every row of the store once, in order. A settled
/// resize redraws every row, and fx never lets a redraw be cut
/// (`terminal_diff` TerminalRedrawCut): a busy terminal is owed its tail.
fn expectMeasuredShorterScreenKeepsRows(pushed: u16, per_write: usize) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    for (0..30) |row| {
        var line_buf: [32]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "item {d}\n", .{row}), .unknown_raw);
        if (row % 3 == 2) try fillFrame(&h, &screen, &input, &approval);
    }
    for (0..3) |_| try fillFrame(&h, &screen, &input, &approval);
    // A shorter screen keeps the cursor's row and pushes the rows above it
    // into the terminal's scrollback, as xterm and VTE do; the probe then
    // finds the cursor that many rows higher than fx expects.
    var push_buf: [48]u8 = undefined;
    var push: std.ArrayList(u8) = .empty;
    defer push.deinit(alloc);
    try push.appendSlice(alloc, "\x1b7\x1b[12;1H");
    for (0..pushed) |_| try push.append(alloc, '\n');
    try push.appendSlice(alloc, try std.mem.print(&push_buf, "\x1b8\x1b[{d}A", .{pushed}));
    try screen.feed(push.items);
    try h.vt.feed(push.items);
    try screen.grid.resize(40, 12 - pushed);
    try h.vt.resize(40, 12 - pushed);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(40, 12 - pushed, 4), true, null);
    h.shell.resize_history_row_delta = pushed;
    var tty = transcript_io.TestTty{ .file = h.file, .budget = per_write };
    h.shell.test_tty = &tty;
    defer h.shell.test_tty = null;
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.resize_history_row_delta = null;
    for ([_][]const u8{ "live A\n", "live B\n", "live C\n" }) |row| {
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, row, .unknown_raw);
        tty.budget = per_write;
        try h.shell.drainOwedBytes(&h.metrics);
        if (!h.shell.hasOwedBytes()) try fillFrame(&h, &screen, &input, &approval);
    }
    // Frame after each full drain: a frame fx skipped while bytes were owed
    // is still due, and only a frame lands the live rows.
    var steps: usize = 0;
    var frames: usize = 0;
    while (true) : (steps += 1) {
        if (steps >= 20_000 or frames >= 40) return error.TestLiveRowsNeverWritten;
        tty.budget = per_write;
        try h.shell.drainOwedBytes(&h.metrics);
        if (h.shell.hasOwedBytes()) continue;
        try fillFrame(&h, &screen, &input, &approval);
        frames += 1;
        if (!h.shell.hasOwedBytes() and try fillWritten(&h)) break;
    }
    try capturePhysicalFrameInto(&h, &screen);
    try expectFillScrollbackIsStore(&h, &screen, &.{});
}

test "a shorter screen fx measured, redrawn on a terminal that takes 3000, 7, or 1 bytes a write, then live rows, keeps every row once" {
    // The resize leaves the rows above the screen in the terminal's own
    // scrollback, measured from where the view starts. The redraw after it
    // goes out a few bytes at a time, and the rows between that origin and
    // the view must neither be dropped nor written twice.
    for ([_]u16{ 2, 4 }) |pushed| for ([_]usize{ 3000, 7, 1 }) |per_write| {
        errdefer std.debug.print("{d} rows shorter, {d} bytes a write\n", .{ pushed, per_write });
        try expectMeasuredShorterScreenKeepsRows(pushed, per_write);
    };
}

/// How a resize while fx recovers changes the terminal.
const RecoveryResize = enum { narrower, wider, shorter, taller };

/// The most frames after a resize while fx recovers that the owed rows may
/// take to reach scrollback (`expectResizeWhileRecoveringKeepsRows`): the
/// three frames that land the live rows, and none after them.
const resize_recovery_frame_bound = 3;

/// Lands rows and a pinned notice through fx, cuts the next frame after
/// `accept` bytes, resizes the terminal as `resize` says (settled, or first
/// live with a frame between, as a terminal reports it), rewrites the notice
/// when `rewrite`, then lands live rows. Checks that
/// every row of the store is in scrollback or on screen once, in order, and
/// returns how many frames after the resize the owed rows took.
fn expectResizeWhileRecoveringKeepsRows(accept: usize, resize: RecoveryResize, live_first: bool, rewrite: bool) !usize {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    const notice = try transcript_store.appendPinnedSemanticNoticeForTest(&h.shell, alloc, .{ .topic = "t", .tone = .information, .body = "a\nb\nc" });
    for (0..9) |row| {
        var line_buf: [32]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "item {d}\n", .{row}), .unknown_raw);
        if (row % 3 == 2) try fillFrame(&h, &screen, &input, &approval);
    }
    for (0..3) |_| try fillFrame(&h, &screen, &input, &approval);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "item 9\n", .unknown_raw);
    var cut = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    const cols: u16, const rows: u16 = switch (resize) {
        .narrower => .{ 30, 12 },
        .wider => .{ 50, 12 },
        .shorter => .{ 40, 10 },
        .taller => .{ 40, 14 },
    };
    try screen.grid.resize(cols, rows);
    try h.vt.resize(cols, rows);
    if (live_first) {
        try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(cols, rows, 4), false, null);
        try fillFrame(&h, &screen, &input, &approval);
    }
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(cols, rows, 4), true, null);
    // Unpin the test-only notice once the cut and resize have happened (leaving
    // its text unchanged when `!rewrite`), matching `settleResetChain`, so the
    // finality-gated reset can flush final history instead of holding row 0.
    try transcript_store.replacePinnedSemanticNoticeForTest(&h.shell, alloc, notice, .{
        .topic = "t",
        .tone = .information,
        .body = if (rewrite) "longer line one\nlonger line two" else "a\nb\nc",
    });
    var frames: usize = 0;
    for ([_][]const u8{ "live A\n", "live B\n", "live C\n" }) |row| {
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, row, .unknown_raw);
        try fillFrame(&h, &screen, &input, &approval);
        frames += 1;
    }
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 40) return error.TestOwedRowsNeverWritten;
        try fillFrame(&h, &screen, &input, &approval);
    }
    try expectFillScrollbackIsStore(&h, &screen, &.{});
    return frames;
}

test "a resize while fx recovers from a cut, then live rows, keeps every row once and writes the owed rows within a few frames" {
    // A resize reflows the terminal's rows, which the shadow does not do, so
    // no row is proven until the frame that repaints them commits. Rows owed
    // then reach scrollback in a later frame, never twice.
    const alloc = std.testing.allocator;
    const frame_len = len: {
        var h = try Harness.init(alloc, 40, 12, 4);
        defer h.deinit();
        var screen = try FillScrollback.init(40, 12);
        defer screen.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try h.shell.initViewport(&h.metrics, 1);
        for (0..9) |row| {
            var line_buf: [32]u8 = undefined;
            _ = try h.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line_buf, "item {d}\n", .{row}), .unknown_raw);
            if (row % 3 == 2) try fillFrame(&h, &screen, &input, &approval);
        }
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "item 9\n", .unknown_raw);
        var record = RecordFrameSink{ .file = h.file };
        defer record.deinit();
        h.shell.test_frame_sink = record.sink();
        defer h.shell.test_frame_sink = null;
        try fillFrame(&h, &screen, &input, &approval);
        break :len record.bytes.items.len;
    };
    var most_frames: usize = 0;
    for (std.enums.values(RecoveryResize)) |resize| for ([_]bool{ false, true }) |live_first| for ([_]bool{ false, true }) |rewrite| {
        var accept: usize = 0;
        while (accept < frame_len + 64) : (accept += 7) {
            errdefer std.debug.print("resize {t} live first {} rewrite {} after a cut at {d} bytes\n", .{ resize, live_first, rewrite, accept });
            const frames = try expectResizeWhileRecoveringKeepsRows(accept, resize, live_first, rewrite);
            if (frames > resize_recovery_frame_bound) std.debug.print("owed rows took {d} frames\n", .{frames});
            most_frames = @max(most_frames, frames);
            try std.testing.expect(frames <= resize_recovery_frame_bound);
        }
    };
    std.debug.print("a resize while fx recovers: owed rows written within {d} frames\n", .{most_frames});
}

/// Cuts the frame after `setUpRewriteShrink` after every byte count below
/// its length, each on a fresh terminal, then checks that live rows land
/// once and scrollback holds the store's rows, not the rewritten notice's
/// old ones.
fn sweepRewriteShrink(shape: RewriteShrink) !void {
    const alloc = std.testing.allocator;
    const frame_len = len: {
        var h = try Harness.init(alloc, 40, 12, 4);
        defer h.deinit();
        var screen = try FillScrollback.init(40, 12);
        defer screen.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        break :len try cutRewriteShrink(&h, &screen, &input, &approval, shape, std.math.maxInt(usize));
    };
    var accept: usize = 0;
    while (accept < frame_len) : (accept += 1) {
        errdefer std.debug.print("rewrite shrink with {d} rows after the notice, to \"{s}\", footer growth {}, cut after {d} of {d} bytes\n", .{ shape.raw_rows, shape.new_body, shape.footer_growth, accept, frame_len });
        var h = try Harness.init(alloc, 40, 12, 4);
        defer h.deinit();
        var screen = try FillScrollback.init(40, 12);
        defer screen.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try std.testing.expectEqual(frame_len, try cutRewriteShrink(&h, &screen, &input, &approval, shape, accept));
        _ = h.last_frame.cut orelse return error.TestFrameNotCut;
        if (shape.live_rows_in_one_frame) {
            try expectLiveRowsInOneFrameAfterCutLandOnce(&h, &screen, &input, &approval);
        } else {
            try expectLiveRowsAfterCutLandOnce(&h, &screen, &input, &approval);
        }
    }
}

test "a cut frame after an invalid state leaves no row known at the area's top" {
    // An invalid state trusts nothing on the screen, so a frame the terminal
    // took none of cannot prove which row is at the area's top.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    try landItemsThroughFx(&h, &screen, &input, &approval);
    h.shell.invalidateTranscriptAnchor("test");
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "item 7\n", .unknown_raw);
    var cut = PartialFrameSink{ .file = h.file, .accept = 0, .shell = &h.shell };
    h.shell.test_frame_sink = cut.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    try std.testing.expectEqual(.recovering, h.shell.transcriptCommitDiagnostic().state);
    try std.testing.expectEqual(@as(u16, 0), try recoveryRunProven(&h));
    // The next frame paints the view whole, as after any invalid state.
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expectEqual(.stable, h.shell.transcriptCommitDiagnostic().state);
}

/// Items 0 to 6, every one through fx: four fit the area, and the frame
/// after the next three scrolls the first of them to scrollback.
fn landItemsThroughFx(h: *Harness, screen: *FillScrollback, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt) !void {
    for (0..7) |row| {
        var line_buf: [32]u8 = undefined;
        _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, try std.mem.print(&line_buf, "item {d}\n", .{row}), .unknown_raw);
        if (row == 3 or row == 6) try fillFrame(h, screen, input, approval);
    }
    try std.testing.expectEqual(.stable, h.shell.transcriptCommitDiagnostic().state);
}

/// Every `item N` row in scrollback and on screen, once, in order, `count` rows.
fn expectItemsOnceInOrder(h: *Harness, screen: *FillScrollback, count: usize) !void {
    var rows = try screen.allRows(h.alloc, h.shell.committed_frame_layout.transcript_area.bottom);
    defer freeFillRows(h.alloc, &rows);
    var next: usize = 0;
    for (rows.items) |row| {
        if (!std.mem.startsWith(u8, row, "item ")) continue;
        const number = std.fmt.parseInt(usize, row["item ".len..], 10) catch return error.TestReplyRowDamaged;
        if (number != next) {
            std.debug.print("item {d} where item {d} was due\n", .{ number, next });
            return error.TestReplyRowsOutOfOrder;
        }
        next += 1;
    }
    try std.testing.expectEqual(count, next);
}

test "a deferred frame cut anywhere in its paint, after the area grows back and a row lands, lands every row once" {
    // As above, but the deferred frame is cut, at every byte up to 400:
    // before its paint, in its paint before it changed the
    // area's top row, inside that row after the paint changed it (the row is
    // then part old row, part view), and below it.
    var painted = try deferredFramePainted(std.testing.allocator);
    defer painted.deinit();
    var seen: std.EnumSet(DeferredCutTop) = .empty;
    var accept: usize = 0;
    while (accept <= 400) : (accept += 1) {
        errdefer std.debug.print("deferred frame cut after {d} bytes\n", .{accept});
        seen.insert(try expectDeferredCutLandsRows(accept, &painted));
    }
    // A deferred frame scrolls no row, so every case but `scrolled`.
    var every: std.EnumSet(DeferredCutTop) = .full;
    every.remove(.scrolled);
    try std.testing.expect(seen.eql(every));
}

/// The rows the shadow proves from the recovery's progress at the
/// transcript area's top, as the next frame reads them
/// (`TranscriptRuntime.recoveryRunProven`).
fn recoveryRunProven(h: *Harness) !u16 {
    try std.testing.expectEqual(.recovering, h.shell.transcriptCommitDiagnostic().state);
    var source = try h.shell.prepareTranscriptSource(h.alloc, null);
    defer source.deinit(h.alloc);
    return h.shell.recoveryRunProvenForTest(h.alloc, &source, h.shell.committed_frame_layout.transcript_area);
}

/// Where a cut deferred frame's bytes stopped, as the area's top row shows.
const DeferredCutTop = enum { before_paint, top_row_unpainted, top_row_torn, top_row_painted, scrolled, whole };

/// Reads the area's top row in the shadow after the frame: the row the
/// whole frame writes there (`painted`), the row the shadow held before the
/// frame (`before`), or neither. It compares rows at the same place, so it
/// tells them apart only for a frame that scrolled no row, as a deferred
/// frame does; a cut frame that scrolled reads `scrolled`.
fn deferredCutTop(
    frame: TestFrameObservation,
    shadow: *const vt_emulator.Grid,
    before: *const vt_emulator.Grid,
    painted: *const vt_emulator.Grid,
    area_top: u16,
) DeferredCutTop {
    const cut = frame.cut orelse return .whole;
    if (cut != .paint) return .before_paint;
    if (frame.committed_scroll_rows != 0 or frame.unplanned_scroll_rows != 0) return .scrolled;
    if (vt_emulator.Grid.rowsMatchAt(shadow.*, area_top, painted.*, area_top)) return .top_row_painted;
    if (vt_emulator.Grid.rowsMatchAt(shadow.*, area_top, before.*, area_top)) return .top_row_unpainted;
    return .top_row_torn;
}

/// Lands items 0 to 7, the last through a frame the terminal took none of,
/// then types a draft that makes the area a row shorter: the next frame is
/// the deferred one. Items 4 and 5 carry a non-blank second line so shrinking
/// the area by one row replaces `item 4` at the top row with `continuation 4`
/// rather than an atomic `ESC[K` blank erase, exercising mid-row torn cuts.
fn setUpDeferredCut(h: *Harness, screen: *FillScrollback, input: *InputRuntime, approval: *approval_prompt.ApprovalPrompt) !void {
    try h.shell.initViewport(&h.metrics, 1);
    for (0..7) |row| {
        var line_buf: [64]u8 = undefined;
        const text = if (row == 4 or row == 5)
            try std.mem.print(&line_buf, "item {d}\ncontinuation {d}\n", .{ row, row })
        else
            try std.mem.print(&line_buf, "item {d}\n", .{row});
        _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, text, .unknown_raw);
        if (row == 3 or row == 6) try fillFrame(h, screen, input, approval);
    }
    try std.testing.expectEqual(.stable, h.shell.transcriptCommitDiagnostic().state);
    _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, "item 7\n", .unknown_raw);
    var cut_init = PartialFrameSink{ .file = h.file, .accept = 0, .shell = &h.shell };
    h.shell.test_frame_sink = cut_init.sink();
    try fillFrame(h, screen, input, approval);
    h.shell.test_frame_sink = null;
    for (0..60) |_| try input.insertionState().insertSlice(h.alloc, "k");
}

/// The shadow after the deferred frame of `setUpDeferredCut` when the
/// terminal takes all of it. The caller owns the grid.
fn deferredFramePainted(alloc: Allocator) !vt_emulator.Grid {
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try setUpDeferredCut(&h, &screen, &input, &approval);
    try fillFrame(&h, &screen, &input, &approval);
    if (h.last_frame.cut != null) return error.TestDeferredFrameCut;
    const shadow = h.shell.shadow_vt orelse return error.TestNoShadow;
    return shadow.duplicate(alloc);
}

fn expectDeferredCutLandsRows(accept: usize, painted: *const vt_emulator.Grid) !DeferredCutTop {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    // A draft makes the area a row shorter, and the deferred frame is cut.
    try setUpDeferredCut(&h, &screen, &input, &approval);
    var before = try (h.shell.shadow_vt orelse return error.TestNoShadow).duplicate(alloc);
    defer before.deinit();
    var cut_defer = PartialFrameSink{ .file = h.file, .accept = accept, .shell = &h.shell };
    h.shell.test_frame_sink = cut_defer.sink();
    try fillFrame(&h, &screen, &input, &approval);
    h.shell.test_frame_sink = null;
    if (accept == 80) try std.testing.expectEqual(.recovering, h.shell.transcriptCommitDiagnostic().state);
    // The screen's top row stays the progress's next row until the paint
    // changes it, and no row is known there once it is half painted.
    const area_top = h.shell.committed_frame_layout.transcript_area.top;
    const top = deferredCutTop(h.last_frame, h.shell.shadow_vt orelse return error.TestNoShadow, &before, painted, area_top);
    switch (top) {
        .before_paint, .top_row_unpainted => try std.testing.expect(try recoveryRunProven(&h) > 0),
        .top_row_torn => try std.testing.expectEqual(@as(u16, 0), try recoveryRunProven(&h)),
        .top_row_painted, .whole => {},
        .scrolled => return error.TestDeferredCutScrolled,
    }

    // The draft goes and a ninth row lands: the screen's top row is not the
    // progress's next row unless the cut came before the paint.
    input.deinit(alloc);
    input = InputRuntime{};
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "item 8\n", .unknown_raw);
    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 15) return error.TestRecoveryNeverFinished;
        try fillFrame(&h, &screen, &input, &approval);
    }

    try expectItemsOnceInOrder(&h, &screen, 9);
    return top;
}

test "the resumed fill's busy-frame law catches frames that change the screen but make no progress" {
    // The planted bug defers every recovering frame and flips a mark on the
    // screen each time, so the screen changes on every frame and nothing
    // moves: a law that asked only for a changed screen would pass it.
    plant_busy_flip = true;
    defer plant_busy_flip = false;
    var busy: usize = 0;
    for (@import("fuzz_corpus").resumed_history_fill) |input| {
        std.testing.fuzz({}, fuzzResumedHistoryFill, .{ .corpus = &.{input} }) catch |err| {
            if (err == error.TestBusyFrame) busy += 1;
        };
    }
    try std.testing.expect(busy > 0);
}

test "a recovery that would scroll more rows than the flow has after its progress fails the frame" {
    // The planted bug plans one row more than the flow has after the
    // progress, which would push a row of no flow row into scrollback.
    var painted = try deferredFramePainted(std.testing.allocator);
    defer painted.deinit();
    screen_proof.test_plant_follows = .scroll_past_flow;
    defer screen_proof.test_plant_follows = .none;
    try std.testing.expectError(error.FrameScrollPastFlow, expectDeferredCutLandsRows(0, &painted));
}

test "the resumed fill's laws catch a screen proof that trusts every row" {
    // The planted bug trusts every row of the area without a look at the
    // shadow, as trust by a row's identity would, so a frame scrolls a row
    // no frame wrote there (`tests/tla/screen_proof/ScreenProof.tla`
    // mutant-derive-by-identity): some saved fill must fail.
    screen_proof.test_plant = .every_row;
    defer screen_proof.test_plant = .none;
    var failed: usize = 0;
    for (@import("fuzz_corpus").resumed_history_fill) |input| {
        std.testing.fuzz({}, fuzzResumedHistoryFill, .{ .corpus = &.{input} }) catch {
            failed += 1;
        };
    }
    try std.testing.expect(failed > 0);
}

test "the resumed fill's laws catch a screen proof that counts one row too many" {
    // The saved input "a-proof-one-row-too-long-scrolls-a-row-no-frame-wrote"
    // scrolls the row the planted bug proves too many before a paint
    // repairs it.
    screen_proof.test_plant = .one_row_too_many;
    defer screen_proof.test_plant = .none;
    var failed: usize = 0;
    for (@import("fuzz_corpus").resumed_history_fill) |input| {
        std.testing.fuzz({}, fuzzResumedHistoryFill, .{ .corpus = &.{input} }) catch {
            failed += 1;
        };
    }
    try std.testing.expect(failed > 0);
}

test "the cut sweeps catch a screen proof that counts one row too many" {
    // The planted bug proves one row under the rows the shadow shows. It
    // breaks a law only when a scroll pushes that row before a paint
    // repairs it, which a rewrite cut at every byte reaches
    // (`tests/tla/screen_proof/ScreenProof.tla` Trust). Live rows that land
    // one per frame fit the free rows under the cut and scroll nothing,
    // so they land in one frame here, which must scroll.
    screen_proof.test_plant = .one_row_too_many;
    defer screen_proof.test_plant = .none;
    try std.testing.expectError(error.TestScrollbackIsNotTheStore, sweepRewriteShrink(.{ .raw_rows = 0, .live_rows_in_one_frame = true }));
}

fn expectHistoryFillCompletesOnSmallWriteTty(per_write: usize, lines: usize) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 100, 40, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(100, 40);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    try installNumberedHistoryForTest(&h, lines);

    var tty = transcript_io.TestTty{ .file = h.file, .budget = per_write };
    h.shell.test_tty = &tty;
    defer h.shell.test_tty = null;

    // Upper bound well above total bytes / per_write, small enough to catch a livelock quickly.
    const max_steps = lines * 160 / per_write + 200;
    var steps: usize = 0;
    while (true) {
        tty.budget = per_write;
        try h.shell.drainOwedBytes(&h.metrics);
        const drained_all_owed = !h.shell.hasOwedBytes();
        const done = try fillWritten(&h);
        if (done and drained_all_owed) break;
        if (steps >= max_steps) {
            const diag = h.shell.transcriptCommitDiagnostic();
            std.debug.print(
                "livelock with per_write={d} after {d} steps: state={s} visual_offset={d} history_visual_offset={d} owed={d}\n",
                .{ per_write, steps, @tagName(diag.state), diag.visual_offset, diag.history_visual_offset, h.shell.terminal_owed.totalOwed() },
            );
            return error.TestBusyTtyLivelocked;
        }
        steps += 1;
        if (drained_all_owed and !done) {
            try fillFrame(&h, &screen, &input, &approval);
        } else {
            try capturePhysicalFrameInto(&h, &screen);
        }
    }
    try capturePhysicalFrameInto(&h, &screen);
    try std.testing.expect(h.shell.terminalHoldsCommittedFrame());
    try expectFillScrollbackIsStore(&h, &screen, &.{});
    try std.testing.expect(h.shell.shadow_vt.?.sameVisibleState(screen.grid));
}

test "a busy terminal that takes at most 1024, 7, or 1 bytes per write finishes a large history fill once, in order" {
    try expectHistoryFillCompletesOnSmallWriteTty(1024, 120);
    try expectHistoryFillCompletesOnSmallWriteTty(7, 60);
    try expectHistoryFillCompletesOnSmallWriteTty(1, 60);
}

test "a busy terminal that takes at most 1024, 7, or 1 bytes per write finishes a resize reset frame and keeps control writes in order" {
    const alloc = std.testing.allocator;
    for ([_]usize{ 1024, 7, 1 }) |per_write| {
        var h = try Harness.init(alloc, 100, 40, 4);
        defer h.deinit();
        var screen = try FillScrollback.init(100, 40);
        defer screen.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try h.shell.initViewport(&h.metrics, 1);
        for (0..50) |row| {
            var line_buf: [64]u8 = undefined;
            _ = try h.shell.appendRawTranscriptEntryClassified(
                alloc,
                try std.mem.print(&line_buf, "history row {d:0>5} with some words\n", .{row}),
                .unknown_raw,
            );
        }
        try fillFrame(&h, &screen, &input, &approval);
        // The first frame owes the rows above its view; later frames write them.
        while (h.shell.historyCatchupPending()) try fillFrame(&h, &screen, &input, &approval);
        try std.testing.expect(try fillWritten(&h));

        // Now resize while the terminal takes at most `per_write` bytes per write.
        var tty = transcript_io.TestTty{ .file = h.file, .budget = per_write };
        h.shell.test_tty = &tty;
        defer h.shell.test_tty = null;

        try screen.grid.resize(70, 30);
        try h.vt.resize(70, 30);
        try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, layoutFor(70, 30, 4), true, null);
        try std.testing.expect(h.shell.terminal_reset_pending);

        // First write starts the reset frame and owes its unsent tail.
        try fillFrame(&h, &screen, &input, &approval);
        try std.testing.expect(transcript_io.hasOwedFrameBytes(&h.shell));
        try std.testing.expect(!h.shell.terminalHoldsCommittedFrame());
        // A control write arriving while the frame tail is owed waits behind it.
        h.shell.writeTerminalTitle(&h.metrics, "\x1b]0;Resized Title\x1b\\");
        try std.testing.expect(h.shell.terminal_owed.len > 0);

        const max_steps = 40_000 / per_write + 200;
        var steps: usize = 0;
        while (h.shell.hasOwedBytes() or !try fillWritten(&h)) : (steps += 1) {
            try std.testing.expect(steps < max_steps);
            tty.budget = per_write;
            try h.shell.drainOwedBytes(&h.metrics);
            if (!h.shell.hasOwedBytes() and !try fillWritten(&h)) {
                try fillFrame(&h, &screen, &input, &approval);
            } else {
                try capturePhysicalFrameInto(&h, &screen);
            }
        }
        try capturePhysicalFrameInto(&h, &screen);
        try std.testing.expect(h.shell.terminalHoldsCommittedFrame());
        try std.testing.expect(!h.shell.terminal_reset_pending);
        try std.testing.expect(h.shell.shadow_vt.?.sameVisibleState(screen.grid));
    }
}

test "an answered question from a saved result shows its control bytes as text, inline and in the full transcript" {
    // A resume decodes the saved `ask_user_question`
    // result, whose JSON can hold any control byte
    // (`app_session_runtime.zig` `writeAnsweredQuestionResult`), so the
    // block draws its question and answer as text (RULES S8).
    const alloc = std.testing.allocator;
    const question_answer = @import("../core/agent/question_answer.zig");
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const saved = "[{\"question\":\"Pick a \\u001b[2J b \\u001b[31mred c \\u001b]8;;https://example.com\\u001b\\\\link\\u001b]8;;\\u001b\\\\ d \\u009b31m e\"," ++
        "\"answer\":\"ans a \\u001b[2J b \\u001b[31mred \\u009b31m e\"}]";
    const answers = (try question_answer.decodeJson(arena_state.allocator(), saved)).?;

    var h = try Harness.init(alloc, 72, 30, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    const inline_offset = try h.file.length(io_mod.getIo());
    _ = try h.shell.appendQuestionAnswers(h.alloc, answers);
    try h.renderTranscriptFrame();
    try h.flush();
    const inline_bytes = try readEmittedSince(&h, inline_offset);
    defer h.alloc.free(inline_bytes);

    var terminal = shell_runtime.TerminalState{};
    const full_offset = try h.file.length(io_mod.getIo());
    try app_lifecycle.openFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
    try h.renderTranscriptFrame();
    try h.flush();
    const full_bytes = try readEmittedSince(&h, full_offset);
    defer h.alloc.free(full_bytes);
    try app_lifecycle.closeFullTranscript(alloc, &terminal, &h.shell, &h.metrics);

    for ([_][]const u8{ inline_bytes, full_bytes }, [_][]const u8{ "inline", "full transcript" }) |painted, view| {
        for ([_][]const u8{ "\x1b[2J", "\x1b[31m", "\x1b]8;;https://example.com", "\xc2\x9b" }) |control| {
            errdefer std.debug.print("{s}: raw {f} in {f}\n", .{ view, std.zig.fmtString(control), std.zig.fmtString(painted) });
            try std.testing.expect(std.mem.find(u8, painted, control) == null);
        }
        for ([_][]const u8{ "\\x1b[2J", "\\u{009b}31m" }) |shown| {
            errdefer std.debug.print("{s}: no {s} in {f}\n", .{ view, shown, std.zig.fmtString(painted) });
            try std.testing.expect(std.mem.count(u8, painted, shown) >= 2);
        }
    }
}

/// A run of frames on a terminal that can be busy: while `busy` is set, the
/// terminal takes at most that many bytes per write, owed bytes first.
const BusyTerminalRun = struct {
    h: *Harness,
    screen: *FillScrollback,
    input: *InputRuntime,
    approval: *approval_prompt.ApprovalPrompt,
    tty: transcript_io.TestTty,
    busy: ?usize = null,
    next_row: usize = 0,

    fn frame(self: *BusyTerminalRun) !void {
        if (self.busy) |budget| {
            self.tty.budget = budget;
            self.h.shell.test_tty = &self.tty;
            try self.h.shell.drainOwedBytes(&self.h.metrics);
            self.tty.budget = budget;
        } else self.h.shell.test_tty = null;
        try fillFrame(self.h, self.screen, self.input, self.approval);
    }

    /// Lands "row N", followed by `letters` letters when it is not 0.
    fn row(self: *BusyTerminalRun, letters: usize) !void {
        var buf: [160]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("row {d}", .{self.next_row});
        self.next_row += 1;
        if (letters > 0) {
            try w.writeByte(' ');
            for (0..letters) |i| try w.writeByte(@as(u8, 'a') + @as(u8, @intCast(i % 26)));
        }
        try w.writeByte('\n');
        _ = try self.h.shell.appendRawTranscriptEntryClassified(self.h.alloc, w.buffered(), .unknown_raw);
    }

    /// Lands rows with these letter counts, then a frame the terminal takes
    /// `accept` bytes of; with `block_cleanup` it takes none of the cleanup.
    fn cutFrame(self: *BusyTerminalRun, rows: []const usize, accept: usize, block_cleanup: bool) !void {
        for (rows) |letters| try self.row(letters);
        var cut = PartialFrameSink{ .file = self.h.file, .accept = accept, .shell = &self.h.shell, .block_cleanup = block_cleanup };
        self.h.shell.test_frame_sink = cut.sink();
        defer self.h.shell.test_frame_sink = null;
        try self.frame();
    }

    fn growFooter(self: *BusyTerminalRun, bytes: usize) !void {
        for (0..bytes) |_| try self.input.insertionState().insertSlice(self.h.alloc, "k");
        try self.frame();
    }

    fn clearFooter(self: *BusyTerminalRun) !void {
        self.input.inputResetState().clearCurrent(self.h.alloc);
        try self.frame();
    }
};

const FooterReplayCheck = enum { receipt, scrollback };

/// Cuts frames until rows are owed behind the view, then makes the footer
/// taller twice on a terminal that takes 7 bytes per write, so the second
/// footer change replays the owed rows with the row it displaces and the
/// terminal takes 7 bytes of it. With `.receipt` it checks what the
/// recovery owes; with `.scrollback` it lands live rows on an idle
/// terminal and checks that every row of the store is in scrollback or on
/// screen once, in order.
fn expectFooterReplayBehindViewKeepsRows(check: FooterReplayCheck) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try h.shell.initViewport(&h.metrics, 1);
    var run = BusyTerminalRun{ .h = &h, .screen = &screen, .input = &input, .approval = &approval, .tty = .{ .file = h.file, .budget = 0 } };
    defer h.shell.test_tty = null;
    const notice = try transcript_store.appendPinnedSemanticNoticeForTest(&h.shell, alloc, .{ .topic = "t", .tone = .information, .body = "a\nb\nc" });
    for ([_]usize{ 0, 55, 0, 0, 102, 0 }, 0..) |letters, i| {
        try run.row(letters);
        if (i % 2 == 1) try run.frame();
    }
    for (0..3) |_| try run.frame();

    try run.cutFrame(&.{0}, 90, false);
    try run.clearFooter();
    try run.cutFrame(&.{109}, 600, true);
    try run.cutFrame(&.{ 32, 0 }, 0, false);
    try run.cutFrame(&.{34}, 896, false);
    try run.row(0);
    try run.row(0);
    try run.frame();
    try run.row(31);
    try run.frame();
    try run.cutFrame(&.{92}, 629, true);
    run.busy = 7;
    try run.cutFrame(&.{ 0, 0 }, 469, true);
    try run.clearFooter();
    try run.cutFrame(&.{ 106, 73, 78 }, 247, false);
    try run.growFooter(40);
    const anchor = switch (h.shell.transcript_commit_state) {
        .stable => |value| value,
        else => return error.TestExpectedStableAnchor,
    };
    try std.testing.expect(anchor.history_catchup_pending);
    try std.testing.expect(anchor.history_visual_offset < anchor.visual_offset);
    const owed_behind_view = anchor.visual_offset - anchor.history_visual_offset;
    try run.growFooter(40);

    switch (check) {
        .receipt => {
            const receipt = switch (h.shell.transcript_commit_state) {
                .recovering => |value| value,
                else => return error.TestExpectedRecoveryReceipt,
            };
            errdefer std.debug.print("receipt: accepted {d} history {d} remaining rows {d} progress rows {d} catchup {} behind {} tracks {}\n", .{ receipt.accepted_visual_offset, receipt.accepted_history_visual_offset, receipt.remaining_semantic_rows, receipt.remaining_semantic_progress_rows, receipt.history_catchup_pending, receipt.history_behind_live_view, receipt.tracks_semantic_progress });
            // The terminal took 7 bytes of the replay, so no owed row is
            // written: the recovery still owes them behind the view, and
            // none of them counts as a row the view moved past on screen.
            try std.testing.expectEqual(anchor.history_visual_offset, receipt.accepted_history_visual_offset);
            try std.testing.expectEqual(anchor.visual_offset, receipt.accepted_visual_offset);
            try std.testing.expect(receipt.remaining_semantic_rows > owed_behind_view);
            try std.testing.expectEqual(@as(u32, 0), receipt.remaining_semantic_progress_rows);
            try std.testing.expect(receipt.history_behind_live_view);
            try std.testing.expect(!receipt.tracks_semantic_progress);
        },
        .scrollback => {
            run.busy = null;
            try run.clearFooter();
            try transcript_store.replacePinnedSemanticNoticeForTest(&h.shell, alloc, notice, .{ .topic = "t", .tone = .information, .body = "a\nb\nc" });
            try run.frame();
            for ([_][]const u8{ "live A\n", "live B\n", "live C\n" }) |live| {
                _ = try h.shell.appendRawTranscriptEntryClassified(alloc, live, .unknown_raw);
                try run.frame();
            }
            var frames: usize = 0;
            while (!try fillWritten(&h) or h.shell.hasOwedBytes()) : (frames += 1) {
                if (frames >= 60) return error.TestOwedRowsNeverWritten;
                try h.shell.drainOwedBytes(&h.metrics);
                try run.frame();
            }
            try capturePhysicalFrameInto(&h, &screen);
            try expectFillScrollbackIsStore(&h, &screen, &.{});
        },
    }
}

test "a taller footer that replays rows owed behind the view, cut on a busy terminal, keeps them owed behind the view" {
    try expectFooterReplayBehindViewKeepsRows(.receipt);
}

test "a taller footer that replays rows owed behind the view, cut on a busy terminal, then live rows, keeps every row once" {
    try expectFooterReplayBehindViewKeepsRows(.scrollback);
}

/// How a chain ends after its steps, on an idle terminal: with live rows
/// only, or with live rows and then a taller footer.
const ResetChainEnd = enum { live_rows, live_rows_then_taller_footer };

/// Lands the live rows on an idle terminal, as the chains in this file end,
/// then frames until every row is written, and checks that scrollback and
/// the screen hold every row of the store once, in order. With
/// `.live_rows_then_taller_footer`, a two-row draft then makes the footer
/// taller, which asks for rows the history still owes.
fn settleResetChain(run: *BusyTerminalRun, notice: u32, end: ResetChainEnd) !void {
    const h = run.h;
    run.busy = null;
    try run.clearFooter();
    try transcript_store.replacePinnedSemanticNoticeForTest(&h.shell, h.alloc, notice, .{ .topic = "t", .tone = .information, .body = "a\nb\nc" });
    try run.frame();
    for ([_][]const u8{ "live A\n", "live B\n", "live C\n" }) |live| {
        _ = try h.shell.appendRawTranscriptEntryClassified(h.alloc, live, .unknown_raw);
        try run.frame();
    }
    // The states a failed chain prints: a history that was never written,
    // and the state after the taller footer.
    const Seen = struct { diag: transcript_runtime.TranscriptCommitDiagnostic, catchup: bool };
    var stalled: ?Seen = null;
    errdefer if (stalled) |seen| std.debug.print("never written: state {t} view {d} history {d} catch-up {}\n", .{ seen.diag.state, seen.diag.visual_offset, seen.diag.history_visual_offset, seen.catchup });
    var after_footer: ?Seen = null;
    errdefer if (after_footer) |seen| std.debug.print("after the taller footer: state {t} view {d} history {d} catch-up {}\n", .{ seen.diag.state, seen.diag.visual_offset, seen.diag.history_visual_offset, seen.catchup });
    var frames: usize = 0;
    while (!try fillWritten(h) or h.shell.hasOwedBytes()) : (frames += 1) {
        if (frames >= 60) {
            stalled = .{ .diag = h.shell.transcriptCommitDiagnostic(), .catchup = h.shell.historyCatchupPending() };
            // A taller footer then asks for the rows the history owes; the
            // scrollback check below says whether they are written twice.
            if (end == .live_rows_then_taller_footer) break;
            return error.TestOwedRowsNeverWritten;
        }
        try h.shell.drainOwedBytes(&h.metrics);
        try run.frame();
    }
    if (end == .live_rows_then_taller_footer) {
        try run.growFooter(2 * @as(usize, h.shell.layout.cols));
        for (0..8) |_| try run.frame();
        after_footer = .{ .diag = h.shell.transcriptCommitDiagnostic(), .catchup = h.shell.historyCatchupPending() };
    }
    try capturePhysicalFrameInto(h, run.screen);
    try expectFillScrollbackIsStore(h, run.screen, &.{});
}

/// A run's terminal, screen, input and notice, as the reset chains start
/// them: a pinned three-row notice, then six rows on a 40x12 terminal.
const ResetChain = struct {
    h: Harness,
    screen: FillScrollback,
    input: InputRuntime = .{},
    approval: approval_prompt.ApprovalPrompt = .{},

    fn deinit(self: *ResetChain) void {
        self.approval.deinit(self.h.alloc);
        self.input.deinit(self.h.alloc);
        self.screen.deinit();
        self.h.deinit();
    }

    fn start(self: *ResetChain, letters: [6]usize) !struct { BusyTerminalRun, u32 } {
        try self.h.shell.initViewport(&self.h.metrics, 1);
        var run = BusyTerminalRun{ .h = &self.h, .screen = &self.screen, .input = &self.input, .approval = &self.approval, .tty = .{ .file = self.h.file, .budget = 0 } };
        const notice = try transcript_store.appendPinnedSemanticNoticeForTest(&self.h.shell, self.h.alloc, .{ .topic = "t", .tone = .information, .body = "a\nb\nc" });
        for (letters, 0..) |n, i| {
            try run.row(n);
            if (i % 2 == 1) try run.frame();
        }
        for (0..3) |_| try run.frame();
        return .{ run, notice };
    }
};

/// Footer clears during a recovery on a terminal that takes 1 byte a write:
/// the composer floats over an empty bottom row, so fx resets the terminal,
/// and the reset frames get no byte until the terminal is idle.
fn expectFooterCloseResetsOnBusyTerminalKeepRows(end: ResetChainEnd) !void {
    var chain = ResetChain{ .h = try Harness.init(std.testing.allocator, 40, 12, 4), .screen = try FillScrollback.init(40, 12) };
    defer chain.deinit();
    var run, const notice = try chain.start(.{ 0, 96, 0, 0, 39, 0 });
    defer chain.h.shell.test_tty = null;
    try run.clearFooter();
    run.busy = 1;
    try run.clearFooter();
    try run.cutFrame(&.{ 93, 46 }, 696, true);
    try run.growFooter(80);
    try run.clearFooter();
    try run.clearFooter();
    try run.clearFooter();
    for (0..3) |_| try run.row(0);
    try run.frame();
    run.busy = 7;
    for (0..4) |_| try run.row(0);
    try run.frame();
    try settleResetChain(&run, notice, end);
}

test "footer-close resets during a recovery on a busy terminal, then live rows, keep every row once and write the history" {
    try expectFooterCloseResetsOnBusyTerminalKeepRows(.live_rows);
}

test "footer-close resets during a recovery on a busy terminal, then live rows and a taller footer, keep every row once" {
    try expectFooterCloseResetsOnBusyTerminalKeepRows(.live_rows_then_taller_footer);
}

test "a footer-close reset after a resize and cuts on a busy terminal, then live rows, keeps every row once and writes the history" {
    // A resize resets the terminal, rows owed after cuts at 0 bytes land,
    // and a footer clear on a terminal that takes 7 bytes a write resets it
    // again, with no byte taken until the terminal is idle.
    var chain = ResetChain{ .h = try Harness.init(std.testing.allocator, 40, 12, 4), .screen = try FillScrollback.init(40, 12) };
    defer chain.deinit();
    var run, const notice = try chain.start(.{ 0, 82, 0, 0, 103, 0 });
    defer chain.h.shell.test_tty = null;
    try run.growFooter(40);
    run.busy = 7;
    try run.cutFrame(&.{ 75, 41, 0 }, 684, true);
    try run.row(35);
    try run.frame();
    try run.row(0);
    try run.row(0);
    try run.frame();
    try chain.screen.grid.resize(34, 11);
    try chain.h.vt.resize(34, 11);
    try resize_runtime.applyResizeWithLayoutResolved(&chain.h.shell, &chain.h.metrics, layoutFor(34, 11, 4), true, null);
    run.busy = null;
    try run.frame();
    run.busy = 7;
    try run.row(81);
    try run.frame();
    try run.cutFrame(&.{63}, 0, false);
    try run.cutFrame(&.{ 0, 72, 97 }, 0, false);
    for (0..4) |_| try run.row(0);
    try run.frame();
    for (0..2) |_| try run.row(0);
    try run.frame();
    try run.clearFooter();
    try run.row(77);
    try run.frame();
    try run.growFooter(34);
    try settleResetChain(&run, notice, .live_rows);
}

/// How much of one try of a reset frame the terminal takes: no byte, so fx
/// tries the reset again; 7 bytes, so fx owes it the rest of the frame; or
/// the whole frame.
const ResetTry = enum { none, part, whole };

/// Lands rows, then resets the terminal through the tries in `tries`, then
/// lets the terminal take every byte fx owes it. The reset clears the
/// terminal and writes the whole flow, so after it scrollback holds every
/// row above the view and the history is at the view, however many tries it
/// took. A taller footer then asks for no row twice.
fn expectResetLeavesHistoryAtView(tries: []const ResetTry) !void {
    var chain = ResetChain{ .h = try Harness.init(std.testing.allocator, 40, 12, 4), .screen = try FillScrollback.init(40, 12) };
    defer chain.deinit();
    var run, const notice = try chain.start(.{ 0, 30, 0, 0, 30, 0 });
    defer chain.h.shell.test_tty = null;
    for (0..12) |_| try run.row(0);
    // Finalize the test-only pinned notice from `chain.start` (matching
    // `settleResetChain`) so this test exercises a reset whose rows above the
    // view are final rather than held by an unfinalized mutation pin.
    try transcript_store.replacePinnedSemanticNoticeForTest(&chain.h.shell, chain.h.alloc, notice, .{ .topic = "t", .tone = .information, .body = "a\nb\nc" });
    try run.frame();
    try chain.h.shell.requestTerminalReset(&chain.h.metrics);
    for (tries, 0..) |take, index| {
        errdefer std.debug.print("reset try {d} of {d}, the terminal takes {t}\n", .{ index + 1, tries.len, take });
        run.busy = switch (take) {
            .none => 0,
            .part => 7,
            .whole => null,
        };
        try run.frame();
        if (take == .none) try std.testing.expect(chain.h.shell.terminal_reset_pending);
    }
    run.busy = null;
    chain.h.shell.test_tty = null;
    try chain.h.shell.drainOwedBytes(&chain.h.metrics);
    try std.testing.expect(!chain.h.shell.hasOwedBytes());
    try std.testing.expect(!chain.h.shell.terminal_reset_pending);
    const d = chain.h.shell.transcriptCommitDiagnostic();
    errdefer std.debug.print("after the reset: state {t} view {d} history {d} catch-up {}\n", .{ d.state, d.visual_offset, d.history_visual_offset, chain.h.shell.historyCatchupPending() });
    try std.testing.expectEqual(.stable, d.state);
    try std.testing.expect(d.visual_offset > 0);
    try std.testing.expectEqual(d.visual_offset, d.history_visual_offset);
    try capturePhysicalFrameInto(&chain.h, &chain.screen);
    try expectFillScrollbackIsStore(&chain.h, &chain.screen, &.{});
    try run.growFooter(2 * @as(usize, chain.h.shell.layout.cols));
    for (0..4) |_| try run.frame();
    try capturePhysicalFrameInto(&chain.h, &chain.screen);
    try expectFillScrollbackIsStore(&chain.h, &chain.screen, &.{});
}

test "a reset that the terminal takes no byte of, then takes whole, leaves the history at the view" {
    try expectResetLeavesHistoryAtView(&.{ .none, .whole });
}

test "a reset that the terminal takes part of leaves the history at the view once its tail goes out" {
    try expectResetLeavesHistoryAtView(&.{.part});
}

test "a reset that the terminal takes no byte of, then part of, leaves the history at the view once its tail goes out" {
    try expectResetLeavesHistoryAtView(&.{ .none, .part });
}

const chain_resize_sizes = [_][2]u16{ .{ 30, 12 }, .{ 40, 12 }, .{ 50, 12 }, .{ 40, 10 }, .{ 40, 14 }, .{ 34, 11 }, .{ 46, 13 } };
/// Short screens, where an append's rows scroll into history before a paint
/// can draw them again.
const small_chain_resize_sizes = [_][2]u16{ .{ 40, 5 }, .{ 40, 6 }, .{ 30, 7 }, .{ 50, 8 }, .{ 40, 9 }, .{ 25, 6 }, .{ 60, 5 }, .{ 40, 12 }, .{ 20, 10 }, .{ 33, 11 } };

/// One step of a random chain. `depth` does nothing; it stays so that a
/// seed keeps the chain it names.
const ChainOp = enum { rows, long_row, cut, cut_zero, cut_cleanup_refused, resize, rewrite, footer_grow, footer_clear, busy, idle, depth };

/// A 40x12 terminal with a pinned three-row notice and six rows, then, with
/// `with_output`, eight lines of command output shown in full: the start of
/// every chain. The caller owns `h`, `screen`, `input` and `approval`.
const Chain = struct {
    h: *Harness,
    screen: *FillScrollback,
    input: *InputRuntime,
    approval: *approval_prompt.ApprovalPrompt,
    tty: transcript_io.TestTty,
    busy: ?usize = null,
    next_row: usize = 0,
    with_output: bool,
    notice: u32 = 0,
    pinned: bool = true,
    cols: u16 = 40,
    /// The sizes a `resize` step picks from.
    resize_sizes: []const [2]u16 = &chain_resize_sizes,

    fn start(self: *Chain, rnd: std.Random) !void {
        const h = self.h;
        try h.shell.initViewport(&h.metrics, 1);
        self.notice = try transcript_store.appendPinnedSemanticNoticeForTest(&h.shell, h.alloc, .{ .topic = "t", .tone = .information, .body = "a\nb\nc" });
        for (0..6) |i| {
            try self.row(rnd, i % 3 == 1);
            if (i % 2 == 1) try self.frame();
        }
        if (self.with_output) {
            const styles = commandOutputStyles();
            for (0..8) |i| {
                var line_buf: [32]u8 = undefined;
                try h.shell.writeCommandOutputChunk(h.alloc, &h.metrics, styles, if (i % 3 == 2) .stderr else .stdout, try std.mem.print(&line_buf, "out line {d}\n", .{i}), true);
            }
            try h.shell.flushCommandOutputSummary(h.alloc, &h.metrics, styles, true);
            _ = h.shell.setTranscriptPresentationDepth(.full);
            try self.row(rnd, false);
        }
        for (0..3) |_| try self.frame();
    }

    fn frame(self: *Chain) !void {
        if (self.busy) |budget| {
            self.tty.budget = budget;
            self.h.shell.test_tty = &self.tty;
            try self.h.shell.drainOwedBytes(&self.h.metrics);
            self.tty.budget = budget;
        } else self.h.shell.test_tty = null;
        try fillFrame(self.h, self.screen, self.input, self.approval);
    }

    /// `row N`, and with `long` and no command output, a long tail.
    fn row(self: *Chain, rnd: std.Random, long: bool) !void {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("row {d}", .{self.next_row});
        self.next_row += 1;
        if (long and !self.with_output) {
            try w.writeByte(' ');
            const n = rnd.intRangeAtMost(usize, 30, 110);
            for (0..n) |i| try w.writeByte(@as(u8, 'a') + @as(u8, @intCast(i % 26)));
        }
        try w.writeByte('\n');
        _ = try self.h.shell.appendRawTranscriptEntryClassified(self.h.alloc, w.buffered(), .unknown_raw);
    }

    /// Resizes the terminal, which does not reflow, and sends the redraw
    /// whole: a cut on a resize's redraw ends fx by design.
    fn resize(self: *Chain, cols: u16, rows: u16) !void {
        self.cols = cols;
        try self.screen.grid.resize(cols, rows);
        try self.h.vt.resize(cols, rows);
        try resize_runtime.applyResizeWithLayoutResolved(&self.h.shell, &self.h.metrics, layoutFor(cols, rows, 4), true, null);
        const was = self.busy;
        self.busy = null;
        try self.frame();
        self.busy = was;
    }

    fn step(self: *Chain, rnd: std.Random, op: ChainOp) !void {
        const h = self.h;
        switch (op) {
            .rows => {
                for (0..rnd.intRangeAtMost(usize, 1, 4)) |_| try self.row(rnd, false);
                try self.frame();
            },
            .long_row => {
                try self.row(rnd, true);
                try self.frame();
            },
            .cut, .cut_zero, .cut_cleanup_refused => {
                // A cut reset frame ends fx by design: a pending reset goes
                // out whole first. A busy terminal takes it over many frames.
                var waited: usize = 0;
                while (h.shell.terminal_reset_pending or h.shell.terminal_dimensions_invalid) : (waited += 1) {
                    if (waited == 4096) return error.TestResetNeverWent;
                    try self.frame();
                }
                for (0..rnd.intRangeAtMost(usize, 1, 3)) |_| try self.row(rnd, rnd.boolean());
                var cut = PartialFrameSink{
                    .file = h.file,
                    .accept = if (op == .cut_zero) 0 else rnd.intRangeAtMost(usize, 0, 900),
                    .shell = &h.shell,
                    .block_cleanup = op == .cut_cleanup_refused,
                };
                h.shell.test_frame_sink = cut.sink();
                defer h.shell.test_frame_sink = null;
                try self.frame();
            },
            .resize => {
                const size = self.resize_sizes[rnd.uintLessThan(usize, self.resize_sizes.len)];
                try self.resize(size[0], size[1]);
            },
            // Rows in scrollback cannot change, so a rewrite comes only while
            // no row is above the screen.
            .rewrite => if (self.pinned and self.screen.rows.items.len == 0) {
                const bodies = [_][]const u8{ "a\nb\nc", "longer line one\nlonger line two", "x", "one\ntwo\nthree\nfour\nfive", "a very long notice line that wraps past forty columns for sure\nb" };
                try transcript_store.replacePinnedSemanticNoticeForTest(&h.shell, h.alloc, self.notice, .{ .topic = "t", .tone = .information, .body = bodies[rnd.uintLessThan(usize, bodies.len)] });
                self.pinned = false;
                try self.frame();
            },
            .footer_grow => {
                for (0..rnd.intRangeAtMost(usize, 1, 2) * @as(usize, self.cols)) |_| try self.input.insertionState().insertSlice(h.alloc, "k");
                try self.frame();
            },
            .footer_clear => {
                self.input.inputResetState().clearCurrent(h.alloc);
                try self.frame();
            },
            .busy => {
                const budgets = [_]usize{ 1, 7, 64, 3000 };
                self.busy = budgets[rnd.uintLessThan(usize, budgets.len)];
            },
            .idle => self.busy = null,
            .depth => {},
        }
    }

    /// An idle terminal, no draft, the notice back, three live rows, then
    /// frames until every row is written; then scrollback and the screen
    /// hold the store's rows once, in order, and every named row once.
    fn settleAndCheck(self: *Chain) !void {
        const h = self.h;
        const alloc = h.alloc;
        self.input.inputResetState().clearCurrent(alloc);
        self.busy = null;
        try self.frame();
        if (self.pinned) {
            try transcript_store.replacePinnedSemanticNoticeForTest(&h.shell, alloc, self.notice, .{ .topic = "t", .tone = .information, .body = "a\nb\nc" });
            self.pinned = false;
            try self.frame();
        }
        for ([_][]const u8{ "live A\n", "live B\n", "live C\n" }) |live| {
            _ = try h.shell.appendRawTranscriptEntryClassified(alloc, live, .unknown_raw);
            try self.frame();
        }
        var frames: usize = 0;
        while (!try fillWritten(h) or h.shell.hasOwedBytes()) : (frames += 1) {
            if (frames >= 60) return error.TestLiveRowsNeverWritten;
            try h.shell.drainOwedBytes(&h.metrics);
            try self.frame();
        }
        try capturePhysicalFrameInto(h, self.screen);
        if (!self.with_output) return expectFillScrollbackIsStore(h, self.screen, &.{});
        // The store's raw rows are not what the full transcript shows, so the
        // check reads the shown rows: every named row once, in order, and as
        // many rows in all as the flow has. A resize's replay writes every
        // row again at the new width, so the counts agree.
        var all = try self.screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
        defer freeFillRows(alloc, &all);
        var shown = all.items.len;
        while (shown > 0 and std.mem.trim(u8, all.items[shown - 1], " ").len == 0) shown -= 1;
        try std.testing.expectEqual(@as(usize, h.shell.transcriptCommitDiagnostic().total_visual_rows), shown);
        var next: usize = 0;
        const names = self.next_row + 8 + 3;
        for (all.items[0..shown]) |r| {
            const text = std.mem.trim(u8, r, " ");
            const is_name = std.mem.startsWith(u8, text, "row ") or std.mem.startsWith(u8, text, "out line ") or std.mem.startsWith(u8, text, "live ");
            if (!is_name) continue;
            var name_buf: [32]u8 = undefined;
            const want = if (next >= names)
                "<no more named rows>"
            else if (next < 6)
                try std.mem.print(&name_buf, "row {d}", .{next})
            else if (next < 6 + 8)
                try std.mem.print(&name_buf, "out line {d}", .{next - 6})
            else if (next < self.next_row + 8)
                try std.mem.print(&name_buf, "row {d}", .{next - 8})
            else
                (&[_][]const u8{ "live A", "live B", "live C" })[next - self.next_row - 8];
            errdefer std.debug.print("named row {d}: shown [{s}], due [{s}]\n", .{ next, text, want });
            try std.testing.expectEqualStrings(want, text);
            next += 1;
        }
        try std.testing.expectEqual(names, next);
    }
};

/// Runs the chain `seed` names: its start, `steps` random steps, then its
/// settle and check. Returns how many of its reset replays ended on the
/// transcript area's last row with a line feed of their own.
fn expectChainKeepsEveryRowOnce(seed: u64, steps: usize, with_output: bool) !usize {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var chain = Chain{ .h = &h, .screen = &screen, .input = &input, .approval = &approval, .tty = .{ .file = h.file, .budget = 0 }, .with_output = with_output };
    defer h.shell.test_tty = null;
    errdefer std.debug.print("chain seed {d} output {}\n", .{ seed, with_output });
    try chain.start(rnd);
    for (0..steps) |index| {
        const op = rnd.enumValue(ChainOp);
        errdefer std.debug.print("step {d} op {t}\n", .{ index, op });
        try chain.step(rnd, op);
    }
    try chain.settleAndCheck();
    return h.shell.test_replays_ending_on_area_bottom;
}

test "a resize that replays command output shown in full with its last row on the area's last row writes no row twice" {
    // At 30x12 the full transcript's area is rows 1 to 10, the view's last
    // row lands on row 10, and the flow ends with a line feed. A replay that
    // moves down from the cursor, which stays on row 10, scrolls one row more
    // than the frame counts above the screen, and the next rows then write
    // that row again.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var prng = std.Random.DefaultPrng.init(0);
    var chain = Chain{ .h = &h, .screen = &screen, .input = &input, .approval = &approval, .tty = .{ .file = h.file, .budget = 0 }, .with_output = true };
    try chain.start(prng.random());
    for (0..2) |_| try chain.row(prng.random(), false);
    try chain.frame();
    try chain.resize(30, 12);
    try std.testing.expectEqual(@as(usize, 1), h.shell.test_replays_ending_on_area_bottom);
    try std.testing.expectEqual(screen.rows.items.len, h.shell.transcriptCommitDiagnostic().history_visual_offset);
    for (0..4) |_| try chain.row(prng.random(), false);
    try chain.frame();
    try chain.settleAndCheck();
}

test "random chains over command output shown in full keep every row once across their resize replays" {
    // 65 of these seeds, 10000 and 10012 among them, doubled a row after a
    // resize replay that ended on the area's last row: 10000 at a
    // step, 10012 only once its chain settled. The 200 chains reach that
    // replay 215 times; the floor keeps the case from silently going away.
    var replays: usize = 0;
    for (0..200) |index| replays += try expectChainKeepsEveryRowOnce(10_000 + index, 16, true);
    errdefer std.debug.print("replays ending on the area's last row: {d}\n", .{replays});
    try std.testing.expect(replays >= 20);
}

/// A chain that starts on a `cols` x `rows` terminal: its first frame comes
/// when the flow is already taller than the transcript area. Then, with
/// `grow`, the draft grows, three rows land one frame each, and the chain
/// settles.
fn expectSmallStartKeepsEveryRowOnce(cols: u16, rows: u16, with_output: bool, grow: bool) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, cols, rows, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(cols, rows);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var prng = std.Random.DefaultPrng.init(0);
    var chain = Chain{ .h = &h, .screen = &screen, .input = &input, .approval = &approval, .tty = .{ .file = h.file, .budget = 0 }, .with_output = with_output, .cols = cols };
    try chain.start(prng.random());
    // The rows fx counts above the screen are the rows the terminal holds
    // there: the first frame wrote none above its view.
    try std.testing.expectEqual(@as(usize, h.shell.transcriptCommitDiagnostic().history_visual_offset), screen.rows.items.len);
    if (grow) try chain.step(prng.random(), .footer_grow);
    for (0..3) |_| {
        try chain.row(prng.random(), false);
        try chain.frame();
    }
    try chain.settleAndCheck();
}

test "a first frame on a 60x5 terminal with command output shown in full keeps every row once after the draft grows" {
    // The flow is taller than the transcript area at the first frame, whose
    // view starts below its top. That frame writes no row above the view, so
    // it must not count them as in scrollback, or five rows are never written.
    try expectSmallStartKeepsEveryRowOnce(60, 5, true, true);
}

test "a first frame on a 60x5 terminal with plain rows writes every row above its view later" {
    try expectSmallStartKeepsEveryRowOnce(60, 5, false, false);
}

test "a first frame on a 40x9 terminal with command output shown in full keeps every row once" {
    try expectSmallStartKeepsEveryRowOnce(40, 9, true, true);
}

test "a reset before the first stable commit owes the rows above the view, and later frames write each row once" {
    // A theme change or a job-control resume at startup resets the terminal
    // before any frame wrote a row. Nothing of the flow is on the terminal,
    // so the reset frame paints the live view and owes the rows above it,
    // as a first frame does, and later frames write them.
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 9, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 9);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var prng = std.Random.DefaultPrng.init(0);
    var chain = Chain{ .h = &h, .screen = &screen, .input = &input, .approval = &approval, .tty = .{ .file = h.file, .budget = 0 }, .with_output = false };
    try h.shell.initViewport(&h.metrics, 1);
    chain.notice = try transcript_store.appendPinnedSemanticNoticeForTest(&h.shell, alloc, .{ .topic = "t", .tone = .information, .body = "a\nb\nc" });
    for (0..12) |_| try chain.row(prng.random(), false);
    try h.shell.requestTerminalReset(&h.metrics);
    try chain.frame();
    try std.testing.expect(h.shell.historyCatchupPending());
    try std.testing.expectEqual(@as(usize, h.shell.transcriptCommitDiagnostic().history_visual_offset), screen.rows.items.len);
    try chain.settleAndCheck();
}

/// A chain at 40x12 with command output shown in full, resized to `size`,
/// then `rows` rows that land in one frame, then its settle and check.
fn expectRowsInOneFrameAfterResizeLandOnce(size: [2]u16, rows: usize) !void {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var prng = std.Random.DefaultPrng.init(0);
    var chain = Chain{ .h = &h, .screen = &screen, .input = &input, .approval = &approval, .tty = .{ .file = h.file, .budget = 0 }, .with_output = true };
    try chain.start(prng.random());
    try chain.resize(size[0], size[1]);
    for (0..rows) |_| try chain.row(prng.random(), false);
    try chain.frame();
    try chain.settleAndCheck();
}

test "rows that land in one frame after a resize to 60x5 keep their blank rows and land once" {
    // The view's last row is the area's last and ends with a line feed, so
    // the cursor stays at the end of its text and still owes that line end.
    // An append that starts after it is one line feed short: every row it
    // writes lands a row high, and on a 3-row area they scroll into history.
    try expectRowsInOneFrameAfterResizeLandOnce(.{ 60, 5 }, 3);
}

test "four rows that land in one frame after a resize to 40x9 land once" {
    try expectRowsInOneFrameAfterResizeLandOnce(.{ 40, 9 }, 4);
}

/// The chain `seed` names with the short screens in its resize list: its
/// start, 24 random steps, a resize, then its settle and check.
fn expectSmallScreenChainKeepsEveryRowOnce(seed: u64, with_output: bool) !void {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var chain = Chain{ .h = &h, .screen = &screen, .input = &input, .approval = &approval, .tty = .{ .file = h.file, .budget = 0 }, .with_output = with_output, .resize_sizes = &small_chain_resize_sizes };
    defer h.shell.test_tty = null;
    errdefer std.debug.print("small-screen chain seed {d} output {}\n", .{ seed, with_output });
    try chain.start(rnd);
    for (0..24) |_| try chain.step(rnd, rnd.enumValue(ChainOp));
    try chain.step(rnd, .resize);
    try chain.settleAndCheck();
}

test "the plain small-screen chain that lost a folded row keeps every row once" {
    // Seed 20207: a footer closed with a reset while the terminal was busy;
    // the next frame refused its append on the reset's own pending reanchor
    // while its plan counted the new rows as written, so a folded row
    // scrolled into scrollback as blank rows.
    try expectSmallScreenChainKeepsEveryRowOnce(20207, false);
}

test "the small-screen chains that wrote a row twice keep every row once" {
    // Seeds 20076, 20105, 20125 and 20253 of 300 such chains once showed a
    // row twice.
    for ([_]u64{ 20076, 20105, 20125, 20253 }) |seed| try expectSmallScreenChainKeepsEveryRowOnce(seed, true);
}

/// What a short-screen chain reached: its frames that found their append
/// base at a line end the cursor still owed, and its first stable
/// commits that owed the rows above their view.
const ShortScreenReach = struct { owed_line_end_append_bases: usize, first_commits_owing_rows: usize };

/// The chain `seed` names, started on the short screen its seed picks from
/// `small_chain_resize_sizes`, with those sizes in its resize list: its
/// start, 24 random steps, a resize, then its settle and check.
fn expectShortStartChainKeepsEveryRowOnce(seed: u64, with_output: bool) !ShortScreenReach {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const size = small_chain_resize_sizes[seed % small_chain_resize_sizes.len];
    var h = try Harness.init(alloc, size[0], size[1], 4);
    defer h.deinit();
    var screen = try FillScrollback.init(size[0], size[1]);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var chain = Chain{ .h = &h, .screen = &screen, .input = &input, .approval = &approval, .tty = .{ .file = h.file, .budget = 0 }, .with_output = with_output, .cols = size[0], .resize_sizes = &small_chain_resize_sizes };
    defer h.shell.test_tty = null;
    errdefer std.debug.print("short-screen chain seed {d} output {} start {d}x{d}\n", .{ seed, with_output, size[0], size[1] });
    try chain.start(rnd);
    for (0..24) |_| try chain.step(rnd, rnd.enumValue(ChainOp));
    try chain.step(rnd, .resize);
    try chain.settleAndCheck();
    return .{
        .owed_line_end_append_bases = h.shell.test_append_bases_at_owed_line_end,
        .first_commits_owing_rows = h.shell.test_first_commits_owing_rows,
    };
}

test "random chains that start on short screens keep every row once" {
    // 5- to 12-row screens leave the transcript area 1 to 8 rows, where a
    // first frame starts below rows it cannot hold and an append often
    // starts from a line end the cursor still owes. The floors keep both
    // cases from silently going away: the 240 chains reach an append base at
    // an owed line end in 120 (every chain with command output) and a first
    // commit that owes rows in 188.
    var chains_with_owed_append: usize = 0;
    var chains_with_first_commit_owing: usize = 0;
    for ([_]bool{ false, true }) |with_output| for (0..120) |index| {
        const base: u64 = if (with_output) 20_000 else 30_000;
        const reach = try expectShortStartChainKeepsEveryRowOnce(base + index, with_output);
        if (reach.owed_line_end_append_bases > 0) chains_with_owed_append += 1;
        if (reach.first_commits_owing_rows > 0) chains_with_first_commit_owing += 1;
    };
    errdefer std.debug.print("chains with an append base at an owed line end: {d}, with a first commit owing rows: {d}\n", .{ chains_with_owed_append, chains_with_first_commit_owing });
    try std.testing.expect(chains_with_owed_append >= 60);
    try std.testing.expect(chains_with_first_commit_owing >= 90);
}

test "short-screen chains whose cut step landed on a pending reset frame keep every row once" {
    // A busy terminal had not taken these chains' reset redraw within the 6
    // frames the cut step waited, so the cut landed on the reset frame, which
    // ends fx by design (`TerminalRedrawCut`). The step now waits until no
    // reset is pending.
    for ([_]u64{ 30128, 30187, 30236 }) |seed| _ = try expectShortStartChainKeepsEveryRowOnce(seed, false);
}

fn captureVisibleGridLines(h: *Harness, alloc: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(alloc);
    var row: u16 = 1;
    while (row <= h.vt.rows) : (row += 1) {
        row_buf.clearRetainingCapacity();
        try h.vt.rowText(row, &row_buf);
        try out.appendSlice(alloc, std.mem.trimEnd(u8, row_buf.items, " "));
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

fn runLateCommandOutputGridScenario(
    cols: u16,
    rows: u16,
    emit_output: bool,
) ![]u8 {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, cols, rows, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    const cmd_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "earlier-bg-cmd" };
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = cmd_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"sh bg.sh\"}",
    } });
    _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{
        .id = cmd_id,
        .text = "● Running sh bg.sh",
    } });
    try h.renderTranscriptFrame();
    try h.flush();

    // First line committed into assistant_turn, second line live in assistant_tail.
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    try processor.push(alloc, "Committed intro line.\nLIVE_REPLY_VISIBLE while command runs and more ", &committed);
    if (committed.items.len > 0) {
        _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, committed.items);
        committed.clearRetainingCapacity();
    }
    try applyProvisionalTail(&h, &processor);
    try h.renderTranscriptFrame();
    try h.flush();

    const intro_row = try findRowContaining(&h, "Committed intro line.");
    const live_row = try findRowContaining(&h, "LIVE_REPLY_VISIBLE");
    try std.testing.expectEqual(intro_row + 1, live_row);
    try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "LIVE_REPLY_VISIBLE"));

    const styles: transcript_runtime.Styles = .{};
    if (emit_output) {
        // Earlier command emits three lines during the live reply pause, then flushes
        // summary and updates its own status with a nonzero process presentation.
        for ([_][]const u8{ "bg warn one\n", "bg warn two\n", "bg warn three\n" }) |line| {
            try h.shell.writeCommandOutputChunkForLifecycle(alloc, &h.metrics, styles, cmd_id, .stdout, line, true);
            try h.renderTranscriptFrame();
            try h.flush();
            try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "LIVE_REPLY_VISIBLE"));
            try std.testing.expectEqual(intro_row + 1, try findRowContaining(&h, "LIVE_REPLY_VISIBLE"));
        }
        try h.shell.flushCommandOutputSummaryForLifecycle(alloc, &h.metrics, styles, cmd_id, true);
        try h.renderTranscriptFrame();
        try h.flush();
        try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "LIVE_REPLY_VISIBLE"));
    }

    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = cmd_id,
        .outcome = .{ .kind = .completed, .summary = "Ran sh bg.sh" },
        .result_memory = .{ .command_process_presentation = .{ .exit_code = 0 } },
    } });
    try h.renderTranscriptFrame();
    try h.flush();
    try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "LIVE_REPLY_VISIBLE"));
    try std.testing.expectEqual(intro_row + 1, try findRowContaining(&h, "LIVE_REPLY_VISIBLE"));

    // Live reply finishes and hands off atomically to its own committed rows.
    try processor.push(alloc, "done.\n", &committed);
    try processor.flush(alloc, &committed);
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, committed.items);
    try std.testing.expectEqual(@as(usize, 0), h.shell.assistant_tail.items.len);
    try h.renderTranscriptFrame();
    try h.flush();

    try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "LIVE_REPLY_VISIBLE"));
    try std.testing.expectEqual(intro_row + 1, try findRowContaining(&h, "LIVE_REPLY_VISIBLE"));
    _ = try findRowContaining(&h, "done.");

    return captureVisibleGridLines(&h, alloc);
}

test "earlier command output keeps live reply visible on every frame and matches silent completion at 80x24 and 155x79" {
    const alloc = std.testing.allocator;
    for ([_][2]u16{ .{ 80, 24 }, .{ 155, 79 } }) |size| {
        const with_output = try runLateCommandOutputGridScenario(size[0], size[1], true);
        defer alloc.free(with_output);
        const silent = try runLateCommandOutputGridScenario(size[0], size[1], false);
        defer alloc.free(silent);
        try std.testing.expectEqualStrings(silent, with_output);
    }
}

test "cancel after late command output freezes partial live reply once and ignores stale turn finish" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);

    // Finalize turn 1 so a stale turn_finished(1) can be replayed during turn 2.
    _ = try h.shell.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 1, .outcome = .completed } });

    const cmd_id = types.ToolLifecycleId{ .turn_id = 2, .call_id = "bg-before-cancel" };
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = cmd_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"sh bg.sh\"}",
    } });
    _ = try h.shell.applyToolLifecycle(alloc, .{ .progress = .{
        .id = cmd_id,
        .text = "● Running sh bg.sh",
    } });

    h.shell.markAssistantAttemptStart();
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    try processor.push(alloc, "Committed before cancel.\nPARTIAL_LIVE_CANCEL still streaming now ", &committed);
    if (committed.items.len > 0) {
        _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, committed.items);
        committed.clearRetainingCapacity();
    }
    try applyProvisionalTail(&h, &processor);
    try h.renderTranscriptFrame();
    try h.flush();
    const intro_row = try findRowContaining(&h, "Committed before cancel.");

    // Late command output and a stale turn_finished from turn 1 keep turn 2's live reply.
    try h.shell.writeCommandOutputChunkForLifecycle(alloc, &h.metrics, .{}, cmd_id, .stdout, "late-1\nlate-2\nlate-3\n", true);
    _ = try h.shell.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 1, .outcome = .interrupted } });
    try h.renderTranscriptFrame();
    try h.flush();
    try std.testing.expectEqual(@as(usize, 1), h.shell.assistant_tail.items.len);
    try std.testing.expectEqual(intro_row + 1, try findRowContaining(&h, "PARTIAL_LIVE_CANCEL"));

    // Deliberate cancellation freezes partial text once (continuing without a blank gap) and marks Cancelled.
    try h.shell.freezeAssistantTail(alloc, "cancel");
    try h.shell.writeTurnCancellation(alloc, &h.metrics, true, .none);
    try h.renderTranscriptFrame();
    try h.flush();
    try std.testing.expectEqual(@as(usize, 0), h.shell.assistant_tail.items.len);
    try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, "PARTIAL_LIVE_CANCEL"));
    try std.testing.expectEqual(intro_row + 1, try findRowContaining(&h, "PARTIAL_LIVE_CANCEL"));
    _ = try findRowContaining(&h, "Cancelled");

    // Attempt restart discards stale tail text from a failed attempt.
    h.shell.markAssistantAttemptStart();
    const retry_events = try alloc.alloc(assistant_presentation.Event, 1);
    retry_events[0] = .{ .text = try alloc.dupe(u8, "STALE_FAILED_ATTEMPT_TAIL") };
    const staged_id = h.shell.stageAssistantTailUpdate(alloc, .replace, &.{}, retry_events);
    h.shell.applyStagedAssistantTail(alloc, staged_id);
    try h.renderTranscriptFrame();
    try h.flush();
    _ = try findRowContaining(&h, "STALE_FAILED_ATTEMPT_TAIL");

    try std.testing.expect(try h.shell.discardAssistantAttempt(alloc));
    try std.testing.expectEqual(@as(usize, 0), h.shell.assistant_tail.items.len);
    try h.renderTranscriptFrame();
    try h.flush();
    try std.testing.expectEqual(@as(usize, 0), try countRowsContaining(&h, "STALE_FAILED_ATTEMPT_TAIL"));
}

test "agents menu empty search renders cleanly in 5 to 11 row terminals and after resizing into them" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "z");
    input.edit_state.cursor = input.edit_state.input.items.len;
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    const ctx: render_input.RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
        .agents_menu = .{ .search = "z" },
    };

    // Start directly at short heights (5..12 rows) and widths down to 20 cols.
    for ([_][2]u16{ .{ 60, 11 }, .{ 20, 5 }, .{ 40, 8 }, .{ 60, 12 } }) |size| {
        var h = try Harness.init(alloc, size[0], size[1], 4);
        defer h.deinit();
        try h.shell.initViewport(&h.metrics, 1);
        h.frame_redraw = true;
        try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
        try h.flush();
        try expectGridContains(&h, "Agents 0");
    }

    // Start roomy at 80x24 with the empty search open, then resize into 60x11 and 20x5.
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    try h.shell.initViewport(&h.metrics, 1);
    h.frame_redraw = true;
    try renderTestFooterWithContext(&h, &approval, &h.frame_redraw, ctx);
    try h.flush();
    try expectGridContains(&h, "Agents 0");

    try resizeLiveThenSettled(&h, &approval, ctx, 60, 11);
    try expectGridContains(&h, "Agents 0");
    try resizeLiveThenSettled(&h, &approval, ctx, 20, 5);
    try expectGridContains(&h, "Agents 0");
}

const FullTranscriptCloseAfterResizeCase = struct {
    launch_row: u16,
    target_cols: u16,
    target_rows: u16,
    settled: bool,
};

fn expectFullTranscriptCloseAfterResizeRestoresInlineView(
    case: FullTranscriptCloseAfterResizeCase,
) !void {
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 28, 4);
    defer h.deinit();

    // Seed pre-fx shell output above an inline launch row so the primary
    // screen mirrors a real shell session (UI-1.1).
    if (case.launch_row > 1) {
        var row: u16 = 1;
        while (row < case.launch_row) : (row += 1) {
            var line_buf: [64]u8 = undefined;
            const line = try std.mem.print(&line_buf, "\x1b[{d};1H$ shell line {d}", .{ row, row });
            try h.vt.feed(line);
            try h.shell.shadow_vt.?.feed(line);
        }
    }
    try h.shell.initViewport(&h.metrics, case.launch_row);
    try std.testing.expectEqual(case.launch_row, h.shell.owned_top_row);

    const sentinel = "CTRL_O_RESIZE_DEBOUNCE_SENTINEL";
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, sentinel ++ "\n", .unknown_raw);

    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var force_redraw = false;

    try renderTestFooter(&h, &input, &approval, &force_redraw);
    try h.flush();
    try std.testing.expectEqual(case.launch_row, h.shell.owned_top_row);
    try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, sentinel));
    try expectGridContains(&h, "┃");

    var terminal = shell_runtime.TerminalState{};
    try app_lifecycle.openFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
    try h.flush();
    try std.testing.expect(terminal.fullTranscriptScreenActive());
    try std.testing.expect(h.vt.saved_normal_screen != null);

    // Resize while the alternate screen owns rendering (first the unsettled
    // light pass inside the 100 ms debounce, and optionally the settled pass).
    const next_layout = layoutFor(case.target_cols, case.target_rows, 4);
    try h.vt.resize(case.target_cols, case.target_rows);
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, next_layout, false, null);
    if (case.settled) {
        try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, next_layout, true, null);
    }

    try app_lifecycle.closeFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
    try h.flush();
    try std.testing.expect(!terminal.fullTranscriptScreenActive());
    try std.testing.expect(!h.shell.fullTranscriptActive());
    try std.testing.expect(h.vt.saved_normal_screen == null);

    try renderTestFooter(&h, &input, &approval, &force_redraw);
    try h.flush();

    try std.testing.expectEqual(@as(usize, 1), try countRowsContaining(&h, sentinel));
    try expectGridContains(&h, "┃");
    try std.testing.expectEqual(@as(u16, 1), h.shell.owned_top_row);
    try std.testing.expect(!h.shell.terminal_reset_pending);
    try std.testing.expect(!h.shell.render_requests.pending_settled_width_reflow);
    try std.testing.expectEqual(@as(?transcript_runtime.ResizeObservation, null), h.shell.pending_resize_observation);
}

test "closing Ctrl+O during resize debounce shrink from inline launch row recovers without scroll plan error" {
    try expectFullTranscriptCloseAfterResizeRestoresInlineView(.{
        .launch_row = 15,
        .target_cols = 36,
        .target_rows = 11,
        .settled = false,
    });
}

test "closing Ctrl+O during resize debounce grow from inline launch row does not duplicate transcript" {
    try expectFullTranscriptCloseAfterResizeRestoresInlineView(.{
        .launch_row = 15,
        .target_cols = 100,
        .target_rows = 40,
        .settled = false,
    });
}

test "closing Ctrl+O after resize debounce settles and from launch row 1 restores inline view" {
    const cases = [_]FullTranscriptCloseAfterResizeCase{
        .{ .launch_row = 15, .target_cols = 36, .target_rows = 11, .settled = true },
        .{ .launch_row = 15, .target_cols = 100, .target_rows = 40, .settled = true },
        .{ .launch_row = 1, .target_cols = 36, .target_rows = 11, .settled = false },
        .{ .launch_row = 1, .target_cols = 100, .target_rows = 40, .settled = false },
        .{ .launch_row = 1, .target_cols = 36, .target_rows = 11, .settled = true },
    };
    for (cases) |case| {
        try expectFullTranscriptCloseAfterResizeRestoresInlineView(case);
    }
}

test "mutated streaming tail on screen bottom reaches scrollback whole instead of truncated" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(80, 24);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "prompt\n", .unknown_raw);
    try fillFrame(&h, &screen, &input, &approval);

    // Feed real streaming markdown ending mid-token inside `[L00004`, which
    // renders provisionally without `[` (`  L00004`) on the bottom row.
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    try processor.push(
        alloc,
        "[L00001] Line 00001 of a long streamed reply with steady text content and trailing tail.\n" ++
            "[L00002] Line 00002 of a long streamed reply with steady text content and trailing tail.\n" ++
            "[L00003] Line 00003 of a long streamed reply with steady text content and trailing tail.\n" ++
            "[L00004",
        &committed,
    );
    if (committed.items.len > 0) {
        _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, committed.items);
        committed.clearRetainingCapacity();
    }
    try applyProvisionalTail(&h, &processor);
    try fillFrame(&h, &screen, &input, &approval);
    const after_first = h.shell.transcriptCommitDiagnostic();
    errdefer std.debug.print(
        "after_first: visual={d} history={d} total={d} area={d}\n",
        .{ after_first.visual_offset, after_first.history_visual_offset, after_first.total_visual_rows, h.shell.committed_frame_layout.transcript_area.height() },
    );

    // Complete L00004 and add enough lines so the next viewport top equals the
    // previous total_visual_rows (`!history_beyond_screen`) while the tail row
    // mutated from `  L00004` to `  [L00004] ...`.
    var rest: std.ArrayList(u8) = .empty;
    defer rest.deinit(alloc);
    try rest.appendSlice(alloc, "] Line 00004 of a long streamed reply with steady text content and trailing tail.\n");
    for (0..9) |offset| {
        const i = 5 + offset;
        var buf: [128]u8 = undefined;
        try rest.appendSlice(alloc, try std.mem.print(
            &buf,
            "[L{d:0>5}] Line {d:0>5} of a long streamed reply with steady text content and trailing tail.\n",
            .{ i, i },
        ));
    }
    try rest.appendSlice(alloc, "[L00099] short tail");
    try processor.push(alloc, rest.items, &committed);
    if (committed.items.len > 0) {
        _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, committed.items);
        committed.clearRetainingCapacity();
    }
    try applyProvisionalTail(&h, &processor);
    try fillFrame(&h, &screen, &input, &approval);
    const after_second = h.shell.transcriptCommitDiagnostic();
    errdefer std.debug.print(
        "after_second: visual={d} history={d} total={d} append={d} scroll={d}\n",
        .{ after_second.visual_offset, after_second.history_visual_offset, after_second.total_visual_rows, h.last_frame.document_append_bytes, h.last_frame.committed_scroll_rows },
    );
    try std.testing.expectEqual(after_first.total_visual_rows, after_second.visual_offset);
    try h.shell.freezeAssistantTail(alloc, "done");
    try fillFrame(&h, &screen, &input, &approval);

    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 20) return error.TestFillNeverFinished;
        try fillFrame(&h, &screen, &input, &approval);
    }

    var rows = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
    defer freeFillRows(alloc, &rows);
    var found_complete = false;
    for (rows.items) |row| {
        if (std.mem.find(u8, row, "[L00004] Line 00004 of a long streamed reply") != null) {
            found_complete = true;
        }
        try std.testing.expect(!std.mem.eql(u8, std.mem.trim(u8, row, " "), "L00004"));
    }
    try std.testing.expect(found_complete);
}

test "partial streaming prefix on screen bottom reaches scrollback whole when screen proof fails" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 40, 12, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(40, 12);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "prompt\n", .unknown_raw);
    try fillFrame(&h, &screen, &input, &approval);

    // Fill the viewport and stop mid-line on the bottom row (`  partial`).
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        "row 01\nrow 02\nrow 03\nrow 04\nrow 05\nrow 06\nrow 07\nrow 08\npartial",
    );
    try fillFrame(&h, &screen, &input, &approval);

    // Simulate screen proof unavailability (e.g. shadow stale / feed budget /
    // pending input) while extending the partial line and advancing past the
    // viewport.
    h.shell.render_requests.pending_shadow_stale_from = 1;
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        " completed tail\nrow 10\nrow 11\nrow 12\nrow 13\nrow 14\nrow 15\nrow 16\nrow 17\nrow 18\nrow 19\nrow 20\n",
    );
    try fillFrame(&h, &screen, &input, &approval);
    try h.shell.freezeAssistantTail(alloc, "done");
    try fillFrame(&h, &screen, &input, &approval);

    var frames: usize = 0;
    while (!try fillWritten(&h)) : (frames += 1) {
        if (frames >= 20) return error.TestFillNeverFinished;
        try fillFrame(&h, &screen, &input, &approval);
    }

    var rows = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
    defer freeFillRows(alloc, &rows);
    var found_complete = false;
    for (rows.items) |row| {
        if (std.mem.find(u8, row, "partial completed tail") != null) {
            found_complete = true;
        }
        try std.testing.expect(!std.mem.eql(u8, std.mem.trim(u8, row, " "), "partial"));
    }
    try std.testing.expect(found_complete);
}

test "closing Ctrl+O after job-control resume while streaming writes every line in order to scrollback and view" {
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    const alloc = std.testing.allocator;
    const line_count: usize = 40;
    const sizes = [_][2]u16{ .{ 80, 24 }, .{ 100, 30 } };

    for (sizes) |size| {
        const cols = size[0];
        const rows_count = size[1];
        var h = try Harness.init(alloc, cols, rows_count, 4);
        defer h.deinit();
        var screen = try FillScrollback.init(cols, rows_count);
        defer screen.deinit();
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);

        // Seed shell output above fx and initial streamed line 1 before Ctrl+O.
        try screen.feed("SHELL_BEFORE_1\r\nSHELL_BEFORE_2\r\n");
        try h.shell.initViewport(&h.metrics, 3);
        _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "STREAM_LINE_01\n", .unknown_raw);
        try fillFrame(&h, &screen, &input, &approval);

        // Open Ctrl+O while only line 1 has been written to the primary screen.
        var terminal = shell_runtime.TerminalState{};
        try app_lifecycle.openFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
        try capturePhysicalFrameInto(&h, &screen);
        try std.testing.expect(terminal.fullTranscriptScreenActive());

        // Simulate Ctrl+Z (leave alt screen + shell output during suspend) then
        // fg (reanchor primary viewport below shell cursor + restore Ctrl+O).
        const suspended_owner = terminal.alternate_screen_owner;
        try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.full_transcript, suspended_owner);
        try h.shell.writeTerminalBytes(&h.metrics, "\x1b[?1049l");
        terminal.alternate_screen_owner = .none;
        h.shell.screenChanged();
        try capturePhysicalFrameInto(&h, &screen);
        try screen.feed("\r\nSHELL_DURING_SUSPEND\r\n");
        try h.shell.reanchorAfterJobControlResume(&h.metrics, rows_count);
        try h.shell.writeTerminalBytes(&h.metrics, "\x1b[?1049h\x1b[2J\x1b[H");
        terminal.alternate_screen_owner = .full_transcript;
        h.shell.screenChanged();
        try capturePhysicalFrameInto(&h, &screen);

        // Lines 2..40 finish streaming while the restored Ctrl+O stays open.
        for (2..line_count + 1) |i| {
            var line_buf: [32]u8 = undefined;
            const line = try std.mem.print(&line_buf, "STREAM_LINE_{d:0>2}\n", .{i});
            _ = try h.shell.appendRawTranscriptEntryClassified(alloc, line, .unknown_raw);
        }

        // Close Ctrl+O and pump inline frames until history catch-up finishes.
        try app_lifecycle.closeFullTranscript(alloc, &terminal, &h.shell, &h.metrics);
        try capturePhysicalFrameInto(&h, &screen);
        try fillFrame(&h, &screen, &input, &approval);
        var pump: usize = 0;
        while (!try fillWritten(&h)) : (pump += 1) {
            if (pump >= 16) return error.TestRowsNeverWritten;
            try fillFrame(&h, &screen, &input, &approval);
        }

        var all = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
        defer freeFillRows(alloc, &all);

        var shell_before_seen = false;
        var shell_during_idx: ?usize = null;
        for (all.items, 0..) |row, idx| {
            if (std.mem.find(u8, row, "SHELL_BEFORE_1") != null) shell_before_seen = true;
            if (std.mem.find(u8, row, "SHELL_DURING_SUSPEND") != null) shell_during_idx = idx;
        }
        try std.testing.expect(shell_before_seen);
        const after_suspend = shell_during_idx orelse return error.TestMissingShellDuringSuspend;

        // `STREAM_LINE_01` was already committed on the primary screen before
        // Ctrl+Z and stays readable above `SHELL_DURING_SUSPEND`, while
        // `STREAM_LINE_02..40` stream after resume and land below it so every
        // line appears once in order across scrollback and view (`RULES.md`
        // A4; pinned by "job-control suspend and resume in a short session
        // keeps rows readable without duplicating them").
        var found: usize = 0;
        for (all.items, 0..) |row, idx| {
            if (std.mem.find(u8, row, "STREAM_LINE_") == null) continue;
            var want_buf: [32]u8 = undefined;
            const want = try std.mem.print(&want_buf, "STREAM_LINE_{d:0>2}", .{found + 1});
            try std.testing.expectEqualStrings(want, row);
            if (found == 0) {
                try std.testing.expect(idx < after_suspend);
            } else {
                try std.testing.expect(idx > after_suspend);
            }
            found += 1;
        }
        try std.testing.expectEqual(line_count, found);
    }
}

test "reply finish: long reply append skips scrolled-off shadow feeds and keeps turn-end screen proof O(screen)" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "initial line\n", .unknown_raw);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (0..1200) |i| {
        try reply.print(alloc, "Line {d:04}: the quick brown fox jumps over the lazy dog for padding.\n", .{i});
    }
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, reply.items);

    const append_offset = try h.file.length(io_mod.getIo());
    const append_fed_before = vt_emulator.test_fed_bytes;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    const append_fed = vt_emulator.test_fed_bytes - append_fed_before;
    try h.flush();
    const append_bytes = try readEmittedSince(&h, append_offset);
    defer alloc.free(append_bytes);

    // Frame 1 defers the ~87 KiB burst to history catch-up and paints only the
    // visible screen without feeding scrolled-off reply bytes through the VT.
    if (append_fed >= 8 * 1024) {
        std.debug.print("append frame fed {d} bytes for a {d}-byte frame\n", .{ append_fed, append_bytes.len });
        return error.TestUnexpectedResult;
    }

    // Drain catch-up slices and verify each scrolled-off slice skips shadow
    // re-feeds via DocumentSkip (fed < 2 * emitted wire bytes).
    var catchup_frames: usize = 0;
    while (h.shell.transcriptCommitDiagnostic().state == .stable and
        h.shell.transcript_commit_state.stable.history_catchup_pending and
        catchup_frames < 16) : (catchup_frames += 1)
    {
        const slice_offset = try h.file.length(io_mod.getIo());
        const slice_fed_before = vt_emulator.test_fed_bytes;
        h.frame_redraw = true;
        try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
        const slice_fed = vt_emulator.test_fed_bytes - slice_fed_before;
        try h.flush();
        const slice_bytes = try readEmittedSince(&h, slice_offset);
        defer alloc.free(slice_bytes);
        if (slice_fed >= 2 * slice_bytes.len) {
            std.debug.print("catchup slice fed {d} bytes for a {d}-byte frame\n", .{ slice_fed, slice_bytes.len });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(!h.shell.transcript_commit_state.stable.history_catchup_pending);

    // Turn-end frame appends only the 1-line summary; screenProofWire and
    // projection resume must start at the viewport-top FlowBoundary instead of
    // feeding the ~90 KiB reply again.
    _ = try h.shell.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 500 });
    const summary_fed_before = vt_emulator.test_fed_bytes;
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    const summary_fed = vt_emulator.test_fed_bytes - summary_fed_before;
    try h.flush();
    if (summary_fed >= 16 * 1024) {
        std.debug.print("turn-end summary frame fed {d} bytes for a {d}-byte reply\n", .{ summary_fed, append_bytes.len });
        return error.TestUnexpectedResult;
    }
    try expectGridContains(&h, "Line 1199");
}

test "long reply burst: large append paints live viewport first and drains scrollback in bounded slices" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(80, 24);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    _ = try h.shell.appendRawTranscriptEntryClassified(alloc, "initial line\n", .unknown_raw);
    try fillFrame(&h, &screen, &input, &approval);

    const line_count: usize = 1200;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (0..line_count) |i| {
        try reply.print(alloc, "Line {d:04}: the quick brown fox jumps over the lazy dog for padding.\n", .{i});
    }
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, reply.items);

    const frame1_offset = try h.file.length(io_mod.getIo());
    try fillFrame(&h, &screen, &input, &approval);
    const frame1_bytes = try readEmittedSince(&h, frame1_offset);
    defer alloc.free(frame1_bytes);

    // Frame 1 must paint the live bottom viewport immediately without
    // blocking on the entire ~80 KiB scrollback write (RULES.md UI-3.5).
    try std.testing.expect(frame1_bytes.len < 8 * 1024);
    try expectGridContains(&h, "Line 1199");
    try std.testing.expect(h.shell.transcriptCommitDiagnostic().state == .stable);
    try std.testing.expect(h.shell.transcript_commit_state.stable.history_catchup_pending);

    // Final tail line arriving while catch-up is owed must paint immediately
    // without waiting behind a scrollback slice (live_update_yield).
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "RENDER_END_MARK\n");
    const tail_frame_offset = try h.file.length(io_mod.getIo());
    const history_before_tail = h.shell.transcript_commit_state.stable.history_visual_offset;
    try fillFrame(&h, &screen, &input, &approval);
    const tail_frame_bytes = try readEmittedSince(&h, tail_frame_offset);
    defer alloc.free(tail_frame_bytes);
    try std.testing.expectEqual(history_before_tail, h.shell.transcript_commit_state.stable.history_visual_offset);
    try std.testing.expect(tail_frame_bytes.len < 8 * 1024);
    try expectGridContains(&h, "RENDER_END_MARK");

    // Input arriving between slices must yield the slice (KeyBeforeSlices).
    h.shell.render_requests.input_awaits_frame = true;
    const key_frame_offset = try h.file.length(io_mod.getIo());
    const history_before_key = h.shell.transcript_commit_state.stable.history_visual_offset;
    try fillFrame(&h, &screen, &input, &approval);
    const key_frame_bytes = try readEmittedSince(&h, key_frame_offset);
    defer alloc.free(key_frame_bytes);
    h.shell.render_requests.input_awaits_frame = false;
    try std.testing.expectEqual(history_before_key, h.shell.transcript_commit_state.stable.history_visual_offset);
    try std.testing.expect(key_frame_bytes.len < 8 * 1024);

    // Drain remaining scrollback slices to completion.
    var frames: usize = 0;
    while (h.shell.transcript_commit_state.stable.history_catchup_pending and frames < 32) : (frames += 1) {
        try fillFrame(&h, &screen, &input, &approval);
    }
    try std.testing.expect(!h.shell.transcript_commit_state.stable.history_catchup_pending);
    try std.testing.expect(frames >= 1);

    // Every reply line must appear exactly once, in exact order, across
    // native scrollback plus the visible screen.
    var all = try screen.allRows(alloc, h.shell.layout.content_bottom);
    defer freeFillRows(alloc, &all);
    var found: usize = 0;
    for (all.items) |row| {
        const trimmed = std.mem.trimStart(u8, row, " ");
        if (!std.mem.startsWith(u8, trimmed, "Line ")) continue;
        var want_buf: [32]u8 = undefined;
        const want = try std.mem.print(&want_buf, "Line {d:04}:", .{found});
        try std.testing.expect(std.mem.startsWith(u8, trimmed, want));
        found += 1;
    }
    try std.testing.expectEqual(line_count, found);
    try expectGridContains(&h, "Line 1199");
}

test "mid-stream wide resize live frame does not duplicate heading already in scrollback" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 20, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try h.shell.initViewport(&h.metrics, 1);
    const initial =
        "# [M01] Streaming Markdown Architecture Overview\n\n" ++
        "This reply exercises headings, lists, links, and scrollback while streaming.\n\n" ++
        "## [M02] Core Components & Links\n\n" ++
        "- [M03] Line three wraps past sixty columns at narrow width so scrollback grows.\n" ++
        "- [M04] Line four wraps past sixty columns at narrow width so scrollback grows.\n" ++
        "- [M05] Line five wraps past sixty columns at narrow width so scrollback grows.\n" ++
        "- [M06] Line six wraps past sixty columns at narrow width so scrollback grows.\n" ++
        "- [M07] Line seven wraps past sixty columns at narrow width so scrollback grows.\n" ++
        "- [M08] Line eight wraps past sixty columns at narrow width so scrollback grows.\n" ++
        "- [M09] Line nine wraps past sixty columns at narrow width so scrollback grows.\n" ++
        "- [M10] Line ten wraps past sixty columns at narrow width so scrollback grows.\n";
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, initial);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();
    while (h.shell.transcriptCommitDiagnostic().history_visual_offset <
        h.shell.transcriptCommitDiagnostic().visual_offset)
    {
        h.frame_redraw = true;
        try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
        try h.flush();
    }

    // Confirm [M01] scrolled off the 60x20 screen into scrollback (>= 6 rows),
    // while at 80x24 the whole reply unwraps into <= 20 body rows (natural offset 0).
    try std.testing.expect(h.shell.transcriptCommitDiagnostic().history_visual_offset >= 6);
    try expectGridNotContains(&h, "[M01]");

    // Widen 60x20 -> 80x24 mid-stream (pulling 4 rows back: delta=-4, so >=2 rows
    // including [M01] remain in scrollback!). Live frame must not repaint [M01] on screen.
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "- [M11] Live chunk arriving during widen.");
    const wide = layoutFor(80, 24, 4);
    try h.vt.resize(80, 24);
    h.shell.pending_resize_observation = .{
        .layout = wide,
        .apply_after_ms = 0,
        .expected_row = null,
        .result = .{ .measured = -4 },
        .phase = .live,
    };
    h.shell.resize_history_row_delta = -4;
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, wide, false, null);
    h.frame_redraw = true;
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    try expectGridNotContains(&h, "[M01]");
}

test "mid-drain wide resize does not duplicate headings or drop rows after settled reset" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 60, 20, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(60, 20);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    h.shell.inline_burst_defer_bytes = 512;
    h.shell.history_slice_bytes = 1024;
    try h.shell.initViewport(&h.metrics, 1);

    const line_count: usize = 80;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    try reply.appendSlice(alloc, "# [M01] Paced Drain Resize Heading\n\n");
    for (0..line_count) |i| {
        try reply.print(alloc, "- [R{d:03}] Wrapping row past sixty columns so both widths reflow.\n", .{i});
    }
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, reply.items);

    // Frame 1 paints the live bottom viewport with catch-up still pending.
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.transcript_commit_state.stable.history_catchup_pending);

    // Drain one bounded slice so [M01] is committed into scrollback while more
    // catch-up slices remain pending.
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.transcript_commit_state.stable.history_catchup_pending);
    try std.testing.expect(h.shell.transcriptCommitDiagnostic().history_visual_offset >= 6);
    try expectGridNotContains(&h, "[M01]");

    // Widen 60x20 -> 80x24 mid-drain while another live chunk arrives: live
    // frame must not duplicate [M01] onto the visible screen.
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "- [R_TAIL] Final chunk during widen.\n");
    const wide = layoutFor(80, 24, 4);
    try h.vt.resize(80, 24);
    try screen.grid.resize(80, 24);
    h.shell.pending_resize_observation = .{
        .layout = wide,
        .apply_after_ms = 0,
        .expected_row = null,
        .result = .{ .measured = -4 },
        .phase = .live,
    };
    h.shell.resize_history_row_delta = -4;
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, wide, false, null);
    try fillFrame(&h, &screen, &input, &approval);
    try expectGridNotContains(&h, "[M01]");
    const light_commit = shell_runtime.pendingResizeFrameCommit(&h.shell, true);
    shell_runtime.acknowledgeResizeFrameCommit(&h.shell, light_commit);

    // Settle the resize and drain any remaining slices to completion.
    try resize_runtime.applyResizeWithLayoutResolved(&h.shell, &h.metrics, wide, true, null);
    try fillFrame(&h, &screen, &input, &approval);
    const settle_commit = shell_runtime.pendingResizeFrameCommit(&h.shell, true);
    shell_runtime.acknowledgeResizeFrameCommit(&h.shell, settle_commit);
    var drain_frames: usize = 0;
    while (h.shell.transcript_commit_state == .stable and
        h.shell.transcript_commit_state.stable.history_catchup_pending and
        drain_frames < 32) : (drain_frames += 1)
    {
        try fillFrame(&h, &screen, &input, &approval);
    }
    try std.testing.expect(!h.shell.transcript_commit_state.stable.history_catchup_pending);

    // Verify [M01] and every [R000]..[R079] row appear once, in exact order.
    var all = try screen.allRows(alloc, h.shell.layout.content_bottom);
    defer freeFillRows(alloc, &all);
    var m01_count: usize = 0;
    var found: usize = 0;
    var tail_count: usize = 0;
    for (all.items) |row| {
        if (std.mem.find(u8, row, "[M01]") != null) m01_count += 1;
        if (std.mem.find(u8, row, "[R_TAIL]") != null) tail_count += 1;
        if (std.mem.find(u8, row, "[R") != null and std.mem.find(u8, row, "[R_TAIL]") == null) {
            var want_buf: [16]u8 = undefined;
            const want = try std.mem.print(&want_buf, "[R{d:03}]", .{found});
            try std.testing.expect(std.mem.find(u8, row, want) != null);
            found += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), m01_count);
    try std.testing.expectEqual(line_count, found);
    try std.testing.expectEqual(@as(usize, 1), tail_count);
}

test "restart notice: multiple prose restarts keep separate attempts and never glue replies" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    // Attempt 0: 30 lines of prose that scroll into native history.
    h.shell.markAssistantAttemptStart();
    var attempt0: std.ArrayList(u8) = .empty;
    defer attempt0.deinit(alloc);
    for (1..31) |i| try attempt0.print(alloc, "A{d:03} line text\n", .{i});
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, attempt0.items);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    // Restart 1: attempt 0 reached history, so discardAssistantAttempt must refuse.
    try std.testing.expect(!try h.shell.discardAssistantAttempt(alloc));
    _ = try h.shell.appendAssistantRestartNotice(alloc, "\n↻ Restarted the answer\n\n");
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    // Attempt 1: 30 lines of prose ending WITHOUT a trailing newline.
    h.shell.markAssistantAttemptStart();
    var attempt1: std.ArrayList(u8) = .empty;
    defer attempt1.deinit(alloc);
    for (1..30) |i| try attempt1.print(alloc, "B{d:03} line text\n", .{i});
    try attempt1.appendSlice(alloc, "B030 line text");
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, attempt1.items);
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    // Restart 2: attempt 1 ALSO reached history, so discardAssistantAttempt must
    // return false (so the 2nd notice is drawn instead of silently skipping it).
    try std.testing.expect(!try h.shell.discardAssistantAttempt(alloc));
    _ = try h.shell.appendAssistantRestartNotice(alloc, "\n\n↻ Restarted the answer\n\n");
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    // Attempt 2: short 2-line attempt that stays on screen (does not reach history).
    h.shell.markAssistantAttemptStart();
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "C001 ephemeral\nC002 ephemeral\n");
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    // Restart 3: attempt 2 did NOT reach history, so discardAssistantAttempt removes
    // it cleanly without disturbing attempt 0, notice 1, attempt 1, or notice 2.
    try std.testing.expect(try h.shell.discardAssistantAttempt(alloc));

    // Attempt 3: final replacement reply.
    h.shell.markAssistantAttemptStart();
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "Q001 final line\nQ002 final line\n");
    try renderTestFooter(&h, &input, &approval, &h.frame_redraw);
    try h.flush();

    const rendered = try render_engine.transcript_blocks.renderEntriesToBytes(alloc, h.shell.notebook.entries.items, 80, .{});
    defer alloc.free(rendered);

    // Exactly two restart notices, both with 1/1 blank-row spacing, no glued B030+Q001,
    // and no leftover C001 ephemeral text.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, rendered, "↻ Restarted the answer"));
    try std.testing.expect(std.mem.find(u8, rendered, "  A030 line text\n\n  ↻ Restarted the answer\n\n  B001 line text\n") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "  B030 line text\n\n  ↻ Restarted the answer\n\n  Q001 final line\n") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "B030 line textQ001") == null);
    try std.testing.expect(std.mem.find(u8, rendered, "C001 ephemeral") == null);
}

test "restart notice: mid-drain restart during history_catchup_pending preserves all rows and spacing" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(80, 24);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    h.shell.inline_burst_defer_bytes = 512;
    h.shell.history_slice_bytes = 1024;
    try h.shell.initViewport(&h.metrics, 1);

    // Attempt 0: large burst that defers scrollback into bounded catch-up slices.
    h.shell.markAssistantAttemptStart();
    const attempt0_lines: usize = 60;
    var attempt0: std.ArrayList(u8) = .empty;
    defer attempt0.deinit(alloc);
    for (0..attempt0_lines) |i| {
        try attempt0.print(alloc, "A{d:03} paced drain line before restart\n", .{i});
    }
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, attempt0.items);

    // Frame 1 paints the live bottom viewport with catch-up pending; Frame 2
    // commits the first bounded slice into scrollback while catch-up remains active.
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.transcript_commit_state.stable.history_catchup_pending);
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.transcript_commit_state.stable.history_catchup_pending);
    try std.testing.expect(h.shell.transcriptCommitDiagnostic().history_visual_offset > 0);

    // Restart arrives mid-drain: attempt 0 already reached history, so the
    // notice seals as its own assistant_turn block and attempt 1 follows it.
    try std.testing.expect(!try h.shell.discardAssistantAttempt(alloc));
    _ = try h.shell.appendAssistantRestartNotice(alloc, "\n↻ Restarted the answer\n\n");
    h.shell.markAssistantAttemptStart();
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, "B001 replacement after mid-drain restart\n");

    // Live frame shows the notice and replacement immediately while catch-up
    // drains the remaining bounded slices to completion.
    try fillFrame(&h, &screen, &input, &approval);
    var drain_frames: usize = 0;
    while (h.shell.transcript_commit_state == .stable and
        h.shell.transcript_commit_state.stable.history_catchup_pending and
        drain_frames < 32) : (drain_frames += 1)
    {
        try fillFrame(&h, &screen, &input, &approval);
    }
    try std.testing.expect(!h.shell.transcript_commit_state.stable.history_catchup_pending);

    var all = try screen.allRows(alloc, h.shell.layout.content_bottom);
    defer freeFillRows(alloc, &all);
    var found: usize = 0;
    var notice_count: usize = 0;
    var replacement_count: usize = 0;
    for (all.items) |row| {
        if (std.mem.find(u8, row, "↻ Restarted the answer") != null) notice_count += 1;
        if (std.mem.find(u8, row, "B001 replacement after mid-drain restart") != null) replacement_count += 1;
        if (std.mem.find(u8, row, "A0") != null) {
            var want_buf: [16]u8 = undefined;
            const want = try std.mem.print(&want_buf, "A{d:03} ", .{found});
            try std.testing.expect(std.mem.find(u8, row, want) != null);
            found += 1;
        }
    }
    try std.testing.expectEqual(attempt0_lines, found);
    try std.testing.expectEqual(@as(usize, 1), notice_count);
    try std.testing.expectEqual(@as(usize, 1), replacement_count);

    const rendered = try render_engine.transcript_blocks.renderEntriesToBytes(alloc, h.shell.notebook.entries.items, 80, .{});
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "  A059 paced drain line before restart\n\n  ↻ Restarted the answer\n\n  B001 replacement after mid-drain restart\n") != null);
}

test "job-control suspend and resume during scrollback drain and idle keeps every row once in order" {
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(80, 24);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    h.shell.inline_burst_defer_bytes = 512;
    h.shell.history_slice_bytes = 1024;
    try screen.feed("SHELL_BEFORE_1\r\n");
    try h.shell.initViewport(&h.metrics, 2);

    const line_count: usize = 120;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (0..line_count) |i| {
        try reply.print(alloc, "[D{d:03}] Drained scrollback row {d:03} content ok.\n", .{ i, i });
    }
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, reply.items);

    // Frame 1 paints the live bottom viewport with catch-up pending; drain 2 slices
    // so committed scrollback history > 0 while more slices remain owed.
    try fillFrame(&h, &screen, &input, &approval);
    try fillFrame(&h, &screen, &input, &approval);
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.transcript_commit_state == .stable);
    try std.testing.expect(h.shell.transcript_commit_state.stable.history_catchup_pending);
    try std.testing.expect(h.shell.transcript_commit_state.stable.history_visual_offset >= 10);

    // Simulate Ctrl+Z (erase uncommitted primary screen, shell runs, then fg).
    var terminal = shell_runtime.TerminalState{};
    _ = app_lifecycle.suspendTerminalForJobControlWithInput(&terminal, &h.shell, &h.metrics, true);
    try capturePhysicalFrameInto(&h, &screen);
    try screen.feed("SHELL_DURING_SUSPEND\r\n");
    try h.shell.reanchorAfterJobControlResume(&h.metrics, screen.grid.cursor_row);

    // Resume and drain remaining slices to completion.
    try fillFrame(&h, &screen, &input, &approval);
    var drain_frames: usize = 0;
    while (h.shell.transcript_commit_state == .stable and
        h.shell.transcript_commit_state.stable.history_catchup_pending and
        drain_frames < 64) : (drain_frames += 1)
    {
        try fillFrame(&h, &screen, &input, &approval);
    }
    try std.testing.expect(!h.shell.transcript_commit_state.stable.history_catchup_pending);

    // Now simulate a second Ctrl+Z + fg while idle (all 120 lines already committed)
    // WITH a terminal resize while stopped (80x24 -> 100x30).
    _ = app_lifecycle.suspendTerminalForJobControlWithInput(&terminal, &h.shell, &h.metrics, true);
    try capturePhysicalFrameInto(&h, &screen);
    try screen.feed("SHELL_IDLE_SUSPEND\r\n");
    const wide = layoutFor(100, 30, 4);
    h.shell.layout = wide;
    try h.vt.resize(100, 30);
    try screen.grid.resize(100, 30);
    try h.shell.reanchorAfterJobControlResume(&h.metrics, screen.grid.cursor_row);
    try fillFrame(&h, &screen, &input, &approval);
    var idle_frames: usize = 0;
    while (h.shell.transcript_commit_state == .stable and
        h.shell.transcript_commit_state.stable.history_catchup_pending and
        idle_frames < 64) : (idle_frames += 1)
    {
        try fillFrame(&h, &screen, &input, &approval);
    }
    try std.testing.expect(!h.shell.transcript_commit_state.stable.history_catchup_pending);

    var all = try screen.allRows(alloc, h.shell.committed_frame_layout.transcript_area.bottom);
    defer freeFillRows(alloc, &all);
    var found: usize = 0;
    var has_shell_before = false;
    var has_shell_drain = false;
    var has_shell_idle = false;
    for (all.items) |row| {
        if (std.mem.find(u8, row, "SHELL_BEFORE_1") != null) has_shell_before = true;
        if (std.mem.find(u8, row, "SHELL_DURING_SUSPEND") != null) has_shell_drain = true;
        if (std.mem.find(u8, row, "SHELL_IDLE_SUSPEND") != null) has_shell_idle = true;
        if (std.mem.find(u8, row, "[D") == null) continue;
        var want_buf: [16]u8 = undefined;
        const want = try std.mem.print(&want_buf, "[D{d:03}]", .{found});
        try std.testing.expect(std.mem.find(u8, row, want) != null);
        found += 1;
    }
    try std.testing.expect(has_shell_before);
    try std.testing.expect(has_shell_drain);
    try std.testing.expect(has_shell_idle);
    try std.testing.expectEqual(line_count, found);
}

test "job-control suspend leaves committed reply rows readable on screen and fg does not duplicate them" {
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(80, 24);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try screen.feed("SHELL_BEFORE_IDLE\r\n");
    try h.shell.initViewport(&h.metrics, 2);

    const line_count: usize = 80;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (0..line_count) |i| {
        try reply.print(alloc, "[K{d:03}] Committed visible reply line {d:03} readable while suspended.\n", .{ i, i });
    }
    try reply.appendSlice(alloc, "END-REPLY\n");
    try h.shell.writeTranscript(alloc, &h.metrics, reply.items, true);
    try fillFrame(&h, &screen, &input, &approval);
    var drain: usize = 0;
    while (h.shell.transcript_commit_state == .stable and
        h.shell.transcript_commit_state.stable.history_catchup_pending and
        drain < 32) : (drain += 1)
    {
        try fillFrame(&h, &screen, &input, &approval);
    }

    var terminal = shell_runtime.TerminalState{};
    _ = app_lifecycle.suspendTerminalForJobControlWithInput(&terminal, &h.shell, &h.metrics, true);
    try capturePhysicalFrameInto(&h, &screen);

    // While suspended in the shell, the committed end of the reply must remain
    // readable on screen (not wiped to a blank screen).
    var screen_text: std.ArrayList(u8) = .empty;
    defer screen_text.deinit(alloc);
    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(alloc);
    var r: u16 = 1;
    while (r <= screen.grid.rows) : (r += 1) {
        row_buf.clearRetainingCapacity();
        try screen.grid.rowTextTrimmed(r, &row_buf);
        try screen_text.appendSlice(alloc, row_buf.items);
        try screen_text.append(alloc, '\n');
    }
    try std.testing.expect(std.mem.find(u8, screen_text.items, "[K079]") != null);
    try std.testing.expect(std.mem.find(u8, screen_text.items, "END-REPLY") != null);

    // Shell prints during suspend and fg resumes: every line appears once.
    try screen.feed("SHELL_DURING_IDLE\r\n");
    try h.shell.reanchorAfterJobControlResume(&h.metrics, screen.grid.cursor_row);
    try fillFrame(&h, &screen, &input, &approval);

    var all = try screen.allRows(alloc, h.shell.committed_frame_layout.footer_area.top -| 1);
    defer freeFillRows(alloc, &all);
    var found: usize = 0;
    var end_count: usize = 0;
    var has_shell_during = false;
    for (all.items) |row| {
        if (std.mem.find(u8, row, "SHELL_DURING_IDLE") != null) has_shell_during = true;
        if (std.mem.find(u8, row, "END-REPLY") != null) end_count += 1;
        if (std.mem.find(u8, row, "[K") == null) continue;
        var want_buf: [16]u8 = undefined;
        const want = try std.mem.print(&want_buf, "[K{d:03}]", .{found});
        try std.testing.expect(std.mem.find(u8, row, want) != null);
        found += 1;
    }
    try std.testing.expect(has_shell_during);
    try std.testing.expectEqual(@as(usize, 1), end_count);
    try std.testing.expectEqual(line_count, found);
}

test "job-control suspend and resize narrower while stopped reflows without duplicating rows" {
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(80, 24);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    h.shell.inline_burst_defer_bytes = 512;
    h.shell.history_slice_bytes = 1024;
    try screen.feed("SHELL_BEFORE_NARROW\r\n");
    try h.shell.initViewport(&h.metrics, 2);

    // 68-col assistant lines: fit on 1 row at 80 cols, wrap into 2 indented rows
    // (+2 bytes per line from assistant_wrap) at 60 and 50 cols.
    const line_count: usize = 120;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (0..line_count) |i| {
        try reply.print(
            alloc,
            "[N{d:03}] Sixty eight column reply line {d:03} wraps when narrowed ok.\n",
            .{ i, i },
        );
    }
    _ = try h.shell.streamAssistantChunk(alloc, &h.metrics, reply.items);

    // Frame 1 paints live viewport; drain 3 slices so scrollback has >= 20 lines
    // while catch-up is still pending (mid-drain).
    for (0..4) |_| try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.transcript_commit_state == .stable);
    try std.testing.expect(h.shell.transcript_commit_state.stable.history_catchup_pending);
    try std.testing.expect(h.shell.transcript_commit_state.stable.history_visual_offset >= 20);

    // Suspend mid-drain, narrow 80x24 -> 60x18 while stopped, then fg and drain.
    var terminal = shell_runtime.TerminalState{};
    _ = app_lifecycle.suspendTerminalForJobControlWithInput(&terminal, &h.shell, &h.metrics, true);
    try capturePhysicalFrameInto(&h, &screen);
    try screen.feed("SHELL_NARROW_MID\r\n");
    const narrow60 = layoutFor(60, 18, 4);
    h.shell.layout = narrow60;
    try h.vt.resize(60, 18);
    try screen.grid.resize(60, 18);
    try h.shell.reanchorAfterJobControlResume(&h.metrics, screen.grid.cursor_row);
    try fillFrame(&h, &screen, &input, &approval);
    var drain60: usize = 0;
    while (h.shell.transcript_commit_state == .stable and
        h.shell.transcript_commit_state.stable.history_catchup_pending and
        drain60 < 64) : (drain60 += 1)
    {
        try fillFrame(&h, &screen, &input, &approval);
    }
    try std.testing.expect(!h.shell.transcript_commit_state.stable.history_catchup_pending);

    // Now suspend while idle at 60x18, narrow further 60x18 -> 50x18, then fg.
    _ = app_lifecycle.suspendTerminalForJobControlWithInput(&terminal, &h.shell, &h.metrics, true);
    try capturePhysicalFrameInto(&h, &screen);
    try screen.feed("SHELL_NARROW_IDLE\r\n");
    const narrow50 = layoutFor(50, 18, 4);
    h.shell.layout = narrow50;
    try h.vt.resize(50, 18);
    try screen.grid.resize(50, 18);
    try h.shell.reanchorAfterJobControlResume(&h.metrics, screen.grid.cursor_row);
    try fillFrame(&h, &screen, &input, &approval);
    var drain50: usize = 0;
    while (h.shell.transcript_commit_state == .stable and
        h.shell.transcript_commit_state.stable.history_catchup_pending and
        drain50 < 64) : (drain50 += 1)
    {
        try fillFrame(&h, &screen, &input, &approval);
    }
    try std.testing.expect(!h.shell.transcript_commit_state.stable.history_catchup_pending);

    var all = try screen.allRows(alloc, h.shell.committed_frame_layout.footer_area.top -| 1);
    defer freeFillRows(alloc, &all);
    var found: usize = 0;
    for (all.items) |row| {
        if (std.mem.find(u8, row, "[N") == null) continue;
        var want_buf: [16]u8 = undefined;
        const want = try std.mem.print(&want_buf, "[N{d:03}]", .{found});
        try std.testing.expect(std.mem.find(u8, row, want) != null);
        found += 1;
    }
    try std.testing.expectEqual(line_count, found);
}

test "job-control suspend and resume in a short session keeps rows readable without duplicating them" {
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(80, 24);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try screen.feed("SHELL_BEFORE_SHORT\r\n");
    try h.shell.initViewport(&h.metrics, 2);
    try h.shell.writeTranscript(
        alloc,
        &h.metrics,
        "SHORT-ONE short reply line.\nSHORT-TWO short reply line.\nSHORT-END\n",
        true,
    );
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.transcript_commit_state == .stable);
    try std.testing.expectEqual(@as(u32, 0), h.shell.transcript_commit_state.stable.history_visual_offset);

    var terminal = shell_runtime.TerminalState{};
    _ = app_lifecycle.suspendTerminalForJobControlWithInput(&terminal, &h.shell, &h.metrics, true);
    try capturePhysicalFrameInto(&h, &screen);

    // Committed short-session rows stay readable while suspended in the shell.
    var vis_buf: std.ArrayList(u8) = .empty;
    defer vis_buf.deinit(alloc);
    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(alloc);
    var r: u16 = 1;
    while (r <= screen.grid.rows) : (r += 1) {
        row_buf.clearRetainingCapacity();
        try screen.grid.rowTextTrimmed(r, &row_buf);
        try vis_buf.appendSlice(alloc, row_buf.items);
        try vis_buf.append(alloc, '\n');
    }
    try std.testing.expect(std.mem.find(u8, vis_buf.items, "SHORT-ONE") != null);
    try std.testing.expect(std.mem.find(u8, vis_buf.items, "SHORT-END") != null);

    try screen.feed("zsh: suspended\r\nSHELL_DURING_SHORT\r\nfg\r\n");
    try h.shell.reanchorAfterJobControlResume(&h.metrics, screen.grid.cursor_row);
    try fillFrame(&h, &screen, &input, &approval);

    var all = try screen.allRows(alloc, h.shell.committed_frame_layout.footer_area.top -| 1);
    defer freeFillRows(alloc, &all);
    var one_count: usize = 0;
    var two_count: usize = 0;
    var end_count: usize = 0;
    var shell_during_count: usize = 0;
    for (all.items) |row| {
        if (std.mem.find(u8, row, "SHORT-ONE") != null) one_count += 1;
        if (std.mem.find(u8, row, "SHORT-TWO") != null) two_count += 1;
        if (std.mem.find(u8, row, "SHORT-END") != null) end_count += 1;
        if (std.mem.find(u8, row, "SHELL_DURING_SHORT") != null) shell_during_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), one_count);
    try std.testing.expectEqual(@as(usize, 1), two_count);
    try std.testing.expectEqual(@as(usize, 1), end_count);
    try std.testing.expectEqual(@as(usize, 1), shell_during_count);
}

test "job-control suspend and resume during early streaming with no scrollback does not duplicate rows" {
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(80, 24);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try screen.feed("SHELL_BEFORE_STREAM\r\n");
    try h.shell.initViewport(&h.metrics, 2);
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        "[S001] first streamed line.\n[S002] second streamed line.\n[S003] partial",
    );
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.transcript_commit_state == .stable);
    try std.testing.expectEqual(@as(u32, 0), h.shell.transcript_commit_state.stable.history_visual_offset);

    var terminal = shell_runtime.TerminalState{};
    _ = app_lifecycle.suspendTerminalForJobControlWithInput(&terminal, &h.shell, &h.metrics, true);
    try capturePhysicalFrameInto(&h, &screen);

    try screen.feed("SHELL_DURING_STREAM\r\n");
    try h.shell.reanchorAfterJobControlResume(&h.metrics, screen.grid.cursor_row);
    _ = try h.shell.streamAssistantChunk(
        alloc,
        &h.metrics,
        " completed third line.\n[S004] fourth streamed line.\n",
    );
    try fillFrame(&h, &screen, &input, &approval);

    var all = try screen.allRows(alloc, h.shell.committed_frame_layout.footer_area.top -| 1);
    defer freeFillRows(alloc, &all);
    var counts = [_]usize{ 0, 0, 0, 0 };
    var partial_only_count: usize = 0;
    for (all.items) |row| {
        if (std.mem.find(u8, row, "[S001]") != null) counts[0] += 1;
        if (std.mem.find(u8, row, "[S002]") != null) counts[1] += 1;
        if (std.mem.find(u8, row, "[S003] partial completed") != null) {
            counts[2] += 1;
        } else if (std.mem.find(u8, row, "[S003]") != null) {
            partial_only_count += 1;
        }
        if (std.mem.find(u8, row, "[S004]") != null) counts[3] += 1;
    }
    try std.testing.expectEqual([_]usize{ 1, 1, 1, 1 }, counts);
    try std.testing.expectEqual(@as(usize, 0), partial_only_count);
}

test "job-control suspend and resume during a pending tool call keeps committed rows once and erases provisional tool row" {
    const app_lifecycle = @import("../core/app/app_lifecycle.zig");
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, 80, 24, 4);
    defer h.deinit();
    var screen = try FillScrollback.init(80, 24);
    defer screen.deinit();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);

    try screen.feed("SHELL_BEFORE_APPROVAL\r\n");
    try h.shell.initViewport(&h.metrics, 2);
    try h.shell.writeTranscript(alloc, &h.metrics, "BEFORE-APPROVAL\n", true);
    _ = try h.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "call_ap_short" },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf APPROVED-OK\"}",
    } });
    try fillFrame(&h, &screen, &input, &approval);
    try std.testing.expect(h.shell.transcript_commit_state == .stable);
    try std.testing.expectEqual(@as(u32, 0), h.shell.transcript_commit_state.stable.history_visual_offset);
    try std.testing.expect(h.shell.firstRunningToolEntryId() != null);

    var terminal = shell_runtime.TerminalState{};
    _ = app_lifecycle.suspendTerminalForJobControlWithInput(&terminal, &h.shell, &h.metrics, true);
    try capturePhysicalFrameInto(&h, &screen);

    // BEFORE-APPROVAL stays readable; provisional Running tool row is erased.
    var vis_buf: std.ArrayList(u8) = .empty;
    defer vis_buf.deinit(alloc);
    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(alloc);
    var r: u16 = 1;
    while (r <= screen.grid.rows) : (r += 1) {
        row_buf.clearRetainingCapacity();
        try screen.grid.rowTextTrimmed(r, &row_buf);
        try vis_buf.appendSlice(alloc, row_buf.items);
        try vis_buf.append(alloc, '\n');
    }
    try std.testing.expect(std.mem.find(u8, vis_buf.items, "BEFORE-APPROVAL") != null);
    try std.testing.expect(std.mem.find(u8, vis_buf.items, "Running") == null);

    try screen.feed("SHELL_DURING_APPROVAL\r\n");
    try h.shell.reanchorAfterJobControlResume(&h.metrics, screen.grid.cursor_row);
    try fillFrame(&h, &screen, &input, &approval);

    _ = try h.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "call_ap_short" },
        .outcome = .{ .kind = .completed, .summary = "Ran printf APPROVED-OK" },
        .result = "APPROVED-OK\n",
    } });
    try h.shell.writeTranscript(alloc, &h.metrics, "AFTER-APPROVAL\n", true);
    try fillFrame(&h, &screen, &input, &approval);

    var all = try screen.allRows(alloc, h.shell.committed_frame_layout.footer_area.top -| 1);
    defer freeFillRows(alloc, &all);
    var before_count: usize = 0;
    var after_count: usize = 0;
    var running_count: usize = 0;
    var ran_count: usize = 0;
    for (all.items) |row| {
        if (std.mem.find(u8, row, "BEFORE-APPROVAL") != null) before_count += 1;
        if (std.mem.find(u8, row, "AFTER-APPROVAL") != null) after_count += 1;
        if (std.mem.find(u8, row, "Running ") != null) running_count += 1;
        if (std.mem.find(u8, row, "Ran ") != null) ran_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), before_count);
    try std.testing.expectEqual(@as(usize, 1), after_count);
    try std.testing.expectEqual(@as(usize, 0), running_count);
    try std.testing.expectEqual(@as(usize, 1), ran_count);
}

fn buildFullTranscriptProjectionForTest(
    shell: *transcript_runtime.TranscriptRuntime,
    alloc: std.mem.Allocator,
) !full_transcript_screen.Projection {
    const tool_group_projection = @import("transcript/tool_group_projection.zig");
    shell.full_transcript = shell.full_transcript.prepare_projection(shell.layout.cols);
    var relationships = try tool_group_projection.buildExpandedRelationshipsInterruptible(
        alloc,
        shell.notebook.entries.items,
        shell.notebook.tool_details.items,
        null,
    );
    defer relationships.deinit(alloc);
    var entry_actions = try tool_group_projection.materializeExpandedRelationshipsRangeInterruptible(
        alloc,
        &relationships,
        0,
        shell.layout.cols,
        null,
    );
    defer entry_actions.deinit(alloc);
    return full_transcript_screen.buildProjectionWithEntryActionsAndTailInterruptible(
        alloc,
        shell.notebook.entries.items,
        shell.notebook.tool_details.items,
        shell.notebook.command_output_blocks.items,
        shell.command_output_render.styles,
        shell.layout.cols,
        shell.fullTranscriptAnchorEntryId(),
        null,
        entry_actions.entry_actions.items,
        .{
            .entries = shell.assistant_tail.items,
            .last_line = shell.tail_last_line,
        },
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}
