const std = @import("std");
const builtin = @import("builtin");
const experiment_build = @import("../../core/config/experiment_build.zig");
const question_state = @import("../../core/agent/question_prompt.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const doctor_areas = @import("../../core/cli/doctor_areas.zig");
const permission_request = @import("../../core/permissions/permission_request.zig");
const approval_prompt = @import("../../core/permissions/approval_prompt.zig");
const file_index = @import("../../core/workspace/file_index.zig");
const mention_picker = @import("../../core/input/mention_picker.zig");
const types = @import("../../core/shared/types.zig");
const activity_runtime = @import("../../core/output/activity_runtime.zig");
const core_input_runtime = @import("../../core/input/runtime.zig");
const visual_layout = @import("../input/visual_layout.zig");
const ui_render = @import("../render.zig");
const render_engine = @import("../render_engine.zig");
const transcript_runtime = @import("../transcript/runtime.zig");
const footer_viewport = @import("viewport.zig");
const approval_ui = @import("approval_ui.zig");
const compact_command_menu_presentation = @import("compact_command_menu_presentation.zig");
const input_presentation = @import("input_presentation.zig");
const picker_presentation = @import("picker_presentation.zig");
const model_menu_presentation = @import("model_menu_presentation.zig");
const skills_menu_presentation = @import("skills_menu_presentation.zig");
const skill_runtime = @import("../../core/skills/skill_runtime.zig");
const help_menu_presentation = @import("help_menu_presentation.zig");
const settings_menu_presentation = @import("settings_menu_presentation.zig");
const mcp_host_menu_presentation = @import("mcp_host_menu_presentation.zig");
const monitor_menu_presentation = @import("monitor_menu_presentation.zig");
const menu_frame = @import("menu_frame.zig");
const resume_menu_presentation = @import("resume_menu_presentation.zig");
const effort_menu_presentation = @import("effort_menu_presentation.zig");
const fork_menu_presentation = @import("fork_menu_presentation.zig");
const agents_menu_presentation = @import("agents_menu_presentation.zig");
const usage_presentation = @import("usage_presentation.zig");
const question_ui = @import("question_ui.zig");
const wait_card_ui = @import("wait_card_ui.zig");
const render_input = @import("render_input.zig");
const row_text = @import("row_text.zig");
const list_window = @import("../../core/shared/list_window.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");

const Allocator = std.mem.Allocator;
const activity_overlay = render_engine.activity_overlay;
const footer_layout = render_engine.footer_layout;
const engine_paint_plan = render_engine.paint_plan;
const transcript_blocks = render_engine.transcript_blocks;
const viewport_selection = render_engine.viewport_selection;
const Layout = types.Layout;
const Metrics = types.Metrics;
const ActivityProjection = activity_runtime.ActivityProjection;
const ActivityPlacement = activity_overlay.ActivityPlacement;
const FooterRows = footer_layout.FooterRows;
const PaintPlan = engine_paint_plan.PaintPlan;
const TranscriptBlockKind = transcript_blocks.TranscriptBlockKind;
const ViewportSelection = viewport_selection.ViewportSelection;
const InputRuntime = core_input_runtime.Runtime;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const ApprovalPrompt = approval_prompt.ApprovalPrompt;
const ApprovalProjection = approval_prompt.Projection;

const BottomReservationReason = enum {
    none,
    transient_midline,
    idle_footer_gap,
};

pub const FooterTranscriptState = struct {
    selection: ViewportSelection,
    cursor_row: u16,
    cursor_col: u16,
    replaceable_row: u16,
    bottom_reserved_rows: u16,
};

pub const FooterPlannerInput = struct {
    active_label: ?[]const u8,
    activity_projection: ActivityProjection = .none,
    ctx: render_input.RenderContext,
    place_mid_line_active: bool,
    input_extra: u16,
    input_visible: bool = true,
    /// The composer column draws the sign-in flow's key field, which takes
    /// the keys (`surface_frame`).
    key_field_shows: bool = false,
    composer_top_chrome_rows: u16 = 1,
    picker_rows: u16,
    footer_gap_active: bool = false,
    banner_active: bool,
    banner_rows: u16 = 0,
    footer_extra_rows: ?u16 = null,
    allocated_rows: ?u16 = null,
    applied_bottom_reserved_rows: u16 = 0,
    approval: ?ApprovalProjection = null,
    input_display: []const u8 = "",
    input_cursor: usize = 0,
    input_summary: visual_layout.Summary = .{
        .total_rows = 1,
        .cursor = .{ .raw_offset = 0, .row_index = 0, .content_column = 0 },
        .anchor = null,
    },
    input_window: visual_layout.VisibleWindow = .{ .first_row = 0, .row_count = 1 },
    total_lines: u16 = 1,
    show_picker: bool = false,
    picker_kind: input_presentation.PickerKind = .model_stage,
    picker_items: []const []const u8 = &.{},
    picker_annotations: []const []const u8 = &.{},
    picker_detail_lines: []const []const u8 = &.{},
    file_picker_items: []const file_index.SearchResult = &.{},
    picker_selection_index: usize = 0,
    picker_window_start: usize = 0,
    picker_loading: bool = false,
    picker_failed: bool = false,
    slash_completion_count: usize = 0,
    slash_menu_layout: ?picker_presentation.SlashMenuLayout = null,
    prepared_slash_menu: ?*const picker_presentation.PreparedSlashMenu = null,
    picker_start_col: u16 = 1,
    transcript_state: ?FooterTranscriptState = null,
};

pub const FooterFramePlan = struct {
    paint: PaintPlan,
    resolved_activity: ActivityPlacement,
    bottom_reservation_reason: BottomReservationReason,
};

const FooterReservationPlan = struct {
    bottom_reserved_rows: u16,
    reason: BottomReservationReason,
    transient_rows: u16,
    activity_offset: u16,

    fn reserveForSuppressedTransient(
        self: *FooterReservationPlan,
        shell: *const TranscriptRuntime,
        input: FooterPlannerInput,
        suppressed: bool,
    ) void {
        if (!suppressed) return;
        if (self.reason != .none) return;
        if (input.applied_bottom_reserved_rows != 0) return;
        if (input.active_label == null) return;
        if (shell.layout.content_bottom <= self.transient_rows) return;

        self.bottom_reserved_rows = self.transient_rows;
        self.reason = .transient_midline;
    }

    fn reserveForActivity(self: *FooterReservationPlan, activity_reserved_rows: u16) void {
        if (activity_reserved_rows <= self.bottom_reserved_rows) return;
        self.bottom_reserved_rows = activity_reserved_rows;
        if (self.reason == .none) self.reason = .transient_midline;
    }
};

fn transientActivityOverlapsFooter(activity: ActivityPlacement, rows: FooterRows) bool {
    return switch (activity) {
        .transient_row => |transient| transient.row >= rows.top,
        .none, .overlay_entry => false,
    };
}

fn activityFooterOffset(activity: ActivityPlacement, footer_top_for_extra: u16) u16 {
    const required_top = activity.requiredFooterTop() orelse return 0;
    return if (required_top > footer_top_for_extra) required_top - footer_top_for_extra else 0;
}

noinline fn idleFooterGapAppliesTo(kind: ?TranscriptBlockKind) bool {
    return transcript_blocks.footerBoundaryGapRowsForTail(kind) > 0;
}

fn bannerFooterGapAppliesTo(kind: ?TranscriptBlockKind) bool {
    if (kind == .tool_status) return true;
    return idleFooterGapAppliesTo(kind);
}

fn plannerCursorRow(shell: *const TranscriptRuntime, input: FooterPlannerInput) u16 {
    return if (input.transcript_state) |state| state.cursor_row else shell.cursor_row;
}

fn plannerCursorCol(shell: *const TranscriptRuntime, input: FooterPlannerInput) u16 {
    return if (input.transcript_state) |state| state.cursor_col else shell.cursor_col;
}

pub noinline fn composerTopChromeRows() u16 {
    return 0;
}

test "current composer suppresses top chrome" {
    try std.testing.expectEqual(@as(u16, 0), composerTopChromeRows());
}

fn plannerFooterReservedBaseRows(input: FooterPlannerInput) u16 {
    return footer_layout.surfaceBaseRows(input.ctx.transcript_depth.active(), input.input_visible, input.composer_top_chrome_rows);
}

fn maxFooterTopForExtra(shell: *const TranscriptRuntime, input: FooterPlannerInput, extra: u16) u16 {
    const reserved: u32 = @as(u32, plannerFooterReservedBaseRows(input)) + @as(u32, extra);
    return if (@as(u32, shell.layout.rows) > reserved)
        @intCast(@as(u32, shell.layout.rows) - reserved)
    else
        1;
}

fn footerTopRowForCursor(shell: *const TranscriptRuntime, input: FooterPlannerInput, extra: u16, cursor_row: u16, cursor_col: u16) u16 {
    const max_top = maxFooterTopForExtra(shell, input, extra);
    const after_content: u16 = if (cursor_col > 1)
        @min(cursor_row +| 1, max_top)
    else
        cursor_row;
    return @min(after_content, max_top);
}

fn plannerFooterTopForExtra(shell: *const TranscriptRuntime, input: FooterPlannerInput, extra: u16) u16 {
    const cursor_top = footerTopRowForCursor(shell, input, extra, plannerCursorRow(shell, input), plannerCursorCol(shell, input));
    const state = input.transcript_state orelse return cursor_top;
    if (state.selection.last_visible_row == 0) return cursor_top;

    const max_top = maxFooterTopForExtra(shell, input, extra);
    const transcript_clearance = state.selection.last_visible_row +| state.bottom_reserved_rows +| 1;
    return @max(cursor_top, @min(transcript_clearance, max_top));
}

fn plannerFooterExtraRows(shell: *const TranscriptRuntime, input: FooterPlannerInput) u16 {
    return input.footer_extra_rows orelse shell.extra_input_rows;
}

fn plannerLastReservedRows(shell: *const TranscriptRuntime, input: FooterPlannerInput) u16 {
    return if (input.transcript_state) |state| state.bottom_reserved_rows else shell.last_paint_bottom_reserved_rows;
}

fn plannerGapOffset(
    shell: *const TranscriptRuntime,
    input: FooterPlannerInput,
    extra: u16,
    comptime include_banner_tail: bool,
) u16 {
    if (input.transcript_state) |state| {
        if (state.selection.last_visible_row == 0) return 0;
        if (include_banner_tail) {
            if (!bannerFooterGapAppliesTo(state.selection.tail_kind)) return 0;
        } else if (!idleFooterGapAppliesTo(state.selection.tail_kind)) {
            return 0;
        }

        const base_top = plannerFooterTopForExtra(shell, input, extra);
        if (state.selection.last_visible_row_blank) {
            return if (@as(u32, base_top) <= @as(u32, state.selection.last_visible_row)) 1 else 0;
        }
        const adjacent_top: u32 = @as(u32, state.selection.last_visible_row) + 1;
        return if (@as(u32, base_top) <= adjacent_top) 1 else 0;
    }

    if (shell.last_visible_transcript_last_row == 0) return 0;
    if (include_banner_tail) {
        if (!bannerFooterGapAppliesTo(shell.last_visible_transcript_tail_kind)) return 0;
    } else if (!idleFooterGapAppliesTo(shell.last_visible_transcript_tail_kind)) {
        return 0;
    }

    const base_top = plannerFooterTopForExtra(shell, input, extra);
    if (shell.last_visible_transcript_last_row_blank) {
        return if (@as(u32, base_top) <= @as(u32, shell.last_visible_transcript_last_row)) 1 else 0;
    }
    const adjacent_top: u32 = @as(u32, shell.last_visible_transcript_last_row) + 1;
    return if (@as(u32, base_top) <= adjacent_top) 1 else 0;
}

fn plannerNeedsIdleFooterBottomReservation(shell: *const TranscriptRuntime, input: FooterPlannerInput) bool {
    if (input.transcript_state) |state| {
        if (shell.pending_scroll_compact) return false;
        if (state.bottom_reserved_rows > 0) return false;
        if (state.selection.last_visible_row == 0) return false;
        if (state.selection.last_visible_row_blank) return false;
        if (!idleFooterGapAppliesTo(state.selection.tail_kind)) return false;
        return state.selection.last_visible_row >= shell.layout.content_bottom;
    }
    return shell.needsIdleFooterBottomReservation();
}

fn resolvePlannerFooterRows(
    shell: *const TranscriptRuntime,
    input: FooterPlannerInput,
    footer_top_for_extra: u16,
    footer_extra_rows: u16,
    activity_offset: u16,
) FooterRows {
    return footer_layout.resolve(.{
        .footer_top_for_extra = footer_top_for_extra,
        .terminal_rows = shell.layout.rows,
        .activity_offset = activity_offset,
        .extra_input_rows = footer_extra_rows,
        .input_extra = input.input_extra,
        .input_visible = input.input_visible,
        .composer_top_chrome_rows = input.composer_top_chrome_rows,
        .picker_rows = input.picker_rows,
        .banner_active = input.banner_active,
        .banner_rows = input.banner_rows,
        .allocated_rows = input.allocated_rows,
    });
}

fn initialFooterReservation(
    shell: *const TranscriptRuntime,
    input: FooterPlannerInput,
    resolved_activity: ActivityPlacement,
    banner_activity: ActivityPlacement,
    footer_top_for_extra: u16,
    footer_extra_rows: u16,
    cursor_col: u16,
) FooterReservationPlan {
    const transient_rows = shell.transientAssistantGapRows() +| 1;
    const needs_transient_reservation = input.applied_bottom_reserved_rows == 0 and
        render_input.activityProjectionLabel(input.activity_projection) != null and
        cursor_col != 1 and
        transient_rows > 0 and
        shell.layout.content_bottom > transient_rows and
        switch (resolved_activity) {
            .none => true,
            .transient_row, .overlay_entry => false,
        };

    const idle_activity = switch (banner_activity) {
        .none, .overlay_entry => true,
        .transient_row => false,
    };
    const idle_reservation_rows: u16 = switch (banner_activity) {
        .overlay_entry => if (input.footer_gap_active) 2 else 1,
        .none => if (input.footer_gap_active) 2 else 1,
        .transient_row => 0,
    };
    const banner_idle_gap_offset: u16 = switch (banner_activity) {
        .none => if (input.footer_gap_active) plannerGapOffset(shell, input, footer_extra_rows, true) else 0,
        .overlay_entry, .transient_row => 0,
    };
    const banner_idle_needs_reservation = input.applied_bottom_reserved_rows == 0 and switch (banner_activity) {
        .none => input.footer_gap_active and
            plannerLastReservedRows(shell, input) == 0 and
            banner_idle_gap_offset > 0 and
            resolvePlannerFooterRows(
                shell,
                input,
                footer_top_for_extra,
                footer_extra_rows,
                banner_idle_gap_offset,
            ).top ==
                footer_top_for_extra,
        .overlay_entry, .transient_row => false,
    };
    const idle_bottom_needs_reservation = input.applied_bottom_reserved_rows == 0 and switch (banner_activity) {
        .none => plannerNeedsIdleFooterBottomReservation(shell, input),
        .overlay_entry, .transient_row => false,
    };
    const overlay_banner_needs_reservation = input.applied_bottom_reserved_rows == 0 and switch (banner_activity) {
        .overlay_entry => |row| blk: {
            if (!input.footer_gap_active) break :blk false;
            break :blk @as(u32, footer_top_for_extra) <= @as(u32, row) + 1;
        },
        .none, .transient_row => false,
    };

    var bottom_reserved_rows = input.applied_bottom_reserved_rows;
    var reason: BottomReservationReason = .none;
    if (needs_transient_reservation) {
        bottom_reserved_rows = transient_rows;
        reason = .transient_midline;
    } else if (idle_activity and
        (idle_bottom_needs_reservation or banner_idle_needs_reservation or overlay_banner_needs_reservation) and
        shell.layout.content_bottom > idle_reservation_rows)
    {
        bottom_reserved_rows = idle_reservation_rows;
        reason = .idle_footer_gap;
    }

    const idle_gap_offset: u16 = switch (banner_activity) {
        .none => if (input.footer_gap_active) banner_idle_gap_offset else plannerGapOffset(shell, input, footer_extra_rows, false),
        .overlay_entry => plannerGapOffset(shell, input, footer_extra_rows, false),
        .transient_row => 0,
    };
    const overlay_banner_gap: u16 = switch (banner_activity) {
        .overlay_entry => |row| blk: {
            if (!input.footer_gap_active) break :blk 0;
            break :blk if (@as(u32, footer_top_for_extra) <= @as(u32, row) + 1) 1 else 0;
        },
        .none, .transient_row => 0,
    };

    return .{
        .bottom_reserved_rows = bottom_reserved_rows,
        .reason = reason,
        .transient_rows = transient_rows,
        .activity_offset = activityFooterOffset(banner_activity, footer_top_for_extra) +| idle_gap_offset +| overlay_banner_gap,
    };
}

/// The footer's last row on screen. A short terminal can plan the hint row
/// below the screen when a prompt keeps its minimum rows.
fn lastFooterRowOnScreen(rows: FooterRows, terminal_rows: u16) u16 {
    return @min(rows.hint, terminal_rows);
}

pub noinline fn planFooterPaint(shell: *TranscriptRuntime, input: FooterPlannerInput) FooterFramePlan {
    const cursor_row = plannerCursorRow(shell, input);
    const cursor_col = plannerCursorCol(shell, input);
    const footer_extra_rows = plannerFooterExtraRows(shell, input);
    const footer_top_for_extra = plannerFooterTopForExtra(shell, input, footer_extra_rows);
    const resolved_activity = activity_overlay.resolve(render_input.activityOverlayInput(
        shell,
        input.activity_projection,
        input.place_mid_line_active,
        cursor_row,
        cursor_col,
        footer_top_for_extra,
    ));

    var banner_activity = resolved_activity;
    activity_overlay.suppressEntryOverlayForBanner(&banner_activity, input.footer_gap_active);

    var reservation = initialFooterReservation(
        shell,
        input,
        resolved_activity,
        banner_activity,
        footer_top_for_extra,
        footer_extra_rows,
        cursor_col,
    );
    const rows = resolvePlannerFooterRows(shell, input, footer_top_for_extra, footer_extra_rows, reservation.activity_offset);

    const transient_suppressed = transientActivityOverlapsFooter(banner_activity, rows);
    reservation.reserveForSuppressedTransient(shell, input, transient_suppressed);

    const overlay_suppressed = switch (banner_activity) {
        .overlay_entry => |row| row >= rows.top,
        .none, .transient_row => false,
    };
    var activity: ActivityPlacement = if (overlay_suppressed or transient_suppressed) .none else banner_activity;
    reservation.reserveForActivity(activity.transcriptReservationRows());
    const viewport = if (input.transcript_state) |state| state.selection else currentViewportSelection(shell);
    const preserved_band: engine_paint_plan.FrameBand = if (shell.owned_top_row > 1)
        .{ .top = 1, .bottom = shell.owned_top_row - 1, .owner = .preserved_shell }
    else
        engine_paint_plan.FrameBand.empty(.preserved_shell);
    const transcript_bottom_limit = engine_paint_plan.transcriptBottomLimit(rows.top, activity, reservation.bottom_reserved_rows);
    const transcript_bottom = if (transcript_bottom_limit > 0) @min(viewport.bottom_row, transcript_bottom_limit) else 0;
    const transcript_band = if (transcript_bottom >= viewport.top_row)
        engine_paint_plan.FrameBand{ .top = viewport.top_row, .bottom = transcript_bottom, .owner = .transcript }
    else
        engine_paint_plan.FrameBand.empty(.transcript);
    suppressOverlayOutsideTranscript(&activity, transcript_band);
    const activity_band = engine_paint_plan.activityBand(activity);
    const footer_band = engine_paint_plan.FrameBand{
        .top = rows.top,
        .bottom = lastFooterRowOnScreen(rows, shell.layout.rows),
        .owner = .footer,
    };
    const gap_bands = reservedGapBands(shell.owned_top_row, transcript_band, activity_band, footer_band);
    var invalidation = engine_paint_plan.FrameInvalidationSet.empty();
    if (shell.footer_viewport.externally_invalidated) {
        appendFooterFrameInvalidation(&invalidation, .{
            .reason = .external_clear,
            .top = rows.top,
            .bottom = @min(rows.hint, shell.layout.rows),
        });
    }
    return .{
        .paint = .{
            .layout = shell.layout,
            .viewport = viewport,
            .footer = rows,
            .activity = activity,
            .preserved_band = preserved_band,
            .transcript_band = transcript_band,
            .blank_band = gap_bands.before_activity,
            .activity_band = activity_band,
            .footer_gap_band = gap_bands.after_activity,
            .footer_band = footer_band,
            .invalidation = invalidation,
            .footer_clean_allowed = invalidation.isEmpty(),
            .synchronized_update = true,
            .cursor_target = .{ .row = cursor_row, .col = cursor_col, .visible = input.input_visible },
            .bottom_reserved_rows = reservation.bottom_reserved_rows,
            .preserve_scrollback = !shell.pending_scroll_compact,
            .reset_terminal = shell.terminal_reset_pending,
        },
        .resolved_activity = resolved_activity,
        .bottom_reservation_reason = reservation.reason,
    };
}

const ReservedGapBands = struct {
    before_activity: engine_paint_plan.FrameBand = engine_paint_plan.FrameBand.empty(.gap),
    after_activity: engine_paint_plan.FrameBand = engine_paint_plan.FrameBand.empty(.gap),
};

fn reservedGapBands(
    owned_top: u16,
    transcript_band: engine_paint_plan.FrameBand,
    activity_band: engine_paint_plan.FrameBand,
    footer_band: engine_paint_plan.FrameBand,
) ReservedGapBands {
    if (footer_band.isEmpty()) return .{};
    const top = if (transcript_band.isEmpty()) owned_top else transcript_band.bottom +| 1;
    const bottom = footer_band.top - 1;
    if (top == 0 or bottom < top) return .{};
    if (activity_band.isEmpty() or activity_band.bottom < top or activity_band.top > bottom) {
        return .{ .before_activity = .{ .top = top, .bottom = bottom, .owner = .gap } };
    }

    return .{
        .before_activity = if (top < activity_band.top)
            .{ .top = top, .bottom = activity_band.top - 1, .owner = .gap }
        else
            engine_paint_plan.FrameBand.empty(.gap),
        .after_activity = if (activity_band.bottom < bottom)
            .{ .top = activity_band.bottom + 1, .bottom = bottom, .owner = .gap }
        else
            engine_paint_plan.FrameBand.empty(.gap),
    };
}

fn suppressOverlayOutsideTranscript(activity: *ActivityPlacement, transcript_band: engine_paint_plan.FrameBand) void {
    switch (activity.*) {
        .overlay_entry => |row| {
            if (!transcript_band.containsRow(row)) activity.* = .none;
        },
        .none, .transient_row => {},
    }
}

pub fn appendFooterFrameInvalidation(
    invalidation: *engine_paint_plan.FrameInvalidationSet,
    range: engine_paint_plan.FrameInvalidationRange,
) void {
    if (invalidation.appendOrCollapse(range)) |collapsed| {
        debug_trace.logf(
            "frame_plan",
            "footer_plan_invalidation_collapse incoming_reason={s} collapsed_reason={s} top={d} bottom={d}",
            .{ @tagName(range.reason), @tagName(collapsed.reason), collapsed.top, collapsed.bottom },
        );
    }
}

pub fn currentViewportSelection(shell: *const TranscriptRuntime) ViewportSelection {
    if (shell.last_viewport_selection) |selection| return clampViewportSelectionToLayout(selection, shell.layout);
    const top_row = @max(if (shell.viewport_top_row < 1) 1 else shell.viewport_top_row, shell.owned_top_row);
    return clampViewportSelectionToLayout(.{
        .top_row = top_row,
        .bottom_row = shell.layout.content_bottom,
        .start_line = shell.last_visible_transcript_start_line,
        .partial_skip_rows = shell.last_visible_transcript_partial_skip_rows,
        .line_count = 0,
        .last_visible_row = shell.last_visible_transcript_last_row,
        .last_visible_row_blank = shell.last_visible_transcript_last_row_blank,
        .tail_kind = shell.last_visible_transcript_tail_kind,
        .replaceable_start_row = shell.replaceable_row,
        .split_active = shell.last_visible_transcript_split_active,
        .split_prefix_lines = shell.last_visible_transcript_split_prefix_lines,
        .split_suffix_start_line = shell.last_visible_transcript_split_suffix_start_line,
    }, shell.layout);
}

fn clampViewportSelectionToLayout(selection: ViewportSelection, layout: Layout) ViewportSelection {
    if (layout.rows == 0 or layout.content_bottom == 0) return selection;

    const max_row = @min(layout.content_bottom, layout.rows);
    var clamped = selection;
    if (clamped.top_row == 0) clamped.top_row = 1;
    if (clamped.top_row > max_row) clamped.top_row = max_row;
    if (clamped.bottom_row < clamped.top_row) clamped.bottom_row = clamped.top_row;
    if (clamped.bottom_row > max_row) clamped.bottom_row = max_row;
    if (clamped.last_visible_row > max_row) clamped.last_visible_row = max_row;
    if (clamped.last_visible_row != 0 and clamped.last_visible_row < clamped.top_row) clamped.last_visible_row = clamped.top_row;
    if (clamped.replaceable_start_row > max_row) clamped.replaceable_start_row = max_row;
    return clamped;
}

const InputCursorPlacement = struct {
    row: u16,
    col: u16,
};

fn pushSteeringRows(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    plan: PaintPlan,
    ctx: render_input.RenderContext,
    width: u16,
) !void {
    if (ctx.steering_messages.len == 0 or
        !plan.footer.banner_active or
        plan.footer.banner_rows == 0) return;

    const gap_rows: u16 = @intFromBool(plan.footer.banner_rows > 1);
    const steering_row_budget = plan.footer.banner_rows -| gap_rows;
    const layout = render_input.bannerLayout(
        ctx.steering_messages,
        width,
        ctx.steering_waits_for_boundary,
        steering_row_budget,
    );
    var painted: u16 = 0;
    if (layout.hidden_count) |hidden_count| {
        var count_buf: [render_input.hidden_count_buf_len]u8 = undefined;
        var count_rows = try input_presentation.composeSteeringMessageRows(
            alloc,
            render_input.hiddenCountText(&count_buf, hidden_count),
            width,
            1,
            ctx.steering_waits_for_boundary,
        );
        defer count_rows.deinit(alloc);
        for (count_rows.rows.items) |*row| {
            try pushFooterBandRow(alloc, frame, plan, plan.footer.banner +| painted, row);
            painted +|= 1;
        }
    }

    for (layout.shown, 0..) |message, index| {
        if (painted >= steering_row_budget) break;
        const row_limit = if (index == 0)
            layout.oldest_row_limit
        else
            render_input.max_steering_message_rows;
        var rows = try input_presentation.composeSteeringMessageRows(
            alloc,
            message,
            width,
            row_limit,
            ctx.steering_waits_for_boundary,
        );
        defer rows.deinit(alloc);
        for (rows.rows.items) |*row| {
            if (painted >= steering_row_budget) break;
            try pushFooterBandRow(
                alloc,
                frame,
                plan,
                plan.footer.banner +| painted,
                row,
            );
            painted +|= 1;
        }
    }

    if (painted < plan.footer.banner_rows) {
        var gap: std.ArrayList(u8) = .empty;
        try pushFooterBandRow(
            alloc,
            frame,
            plan,
            plan.footer.banner +| painted,
            &gap,
        );
    }
}

/// Whether the footer draws the sign-in picker or its key field, which the
/// hint row names. The picker shows when it is the menu block's top surface
/// (`composer_menu.Surface`), and the key field with the composer. A prompt
/// over either hides it here as it takes its keys (`modalPromptShows`).
fn signInOnScreen(input: FooterPlannerInput) input_presentation.SignInOnScreen {
    const shown = input.key_field_shows or (input.show_picker and input.picker_kind == .auth);
    return if (shown) .shown else .hidden;
}

pub fn composeFooterFrame(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    input: FooterPlannerInput,
    plan: PaintPlan,
) !footer_viewport.ComposedFooterFrame {
    const rows = plan.footer;
    const ctx = input.ctx;
    const approval_active = input.approval != null;
    const question_projection = if (!approval_active) ctx.question else null;
    const question_active = question_projection != null;
    const wait_card = if (!approval_active and !question_active) ctx.wait_card else null;
    const wait_card_active = wait_card != null;
    const compact_command_menu = if (!approval_active and !question_active and !wait_card_active)
        render_input.activeCompactCommandMenu(ctx)
    else
        null;
    const compact_command_active = compact_command_menu != null;

    if (approval_active) {
        if (input.approval.?.request.file) |file_request| {
            return composeFileApprovalFooterFrame(alloc, shell, input, plan, file_request);
        }
    }

    if (ctx.transcript_depth.active()) {
        return composeTranscriptViewerFooterFrame(alloc, shell, input, plan);
    }

    var frame = footer_viewport.ComposedFooterFrame{};
    errdefer frame.deinit(alloc);

    try pushSteeringRows(alloc, &frame, plan, ctx, shell.layout.cols);

    const needs_top_divider = !input.input_visible or input.composer_top_chrome_rows > 0;
    if (needs_top_divider) {
        var top_divider_row = try composeComposerTopDividerRow(alloc, shell.layout.cols);
        try pushFooterBandRow(alloc, &frame, plan, rows.top_divider, &top_divider_row);
    }

    const base_row = rows.input_base;
    var cursor_row: u16 = base_row;
    var cursor_col: u16 = 1;

    if (input.input_visible) {
        const standalone_selection: ?visual_layout.RawRange = if (ctx.input.edit_state.selectionRange()) |selection| .{
            .start = selection.start,
            .end = selection.end,
        } else null;
        const cursor = try composeAndPushVisibleInputRows(alloc, &frame, plan, base_row, input.input_summary, input.input_window, .{
            .input = ctx.input.edit_state.input.items,
            .cursor = ctx.input.edit_state.cursor,
            .terminal_cols = shell.layout.cols,
            .images = ctx.pending_images,
            .pasted_blocks = ctx.input.entities.pasted_blocks.items,
            .image_tokens = ctx.input.entities.image_tokens.items,
            .skill_tokens = ctx.input.entities.skill_tokens.items,
            .selection = standalone_selection,
        }, ctx.inline_completion_suffix);
        cursor_row = cursor.row;
        cursor_col = cursor.col;
    }

    if (approval_active or question_active or wait_card_active or compact_command_active or input.show_picker) {
        if (input.input_visible) {
            var picker_divider = try row_text.composeDividerRow(alloc, shell.layout.cols);
            try pushFooterBandRow(alloc, &frame, plan, rows.picker_divider, &picker_divider);
        }

        if (approval_active) {
            var approval_row_index: u16 = 0;
            while (approval_row_index < input.picker_rows) : (approval_row_index += 1) {
                var approval_row = try approval_ui.composeInlineApprovalPanelRow(
                    alloc,
                    input.approval.?,
                    shell.layout.cols,
                    shell.layout.rows,
                    approval_row_index,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + approval_row_index, &approval_row);
            }
        } else if (question_projection) |projection| {
            try pushQuestionPanelRows(alloc, &frame, plan, rows.picker_start, input.picker_rows, projection, shell.layout.cols);
        } else if (wait_card) |card| {
            var card_row_index: u16 = 0;
            while (card_row_index < input.picker_rows) : (card_row_index += 1) {
                var card_row = try wait_card_ui.composeRow(alloc, card, card_row_index, shell.layout.cols);
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + card_row_index, &card_row);
            }
        } else if (compact_command_menu) |menu| {
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try compact_command_menu_presentation.composeCompactCommandMenuRow(
                    alloc,
                    menu,
                    menu_row_index,
                    input.picker_rows,
                    shell.layout.cols,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .settings and ctx.settings_menu.active) {
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try settings_menu_presentation.composeSettingsMenuRow(
                    alloc,
                    ctx.settings_menu,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .mcp and ctx.mcp_host_menu.active()) {
            frame.loading_marker_visible = input.picker_rows > 0 and ctx.mcp_host_menu.showsLoading();
            // All at once, so a confirmation prepares its lines once a frame.
            const menu_rows = try mcp_host_menu_presentation.composeRows(
                alloc,
                ctx.mcp_host_menu,
                shell.layout.cols,
                input.picker_rows,
            );
            defer {
                for (menu_rows) |*menu_row| menu_row.deinit(alloc);
                alloc.free(menu_rows);
            }
            for (menu_rows, 0..) |*menu_row, menu_row_index| {
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + @as(u16, @intCast(menu_row_index)), menu_row);
            }
        } else if (experiment_build.included and input.picker_kind == .monitors and ctx.monitor_menu.active()) {
            const menu_rows = try monitor_menu_presentation.composeRows(
                alloc,
                ctx.monitor_menu,
                shell.layout.cols,
                input.picker_rows,
            );
            defer {
                for (menu_rows) |*menu_row| menu_row.deinit(alloc);
                alloc.free(menu_rows);
            }
            for (menu_rows, 0..) |*menu_row, menu_row_index| {
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + @as(u16, @intCast(menu_row_index)), menu_row);
            }
        } else if (input.picker_kind == .help and ctx.help_menu.active) {
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try help_menu_presentation.composeHelpMenuRow(
                    alloc,
                    ctx.help_menu,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .sessions and ctx.session_menu.active) {
            frame.loading_marker_visible = input.picker_rows > 0 and ctx.session_menu.showsOpening();
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try resume_menu_presentation.composeSessionMenuRow(
                    alloc,
                    ctx.session_menu,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .fork and ctx.fork_menu.active()) {
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try fork_menu_presentation.composeForkMenuRow(
                    alloc,
                    ctx.fork_menu,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .agents and ctx.agents_menu.active()) {
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try agents_menu_presentation.composeAgentsMenuRow(
                    alloc,
                    ctx.agents_menu,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .models and ctx.model_menu.active) {
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try model_menu_presentation.composeModelMenuRow(
                    alloc,
                    ctx.model_menu,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .effort and ctx.effort_menu.active) {
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try effort_menu_presentation.composeEffortMenuRow(
                    alloc,
                    ctx.effort_menu,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .usage and ctx.usage_menu.active) {
            try composeAndPushUsageMenuRows(alloc, &frame, plan, rows.picker_start, input.picker_rows, shell.layout.cols, ctx.usage_menu);
        } else if (input.picker_kind == .skills and ctx.skills_menu.active) {
            var prepared = try skills_menu_presentation.prepareInlineSkillsMenu(
                alloc,
                ctx.skills_menu,
                input.picker_rows,
            );
            defer prepared.deinit(alloc);
            var menu_row_index: u16 = 0;
            while (menu_row_index < prepared.rowCount()) : (menu_row_index += 1) {
                var menu_row = try skills_menu_presentation.composeSkillsMenuRow(
                    alloc,
                    prepared,
                    menu_row_index,
                    shell.layout.cols,
                );
                try pushFooterBandRow(
                    alloc,
                    &frame,
                    plan,
                    rows.picker_start + menu_row_index,
                    &menu_row,
                );
            }
        } else if (input.picker_kind == .auth and ctx.auth_picker.active) {
            var auth_row_index: u16 = 0;
            while (auth_row_index < input.picker_rows) : (auth_row_index += 1) {
                var auth_row = try picker_presentation.composeAuthPickerRow(
                    alloc,
                    ctx.auth_picker,
                    auth_row_index,
                    input.picker_rows,
                    shell.layout.cols,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + auth_row_index, &auth_row);
            }
            if (picker_presentation.authPickerQueryCursorColumn(ctx.auth_picker, shell.layout.cols)) |column| {
                cursor_row = rows.picker_start;
                cursor_col = column;
            }
        } else if (input.picker_kind == .slash) {
            const slash_prefix = input_presentation.slashInputPrefix(ctx.slash_registry, ctx.input.edit_state.input.items);
            const count = if (input.prepared_slash_menu) |prepared|
                prepared.resultCount()
            else
                picker_presentation.mixedSlashCompletionCount(ctx.slash_registry, slash_prefix, ctx.skills_menu.items);
            if (count > 0) {
                if (input.slash_menu_layout) |layout| {
                    const source: picker_presentation.SlashMenuFrame = if (input.prepared_slash_menu) |prepared|
                        .{ .prepared = prepared, .include_metadata = ctx.input.slash_menu_categories }
                    else
                        .{
                            .registry = ctx.slash_registry,
                            .prefix = slash_prefix,
                            .skills = ctx.skills_menu.items,
                            .include_metadata = ctx.input.slash_menu_categories,
                        };
                    const spec = source.spec(layout);
                    const menu_layout = menu_frame.prepare(spec, shell.layout.cols, layout.row_count);
                    var menu_row_index: u16 = 0;
                    while (menu_row_index < layout.row_count) : (menu_row_index += 1) {
                        var menu_row = try menu_frame.composePreparedRow(alloc, spec, menu_layout, menu_row_index);
                        try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
                    }
                } else {
                    const selected = input.picker_selection_index % count;
                    // An overflowing list gives its last row to `↓ N more`,
                    // as navigation counts it (`slashCompletionVisibleRows`).
                    const item_rows = list_window.visibleRowsWithMore(count, input.picker_rows);
                    const window_start = picker_presentation.updateEdgeScrollPickerWindowStart(input.picker_window_start, count, selected, item_rows);
                    const window = picker_presentation.edgeScrollPickerWindowFromStart(count, window_start, item_rows);
                    const command_width = picker_presentation.mixedSlashCompletionCommandColumnWidth(ctx.slash_registry, slash_prefix, ctx.skills_menu.items, window);
                    var row = rows.picker_start;
                    var match_idx = window.start;
                    while (match_idx < window.end) : (match_idx += 1) {
                        var slash_row = try picker_presentation.composeMixedSlashCompletionOptionRow(alloc, ctx.slash_registry, slash_prefix, ctx.skills_menu.items, match_idx, match_idx == selected, input.picker_start_col, command_width, shell.layout.cols);
                        try pushFooterBandRow(alloc, &frame, plan, row, &slash_row);
                        row += 1;
                    }
                    if (item_rows < input.picker_rows) {
                        var more_row = try picker_presentation.composeListMoreRow(alloc, input.picker_start_col, count - window.end, shell.layout.cols);
                        try pushFooterBandRow(alloc, &frame, plan, row, &more_row);
                    }
                }
            }
        } else if (paints_mention_list and input.picker_kind == .file and (input.file_picker_items.len > 0 or ctx.mention.headerRows(input.picker_rows) > 0 or ctx.mention.agentCount() > 0)) {
            try paintMentionList(alloc, &frame, plan, ctx, input, rows.picker_start, shell.layout.cols);
        } else if (input.picker_items.len > 0) {
            const selected = input.picker_selection_index % input.picker_items.len;
            const window_start = picker_presentation.updateEdgeScrollPickerWindowStart(input.picker_window_start, input.picker_items.len, selected, input.picker_rows);
            const window = picker_presentation.edgeScrollPickerWindowFromStart(input.picker_items.len, window_start, input.picker_rows);
            var row = rows.picker_start;
            const label_column_width = picker_presentation.annotatedLabelColumnWidth(input.picker_items, input.picker_annotations);
            for (input.picker_items[window.start..window.end], window.start..) |item, i| {
                const annotation = if (i < input.picker_annotations.len) input.picker_annotations[i] else "";
                var picker_row = try picker_presentation.composePickerOptionRowAnnotated(alloc, input.picker_kind, input.picker_start_col, item, annotation, label_column_width, i == selected, shell.layout.cols);
                try pushFooterBandRow(alloc, &frame, plan, row, &picker_row);
                row += 1;
            }
            const picker_end = rows.picker_start + input.picker_rows;
            if (input.picker_detail_lines.len > 0 and row < picker_end) {
                if (picker_end - row > input.picker_detail_lines.len) row += 1;
                for (input.picker_detail_lines) |detail| {
                    if (row >= picker_end) break;
                    var detail_row = try picker_presentation.composePickerDetailRow(alloc, input.picker_start_col, detail, shell.layout.cols);
                    try pushFooterBandRow(alloc, &frame, plan, row, &detail_row);
                    row += 1;
                }
            }
        } else if (input.picker_kind == .file) {
            const status = ctx.file_completion_status orelse picker_presentation.filePickerStatusLabel(input.picker_loading, input.picker_failed);
            const start_col = picker_presentation.filePickerStartColumn(input.picker_start_col, &.{}, status, shell.layout.cols);
            var status_row = try picker_presentation.composePickerOptionRow(alloc, .file, start_col, status, false, shell.layout.cols);
            try pushFooterBandRow(alloc, &frame, plan, rows.picker_start, &status_row);
        } else {
            var status_row = try picker_presentation.composePickerStatusRowWithProvider(alloc, input.picker_kind, ctx.model_picker_stage, ctx.provider_picker_stage, input.picker_loading, input.picker_failed, input.picker_start_col, shell.layout.cols);
            try pushFooterBandRow(alloc, &frame, plan, rows.picker_start, &status_row);
        }
    }

    const needs_bottom_divider = !input.input_visible or approval_active or question_active or wait_card_active or compact_command_active or input.show_picker;
    var bottom_row: std.ArrayList(u8) = if (needs_bottom_divider)
        try row_text.composeDividerRow(alloc, shell.layout.cols)
    else
        .empty;
    try pushFooterBandRow(alloc, &frame, plan, rows.bottom_divider, &bottom_row);

    var danger_status_visible = false;
    var hint_row_is_status_line = false;
    var hint_row = if (approval_active)
        try approval_ui.composeInlineApprovalHintRow(
            alloc,
            input.approval.?,
            shell.layout.cols,
        )
    else if (compact_command_menu) |menu|
        try input_presentation.composeCompactCommandMenuHintRow(alloc, shell.layout.cols, menu)
    else if (input.show_picker and input.picker_kind == .skills)
        try input_presentation.composeSkillsMenuHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, .{
            .has_items = ctx.skills_menu.itemCount() > 0,
            .can_tab = skill_runtime.skillMenuHasOtherSource(ctx.skills_menu.items, ctx.skills_menu.source_filter),
        })
    else if (input.show_picker and input.picker_kind == .settings)
        try input_presentation.composeSettingsMenuHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, ctx.settings_menu.models.active)
    else if (input.show_picker and input.picker_kind == .mcp and ctx.mcp_host_menu.active())
        try input_presentation.composeVariantHintRow(
            alloc,
            shell.layout.cols,
            ctx.ctrl_c_pending,
            mcp_host_menu_presentation.hintVariants(ctx.mcp_host_menu),
        )
    else if (input.show_picker and experiment_build.included and input.picker_kind == .monitors and ctx.monitor_menu.active())
        try input_presentation.composeVariantHintRow(
            alloc,
            shell.layout.cols,
            ctx.ctrl_c_pending,
            monitor_menu_presentation.hintVariants(ctx.monitor_menu),
        )
    else if (input.show_picker and input.picker_kind == .help)
        try input_presentation.composeHelpMenuHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending)
    else if (input.show_picker and input.picker_kind == .sessions and ctx.session_menu.folder_question != null)
        try input_presentation.composeVariantHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, &resume_menu_presentation.folder_question_hint_variants)
    else if (input.show_picker and input.picker_kind == .sessions and ctx.session_menu.selection_failure == .open_elsewhere)
        try input_presentation.composeVariantHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, &resume_menu_presentation.busy_row_hint_variants)
    else if (input.show_picker and input.picker_kind == .sessions)
        try input_presentation.composeResumeMenuHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending)
    else if (input.show_picker and input.picker_kind == .fork and ctx.fork_menu.question != null)
        try input_presentation.composeVariantHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, &fork_menu_presentation.question_hint_variants)
    else if (input.show_picker and input.picker_kind == .fork)
        try input_presentation.composeVariantHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, &fork_menu_presentation.list_hint_variants)
    else if (input.show_picker and input.picker_kind == .agents)
        try input_presentation.composeVariantHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, agents_menu_presentation.hintVariants(ctx.agents_menu))
    else if (input.show_picker and input.picker_kind == .models)
        try input_presentation.composeModelsMenuHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, .{
            .has_items = ctx.model_menu.load_state == .ready and ctx.model_menu.filteredItemCount() > 0,
            .can_tab = model_menu_presentation.hasOtherProvider(ctx.model_menu),
        })
    else if (input.show_picker and input.picker_kind == .effort)
        try input_presentation.composeEffortMenuHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending)
    else if (input.show_picker and input.picker_kind == .usage)
        try input_presentation.composeUsageMenuHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, ctx.usage_menu)
    else if (input.show_picker and input.picker_kind == .slash and input.slash_menu_layout != null)
        try input_presentation.composeSlashMenuHintRow(alloc, shell.layout.cols)
    else blk: {
        hint_row_is_status_line = true;
        danger_status_visible = input_presentation.dangerStatusText(
            approval_active,
            ctx,
            shell.layout.cols,
        ).len > 0;
        break :blk try input_presentation.composeHintRow(
            alloc,
            approval_active,
            ctx,
            signInOnScreen(input),
            shell.layout.cols,
        );
    };
    // The frame takes the row when it is pushed and leaves it empty, so this frees it only on an error before that.
    defer hint_row.deinit(alloc);
    frame.danger_status_visible = danger_status_visible;
    // An approval's keys and a pending Ctrl+C's quit cue keep their row: a note that has no room beside them waits.
    const keep_hint_row = approval_active or ctx.ctrl_c_pending;
    if (!hint_row_is_status_line) try input_presentation.addStatusNote(alloc, &hint_row, ctx, shell.layout.cols, keep_hint_row);
    try pushFooterBandRow(alloc, &frame, plan, rows.hint, &hint_row);

    if (input.input_visible) {
        frame.cursor = .{ .row = cursor_row, .col = cursor_col };
    } else {
        // Phone terminal apps scroll the view only far enough to keep the
        // cursor above the on-screen keyboard, so a hidden cursor waits on the
        // footer's last row to keep the whole prompt in view.
        frame.cursor = .{ .row = lastFooterRowOnScreen(rows, shell.layout.rows), .col = 1 };
        frame.cursor_visible = false;
    }
    return frame;
}

fn composeTranscriptViewerFooterFrame(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    input: FooterPlannerInput,
    plan: PaintPlan,
) !footer_viewport.ComposedFooterFrame {
    var frame = footer_viewport.ComposedFooterFrame{};
    errdefer frame.deinit(alloc);
    const width = shell.layout.cols;
    const navigation = switch (input.ctx.transcript_depth) {
        .full => if (shell.transcript_archive_failed)
            "couldn't load older history · pgup to retry · esc close"
        else if (shell.transcript_archive_damaged)
            // fx doctor names the session and the command that copies its
            // good turns; the scroll hint goes, as for a failed read, so it
            // fits 80 columns.
            "part of older history couldn't be read · " ++ doctor_areas.Area.command(.sessions) ++ " · esc close"
        else
            "esc close · pgup/pgdn scroll",
        .inline_mode => unreachable,
    };

    // The footer is the keys alone, on the bottom row, under the
    // transcript's own indent, gray, with no bar: the bar belongs to the
    // composer and to prompts. An armed Ctrl+C says so in their place.
    const keys = if (input.ctx.ctrl_c_pending) "press ctrl+c again to exit" else navigation;
    var keys_row: std.ArrayList(u8) = .empty;
    // The push takes the row or frees it, and leaves it empty either way.
    defer keys_row.deinit(alloc);
    if (width > 2) {
        try keys_row.appendSlice(alloc, "  ");
        try keys_row.appendSlice(alloc, ui_render.statusline_style);
        try row_text.appendSingleLineEllipsized(alloc, &keys_row, keys, width - 2);
        try keys_row.appendSlice(alloc, ui_render.reset_style);
    }
    // A status note says what happened to input the transcript did not
    // take, such as a key a hidden key field dropped, so it shows here too
    // (R3.8). An armed Ctrl+C keeps its row.
    try input_presentation.addStatusNote(alloc, &keys_row, input.ctx, width, input.ctx.ctrl_c_pending);
    try pushFooterBandRow(
        alloc,
        &frame,
        plan,
        plan.footer.hint,
        &keys_row,
    );

    frame.cursor = .{ .row = plan.footer.hint, .col = 1 };
    frame.cursor_visible = false;
    return frame;
}

fn composeComposerTopDividerRow(
    alloc: Allocator,
    width: u16,
) !std.ArrayList(u8) {
    return row_text.composeDividerRow(alloc, width);
}

fn composeAndPushVisibleInputRows(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    plan: PaintPlan,
    base_row: u16,
    summary: visual_layout.Summary,
    window: visual_layout.VisibleWindow,
    source: visual_layout.Source,
    inline_completion_suffix: []const u8,
) !InputCursorPlacement {
    const visible_count_u16: u16 = @intCast(@min(window.row_count, std.math.maxInt(u16)));
    var placement = InputCursorPlacement{ .row = base_row, .col = visual_layout.terminalColumn(summary.cursor, source.terminal_cols) };
    if (summary.cursor.row_index >= window.first_row and summary.cursor.row_index < window.first_row + window.row_count) {
        const cursor_index: u16 = @intCast(summary.cursor.row_index - window.first_row);
        placement.row = base_row - (visible_count_u16 - 1 - cursor_index);
    }

    var rows = try input_presentation.composeVisibleInputRows(alloc, source, window);
    defer rows.deinit(alloc);
    if (inline_completion_suffix.len > 0 and
        summary.cursor.row_index >= window.first_row and
        summary.cursor.row_index < window.first_row + window.row_count)
    {
        const cursor_index = summary.cursor.row_index - window.first_row;
        try input_presentation.appendInlineCompletionSuffix(
            alloc,
            &rows.rows.items[cursor_index],
            source.terminal_cols,
            inline_completion_suffix,
        );
    }

    var line_idx: u16 = 0;
    for (rows.rows.items) |*input_row| {
        const row = base_row - (visible_count_u16 - 1 - line_idx);
        try pushFooterBandRow(alloc, frame, plan, row, input_row);
        line_idx += 1;
    }
    return placement;
}

fn composeAndPushUsageMenuRows(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    plan: PaintPlan,
    picker_start: u16,
    picker_rows: u16,
    cols: u16,
    usage_menu: usage_presentation.Projection,
) !void {
    var menu_row_index: u16 = 0;
    while (menu_row_index < picker_rows) : (menu_row_index += 1) {
        var menu_row = try usage_presentation.composeRow(alloc, usage_menu, menu_row_index, picker_rows, cols);
        try pushFooterBandRow(alloc, frame, plan, picker_start + menu_row_index, &menu_row);
    }
}

/// Paints the `@` list: its tabs, a blank row, then two cells in, agent rows
/// above the file rows, the file rows with their status line, and agent rows
/// below them. Every agent row shares one set of columns. The file rows get
/// what the rest leaves (`mentionFileRows`), which keyboard navigation
/// scrolls too.
/// The browser host has no file index (`src/core/hosts/runtime_profile.zig`
/// `wasm`), so its `@` list never opens and the list's painting is left out.
const paints_mention_list = !builtin.target.cpu.arch.isWasm();

fn paintMentionList(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    plan: PaintPlan,
    ctx: anytype,
    input: anytype,
    picker_start: u16,
    cols: u16,
) !void {
    const mention = ctx.mention;
    const picker_end = picker_start + input.picker_rows;
    const header_rows = mention.headerRows(input.picker_rows);
    const columns = picker_presentation.agentColumns(&.{ mention.agents_before, mention.agents_after });
    const shows_files = mention.filter.showsFiles();
    const status = ctx.file_completion_status;
    const items = input.file_picker_items;

    // The file rows' window, the status or notice row shown, and so the
    // column the whole list starts in, which moves left only as far as its
    // widest visible row needs (`mentionStartColumn`).
    const file_rows = picker_presentation.mentionFileRows(input.picker_rows, status != null, mention);
    const selected_file = if (items.len > 0) input.picker_selection_index % items.len else 0;
    const file_window = picker_presentation.edgeScrollPickerWindowFromStart(
        items.len,
        picker_presentation.updateEdgeScrollPickerWindowStart(input.picker_window_start, items.len, selected_file, file_rows),
        file_rows,
    );
    const visible_files: []const file_index.SearchResult = if (shows_files) items[file_window.start..file_window.end] else &.{};
    const status_row: ?[]const u8 = if (!shows_files)
        mention.agents_notice
    else if (items.len == 0)
        status orelse picker_presentation.filePickerStatusLabel(input.picker_loading, input.picker_failed)
    else if (picker_presentation.mentionShowsStatus(input.picker_rows - header_rows, status != null))
        status
    else
        null;
    const start_col = picker_presentation.mentionStartColumn(input.picker_start_col, visible_files, status_row, picker_presentation.agentRowCells(columns), header_rows > 0, cols);
    // Results sit two cells right of the tabs, unless the row is too narrow
    // or the list has no room for its tabs.
    const content_col = if (header_rows > 0) picker_presentation.mentionContentCol(start_col, cols) else start_col;

    var row = picker_start;
    if (header_rows > 0) {
        var tabs_row = try picker_presentation.composeMentionTabsRow(alloc, start_col, mention.filter, cols);
        try pushFooterBandRow(alloc, frame, plan, row, &tabs_row);
        row += 1;
    }
    if (header_rows > 1) {
        // One blank row under the tabs, as the sessions menu leaves under
        // its header; `mentionFileRows` counts it.
        var blank_row: std.ArrayList(u8) = .empty;
        try pushFooterBandRow(alloc, frame, plan, row, &blank_row);
        row += 1;
    }
    if (!shows_files) {
        if (mention.agents_notice) |notice| {
            if (row < picker_end) {
                var notice_row = try picker_presentation.composePickerOptionRow(alloc, .file, content_col, notice, false, cols);
                try pushFooterBandRow(alloc, frame, plan, row, &notice_row);
            }
            return;
        }
        const visible: usize = picker_end - row;
        const selected = mention.agent_selected orelse 0;
        const window_start = picker_presentation.updateEdgeScrollPickerWindowStart(0, mention.agents_before.len, selected, @intCast(visible));
        const window = picker_presentation.edgeScrollPickerWindowFromStart(mention.agents_before.len, window_start, @intCast(visible));
        for (mention.agents_before[window.start..window.end], window.start..) |agent, place| {
            var agent_row = try picker_presentation.composeAgentPickerOptionRow(alloc, content_col, agent, columns, mention.agent_selected == place, cols);
            try pushFooterBandRow(alloc, frame, plan, row, &agent_row);
            row += 1;
        }
        return;
    }
    for (mention.agents_before, 0..) |agent, place| {
        if (row >= picker_end) return;
        var agent_row = try picker_presentation.composeAgentPickerOptionRow(alloc, content_col, agent, columns, mention.agent_selected == place, cols);
        try pushFooterBandRow(alloc, frame, plan, row, &agent_row);
        row += 1;
    }
    if (status_row) |text| {
        if (row < picker_end) {
            var shown_status = try picker_presentation.composePickerOptionRow(alloc, .file, content_col, text, false, cols);
            try pushFooterBandRow(alloc, frame, plan, row, &shown_status);
            row += 1;
        }
    }
    for (visible_files, file_window.start..) |item, i| {
        if (row >= picker_end) break;
        var picker_row = try picker_presentation.composeFilePickerOptionRow(alloc, content_col, item, ctx.file_completion_has_selection and i == selected_file, cols);
        try pushFooterBandRow(alloc, frame, plan, row, &picker_row);
        row += 1;
    }
    for (mention.agents_after, mention.agents_before.len..) |agent, place| {
        if (row >= picker_end) return;
        var agent_row = try picker_presentation.composeAgentPickerOptionRow(alloc, content_col, agent, columns, mention.agent_selected == place, cols);
        try pushFooterBandRow(alloc, frame, plan, row, &agent_row);
        row += 1;
    }
}

fn pushFooterBandRow(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    plan: PaintPlan,
    row: u16,
    text: *std.ArrayList(u8),
) !void {
    if (!plan.footer_band.isEmpty() and !plan.footer_band.containsRow(row)) {
        text.deinit(alloc);
        text.* = .empty;
        return;
    }
    try frame.pushComposedRow(alloc, row, text);
}

fn composeFileApprovalFooterFrame(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    input: FooterPlannerInput,
    plan: PaintPlan,
    request: permission_request.FileApprovalRequest,
) !footer_viewport.ComposedFooterFrame {
    var frame = footer_viewport.ComposedFooterFrame{};
    errdefer frame.deinit(alloc);

    try pushSteeringRows(alloc, &frame, plan, input.ctx, shell.layout.cols);

    const profile_top = plan.footer.top_divider;
    const allocated_rows = plan.footer.hint - profile_top + 1;
    const projection = approval_ui.projectFileApproval(request, input.approval.?.choice_index, shell.layout.cols, allocated_rows);
    for (projection.slice(), 0..) |kind, row_index| {
        var row = try approval_ui.composeFileApprovalRow(
            alloc,
            request,
            &projection,
            input.approval.?.choice_index,
            input.approval,
            shell.layout.cols,
            kind,
        );
        try pushFooterBandRow(alloc, &frame, plan, profile_top + @as(u16, @intCast(row_index)), &row);
    }

    frame.cursor = .{ .row = plan.footer.hint, .col = 1 };
    frame.cursor_visible = false;
    return frame;
}

fn pushQuestionPanelRows(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    plan: PaintPlan,
    start_row: u16,
    row_count: u16,
    projection: question_state.Projection,
    width: u16,
) !void {
    const text = try question_ui.composeQuestionPanelText(alloc, projection, width, row_count);
    defer alloc.free(text);

    var line_start: usize = 0;
    var row_index: u16 = 0;
    while (row_index < row_count) : (row_index += 1) {
        const line = question_ui.nextPanelLine(text, &line_start);
        var row: std.ArrayList(u8) = .empty;
        // The push takes the row or frees it, and leaves it empty either way.
        defer row.deinit(alloc);
        try row_text.appendClipped(alloc, &row, line, width);
        try row.appendSlice(alloc, ui_render.reset_style);
        try pushFooterBandRow(alloc, frame, plan, start_row + row_index, &row);
    }
}

fn testContext(input: *const InputRuntime) render_input.RenderContext {
    return .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = input,
    };
}

fn expectRowBackground(row_bytes: []const u8, width: u16, expected_bg: vt_emulator.Color) !void {
    var grid = try vt_emulator.Grid.init(std.testing.allocator, width, 2);
    defer grid.deinit();
    try grid.feed(row_bytes);

    var col: u16 = 1;
    while (col <= width) : (col += 1) {
        const cell = grid.cellAt(1, col) orelse return error.TestUnexpectedResult;
        try std.testing.expect(cell.style.bg.eql(expected_bg));
    }
}

fn expectFrameRowBackground(frame: *const footer_viewport.ComposedFooterFrame, row_number: u16, width: u16, expected_bg: vt_emulator.Color) !void {
    for (frame.rows.items) |row| {
        if (row.row == row_number) {
            try expectRowBackground(row.text.items, width, expected_bg);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

fn expectFrameRowDefaultBackground(frame: *const footer_viewport.ComposedFooterFrame, row_number: u16, width: u16) !void {
    try expectFrameRowBackground(frame, row_number, width, .default);
}

fn expectFrameRowTextTrimmed(frame: *const footer_viewport.ComposedFooterFrame, row_number: u16, width: u16, expected: []const u8) !void {
    for (frame.rows.items) |row| {
        if (row.row == row_number) {
            var grid = try vt_emulator.Grid.init(std.testing.allocator, width, 1);
            defer grid.deinit();
            try grid.feed(row.text.items);

            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(std.testing.allocator);
            try grid.rowTextTrimmed(1, &text);
            try std.testing.expectEqualStrings(expected, text.items);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

fn expectFrameRowContains(frame: *const footer_viewport.ComposedFooterFrame, row_number: u16, width: u16, expected: []const u8) !void {
    for (frame.rows.items) |row| {
        if (row.row == row_number) {
            var grid = try vt_emulator.Grid.init(std.testing.allocator, width, 1);
            defer grid.deinit();
            try grid.feed(row.text.items);

            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(std.testing.allocator);
            try grid.rowTextTrimmed(1, &text);
            try std.testing.expect(std.mem.find(u8, text.items, expected) != null);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

fn expectFrameCellForeground(frame: *const footer_viewport.ComposedFooterFrame, row_number: u16, width: u16, col: u16, expected: vt_emulator.Color) !void {
    for (frame.rows.items) |row| {
        if (row.row == row_number) {
            var grid = try vt_emulator.Grid.init(std.testing.allocator, width, 1);
            defer grid.deinit();
            try grid.feed(row.text.items);

            const cell = grid.cellAt(1, col) orelse return error.TestUnexpectedResult;
            try std.testing.expect(cell.style.fg.eql(expected));
            return;
        }
    }
    return error.TestUnexpectedResult;
}

/// The cell at `col` holds `codepoint` with no style at all, so a color,
/// attribute, or link that leaks onto plain text fails, not only a wrong
/// foreground.
fn expectFrameCellPlain(frame: *const footer_viewport.ComposedFooterFrame, row_number: u16, width: u16, col: u16, codepoint: u21) !void {
    for (frame.rows.items) |row| {
        if (row.row == row_number) {
            var grid = try vt_emulator.Grid.init(std.testing.allocator, width, 1);
            defer grid.deinit();
            try grid.feed(row.text.items);

            const cell = grid.cellAt(1, col) orelse return error.TestUnexpectedResult;
            try std.testing.expect(cell.codepoint == codepoint and cell.style.eql(.{}));
            return;
        }
    }
    return error.TestUnexpectedResult;
}

/// The `@` list painted at `cols` columns with `mention` beside two file
/// rows, every picker row fed into one VT grid as the terminal draws it.
const MentionListPaint = struct {
    grid: vt_emulator.Grid,
    rows: u16,

    fn deinit(self: *MentionListPaint) void {
        self.grid.deinit();
    }

    fn text(self: MentionListPaint, row: u16, out: *std.ArrayList(u8)) !void {
        out.clearRetainingCapacity();
        try self.grid.rowTextTrimmed(row, out);
    }

    fn cell(self: MentionListPaint, row: u16, col: u16) !vt_emulator.Cell {
        return self.grid.cellAt(row, col) orelse error.TestUnexpectedResult;
    }

    /// The first column of `needle`'s first codepoint on `row`, 1-based.
    fn colOf(self: MentionListPaint, row: u16, needle: u21) ?u16 {
        var col: u16 = 1;
        while (col <= self.grid.cols) : (col += 1) {
            const at = self.grid.cellAt(row, col) orelse return null;
            if (at.codepoint == needle) return col;
        }
        return null;
    }
};

fn paintMentionListForTest(
    cols: u16,
    mention: picker_presentation.MentionRows,
    file_selected: bool,
) !MentionListPaint {
    return paintMentionListSized(cols, 8, mention, file_selected, true);
}

/// As `paintMentionListForTest`, in a list of `picker_rows` rows, with or
/// without its file rows.
fn paintMentionListSized(
    cols: u16,
    picker_rows: u16,
    mention: picker_presentation.MentionRows,
    file_selected: bool,
    with_files: bool,
) !MentionListPaint {
    return paintMentionListAt(cols, 3, picker_rows, mention, file_selected, with_files);
}

/// As `paintMentionListSized`, under an `@` at `anchor_col`.
fn paintMentionListAt(
    cols: u16,
    anchor_col: u16,
    picker_rows: u16,
    mention: picker_presentation.MentionRows,
    file_selected: bool,
    with_files: bool,
) !MentionListPaint {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = armedMenuShell(cols);
    defer shell.deinit(alloc);
    const file_items = [_]file_index.SearchResult{
        .{ .path = "notes.md", .kind = .file, .matched_spans = &.{} },
        .{ .path = "src/main.zig", .kind = .file, .matched_spans = &.{} },
    };
    var ctx = testContext(&input);
    ctx.mention = mention;
    ctx.file_completion_has_selection = file_selected;
    const planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = true,
        .picker_rows = picker_rows,
        .banner_active = false,
        .show_picker = true,
        .picker_kind = .file,
        .picker_start_col = anchor_col,
        .file_picker_items = if (with_files) &file_items else &.{},
        .picker_selection_index = 0,
    };
    const frame_plan = planFooterPaint(&shell, planner_input);
    try frame_plan.paint.validate();
    var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
    defer frame.deinit(alloc);

    var grid = try vt_emulator.Grid.init(alloc, cols, picker_rows);
    errdefer grid.deinit();
    const first = frame_plan.paint.footer.picker_start;
    for (frame.rows.items) |row| {
        if (row.row < first or row.row >= first + picker_rows) continue;
        var move_buf: [16]u8 = undefined;
        try grid.feed(try std.mem.print(&move_buf, "\x1b[{d};1H", .{row.row - first + 1}));
        try grid.feed(row.text.items);
    }
    return .{ .grid = grid, .rows = picker_rows };
}

const mention_test_agents = [_]mention_picker.AgentRow{
    .{ .child_id = "c1", .mention = "reviewer", .relation = .child, .state = "working", .purpose = "Review the parser" },
    .{ .child_id = "c2", .mention = "評価", .relation = .child, .state = "needs approval", .purpose = "Check 漢字" },
    .{ .child_id = "c3", .mention = "e\u{301}cole", .relation = .sibling, .state = "idle" },
};

const dim_fg: vt_emulator.Color = .{ .indexed = 245 };
const bright_fg: vt_emulator.Color = .{ .indexed = 255 };

fn expectSelectedCell(at: vt_emulator.Cell) !void {
    try std.testing.expect(at.style.flags.bold);
    try std.testing.expect(at.style.fg.eql(bright_fg));
    try std.testing.expect(at.style.bg.eql(.default));
}

fn expectDimCell(at: vt_emulator.Cell, bold: bool) !void {
    try std.testing.expectEqual(bold, at.style.flags.bold);
    try std.testing.expect(at.style.fg.eql(dim_fg));
    try std.testing.expect(at.style.bg.eql(.default));
}

test "subagent mention list: one blank row under the tabs, then every result two cells in, as the sessions menu draws its rows" {
    const alloc = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    {
        var paint = try paintMentionListSized(60, 8, .{ .agents_before = mention_test_agents[0..1], .agent_selected = 0 }, false, true);
        defer paint.deinit();
        try paint.text(1, &line);
        try std.testing.expectEqualStrings("  [All]  Agents  Files", line.items);
        try paint.text(2, &line);
        try std.testing.expectEqualStrings("", line.items);
        try paint.text(3, &line);
        try std.testing.expectEqualStrings("    ∴ reviewer  agent  working  Review the parser", line.items);
        try std.testing.expectEqual(@as(?u16, 5), paint.colOf(3, 0x2234));
        try paint.text(4, &line);
        try std.testing.expectEqualStrings("    notes.md", line.items);
        try paint.text(5, &line);
        try std.testing.expectEqualStrings("    src/main.zig", line.items);
    }
    {
        // The Agents tab's notice and the file list's loading line sit in
        // the same place as results.
        var paint = try paintMentionListSized(60, 8, .{ .filter = .agents, .agents_notice = "No subagents in this conversation" }, false, true);
        defer paint.deinit();
        try paint.text(2, &line);
        try std.testing.expectEqualStrings("", line.items);
        try paint.text(3, &line);
        try std.testing.expectEqualStrings("    No subagents in this conversation", line.items);
    }
    {
        var paint = try paintMentionListSized(60, 8, .{ .agents_before = mention_test_agents[0..1] }, false, false);
        defer paint.deinit();
        try paint.text(3, &line);
        try std.testing.expectEqualStrings("    ∴ reviewer  agent  working  Review the parser", line.items);
        try paint.text(4, &line);
        try std.testing.expect(std.mem.startsWith(u8, line.items, "    ") and line.items.len > 4);
    }
}

test "subagent mention list: a short list drops the blank row before a result, and the file window counts both" {
    const alloc = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    const mention: picker_presentation.MentionRows = .{};
    // Tabs, the blank row, and the rest for results; under three rows the
    // blank row would leave no result, so it goes first, then the tabs.
    try std.testing.expectEqual(@as(u16, 2), mention.headerRows(8));
    try std.testing.expectEqual(@as(u16, 2), mention.headerRows(3));
    try std.testing.expectEqual(@as(u16, 1), mention.headerRows(2));
    try std.testing.expectEqual(@as(u16, 0), mention.headerRows(1));
    try std.testing.expectEqual(@as(u16, 6), picker_presentation.mentionFileRows(8, false, mention));
    try std.testing.expectEqual(@as(u16, 1), picker_presentation.mentionFileRows(3, false, mention));
    try std.testing.expectEqual(@as(u16, 1), picker_presentation.mentionFileRows(2, false, mention));
    {
        var paint = try paintMentionListSized(60, 3, .{}, true, true);
        defer paint.deinit();
        try paint.text(1, &line);
        try std.testing.expectEqualStrings("  [All]  Agents  Files", line.items);
        try paint.text(2, &line);
        try std.testing.expectEqualStrings("", line.items);
        try paint.text(3, &line);
        try std.testing.expectEqualStrings("    notes.md", line.items);
    }
    {
        var paint = try paintMentionListSized(60, 2, .{}, true, true);
        defer paint.deinit();
        try paint.text(1, &line);
        try std.testing.expectEqualStrings("  [All]  Agents  Files", line.items);
        try paint.text(2, &line);
        try std.testing.expectEqualStrings("    notes.md", line.items);
    }
}

test "subagent mention list: under an @ near the right edge the whole list moves left as far as its widest row needs, and no further" {
    const alloc = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    {
        // `∴ reviewer  agent  working` takes 26 cells: from an `@` at
        // column 28 of 40 it would be cut, so the list starts at column 15.
        var paint = try paintMentionListAt(40, 28, 8, .{ .agents_before = mention_test_agents[0..1] }, false, true);
        defer paint.deinit();
        try std.testing.expectEqual(@as(?u16, 15), paint.colOf(1, '['));
        try std.testing.expectEqual(@as(?u16, 15), paint.colOf(3, 0x2234));
        try std.testing.expectEqual(@as(u21, 'n'), (try paint.cell(4, 15)).codepoint);
    }
    {
        // Everything fits under the `@`: the list stays there.
        var paint = try paintMentionListAt(80, 10, 8, .{ .agents_before = mention_test_agents[0..1] }, false, true);
        defer paint.deinit();
        try std.testing.expectEqual(@as(?u16, 10), paint.colOf(1, '['));
        try std.testing.expectEqual(@as(?u16, 12), paint.colOf(3, 0x2234));
    }
}

test "subagent mention list: a very narrow list keeps results under the tabs instead of indenting them off the edge" {
    const alloc = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    // Eight cells: the list moves to the left edge, as file rows do when
    // they would be cut, and keeps no indent.
    var paint = try paintMentionListSized(8, 4, .{ .agents_before = mention_test_agents[0..1] }, false, true);
    defer paint.deinit();
    try paint.text(1, &line);
    try std.testing.expectEqualStrings("[All]  A", line.items);
    try paint.text(3, &line);
    try std.testing.expectEqualStrings("∴ review", line.items);
    try paint.text(4, &line);
    try std.testing.expectEqualStrings("notes.md", line.items);
}

test "subagent mention list: tabs across the top name All, Agents, and Files, the active one bold in brackets" {
    const alloc = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    const cases = [_]struct { filter: mention_picker.Filter, text: []const u8, active_col: u16, inactive_col: u16 }{
        .{ .filter = .all, .text = "  [All]  Agents  Files", .active_col = 4, .inactive_col = 10 },
        .{ .filter = .agents, .text = "  All  [Agents]  Files", .active_col = 8, .inactive_col = 3 },
        .{ .filter = .files, .text = "  All  Agents  [Files]", .active_col = 17, .inactive_col = 8 },
        // Back to All, as Shift+Tab from Agents or Tab from Files leaves it.
        .{ .filter = .all, .text = "  [All]  Agents  Files", .active_col = 4, .inactive_col = 18 },
    };
    for (cases) |case| {
        var paint = try paintMentionListForTest(60, .{ .agents_before = mention_test_agents[0..1], .filter = case.filter }, true);
        defer paint.deinit();
        try paint.text(1, &line);
        try std.testing.expectEqualStrings(case.text, line.items);
        try expectSelectedCell(try paint.cell(1, case.active_col));
        try expectDimCell(try paint.cell(1, case.inactive_col), false);
    }
}

test "subagent mention list: a selected agent or file is bold in the highlight color with no fill, and the rest stay dim" {
    const alloc = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    {
        var paint = try paintMentionListForTest(60, .{ .agents_before = mention_test_agents[0..2], .agent_selected = 0 }, false);
        defer paint.deinit();
        // Row 1 is the tabs and row 2 blank; rows 3 and 4 the agents, then
        // the files, all from column 5.
        var col: u16 = 5;
        while (col <= 42) : (col += 1) {
            const at = try paint.cell(3, col);
            if (at.codepoint == ' ') {
                try std.testing.expect(at.style.bg.eql(.default));
                continue;
            }
            try expectSelectedCell(at);
        }
        // An unselected agent: a bold, gray icon and a dim row.
        try std.testing.expectEqual(@as(u21, 0x2234), (try paint.cell(4, 5)).codepoint);
        try expectDimCell(try paint.cell(4, 5), true);
        try expectDimCell(try paint.cell(4, 7), false);
        try paint.text(5, &line);
        try std.testing.expectEqualStrings("    notes.md", line.items);
        try expectDimCell(try paint.cell(5, 5), false);
    }
    {
        var paint = try paintMentionListForTest(60, .{ .agents_before = mention_test_agents[0..1] }, true);
        defer paint.deinit();
        try expectDimCell(try paint.cell(3, 7), false);
        try expectSelectedCell(try paint.cell(4, 5));
        try expectSelectedCell(try paint.cell(4, 12));
        try expectDimCell(try paint.cell(5, 5), false);
    }
}

test "subagent mention list: agent rows line up their name, kind, state, and detail in display columns" {
    const alloc = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    var paint = try paintMentionListForTest(60, .{ .agents_before = &mention_test_agents }, false);
    defer paint.deinit();
    const expected = [_][]const u8{
        "    ∴ reviewer  agent  working         Review the parser",
        "    ∴ 評価      agent  needs approval  Check 漢字",
        "    ∴ e\u{301}cole     agent  idle",
    };
    for (expected, 3..) |want, row| {
        try paint.text(@intCast(row), &line);
        try std.testing.expectEqualStrings(want, line.items);
        // The same cells hold the icon, the kind, and the state on each row.
        try std.testing.expectEqual(@as(?u16, 5), paint.colOf(@intCast(row), 0x2234));
        try std.testing.expectEqual(@as(u21, 'a'), (try paint.cell(@intCast(row), 17)).codepoint);
        try std.testing.expectEqual(@as(u21, 'g'), (try paint.cell(@intCast(row), 18)).codepoint);
    }
    try std.testing.expectEqual(@as(u21, 'w'), (try paint.cell(3, 24)).codepoint);
    try std.testing.expectEqual(@as(u21, 'n'), (try paint.cell(4, 24)).codepoint);
    try std.testing.expectEqual(@as(u21, 'i'), (try paint.cell(5, 24)).codepoint);
    try std.testing.expectEqual(@as(u21, 'R'), (try paint.cell(3, 40)).codepoint);
    try std.testing.expectEqual(@as(u21, 'C'), (try paint.cell(4, 40)).codepoint);
}

test "subagent mention list: agent rows name the agent without the @ that picking it inserts, the parent row too" {
    const alloc = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    const rows = [_]mention_picker.AgentRow{
        .{ .child_id = "c1", .mention = "reviewer", .relation = .sibling, .state = "idle" },
        .{ .child_id = "root", .mention = "parent", .relation = .parent, .state = "working" },
    };
    var paint = try paintMentionListForTest(60, .{ .agents_before = &rows }, false);
    defer paint.deinit();
    try paint.text(3, &line);
    try std.testing.expectEqualStrings("    ∴ reviewer  agent  idle", line.items);
    try paint.text(4, &line);
    try std.testing.expectEqualStrings("    ∴ parent    agent  working", line.items);
    try std.testing.expect(paint.colOf(3, '@') == null and paint.colOf(4, '@') == null);
}

test "subagent mention list: a narrow list cuts agent rows at the edge, never half a wide character, and leaks no style" {
    const alloc = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    {
        // Too narrow to indent, and the agent row up to its state would be
        // cut under the `@`: the list moves left until it fits, tabs and
        // results together, one blank row below the tabs.
        var paint = try paintMentionListForTest(26, .{ .agents_before = mention_test_agents[0..1], .agent_selected = 0 }, false);
        defer paint.deinit();
        try paint.text(1, &line);
        try std.testing.expectEqualStrings("[All]  Agents  Files", line.items);
        try paint.text(2, &line);
        try std.testing.expectEqualStrings("", line.items);
        try paint.text(3, &line);
        try std.testing.expectEqualStrings("∴ reviewer  agent  working", line.items);
        // Nothing wrapped onto the next row, which is the first file.
        try paint.text(4, &line);
        try std.testing.expectEqualStrings("notes.md", line.items);
        try expectDimCell(try paint.cell(4, 1), false);
    }
    {
        // "Check " ends at column 39, and 漢 would need 40 and 41.
        var paint = try paintMentionListForTest(40, .{ .agents_before = mention_test_agents[1..2] }, false);
        defer paint.deinit();
        try paint.text(3, &line);
        try std.testing.expectEqualStrings("  ∴ 評価  agent  needs approval  Check", line.items);
    }
}

test "transcript viewer footer is its keys alone on one row" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 80,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
            .divider_bottom_row = 11,
            .hint_row = 12,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 8,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);
    var ctx = testContext(&input);
    ctx.transcript_depth = .full;
    var planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = false,
        .composer_top_chrome_rows = 0,
        .picker_rows = 0,
        .banner_active = false,
        .allocated_rows = footer_layout.transcript_viewer_rows,
    };
    const frame_plan = planFooterPaint(&shell, planner_input);
    try std.testing.expectEqual(@as(u16, 1), frame_plan.paint.footer.total_rows);
    var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
    defer frame.deinit(alloc);

    // The keys take the status row's place; the mode and model stay off it.
    try std.testing.expectEqual(@as(usize, 1), frame.rows.items.len);
    try expectFrameRowTextTrimmed(
        &frame,
        frame_plan.paint.footer.hint,
        shell.layout.cols,
        "  esc close · pgup/pgdn scroll",
    );
    try std.testing.expect(!frame.cursor_visible);

    // An armed Ctrl+C says so on that row instead.
    planner_input.ctx.ctrl_c_pending = true;
    const armed_plan = planFooterPaint(&shell, planner_input);
    var armed_frame = try composeFooterFrame(alloc, &shell, planner_input, armed_plan.paint);
    defer armed_frame.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), armed_frame.rows.items.len);
    try expectFrameRowTextTrimmed(
        &armed_frame,
        armed_plan.paint.footer.hint,
        shell.layout.cols,
        "  press ctrl+c again to exit",
    );
}

test "transcript viewer footer shows the status note beside its keys" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 80,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
            .divider_bottom_row = 11,
            .hint_row = 12,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 8,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);
    var ctx = testContext(&input);
    ctx.transcript_depth = .full;
    ctx.status_note = "typing not added while a sign-in field is open";
    var planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = false,
        .composer_top_chrome_rows = 0,
        .picker_rows = 0,
        .banner_active = false,
        .allocated_rows = footer_layout.transcript_viewer_rows,
    };
    const frame_plan = planFooterPaint(&shell, planner_input);
    var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
    defer frame.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), frame.rows.items.len);
    try expectFrameRowTextTrimmed(
        &frame,
        frame_plan.paint.footer.hint,
        shell.layout.cols,
        "  esc close · pgup/pgdn scroll    typing not added while a sign-in field is open",
    );
    try std.testing.expect(std.mem.find(u8, frame.rows.items[0].text.items, ui_render.red_style) == null);

    // A note that warns is red, as on the composer's hint row.
    planner_input.ctx.status_note = "Failed to copy to clipboard.";
    planner_input.ctx.status_note_warns = true;
    const warn_plan = planFooterPaint(&shell, planner_input);
    var warn_frame = try composeFooterFrame(alloc, &shell, planner_input, warn_plan.paint);
    defer warn_frame.deinit(alloc);
    try expectFrameRowTextTrimmed(
        &warn_frame,
        warn_plan.paint.footer.hint,
        shell.layout.cols,
        "  esc close · pgup/pgdn scroll                      Failed to copy to clipboard.",
    );
    try std.testing.expect(std.mem.find(u8, warn_frame.rows.items[0].text.items, ui_render.red_style) != null);

    // An armed Ctrl+C shows the note beside its prompt.
    planner_input.ctx.status_note = "typing not added while a sign-in field is open";
    planner_input.ctx.status_note_warns = false;
    planner_input.ctx.ctrl_c_pending = true;
    const armed_plan = planFooterPaint(&shell, planner_input);
    var armed_frame = try composeFooterFrame(alloc, &shell, planner_input, armed_plan.paint);
    defer armed_frame.deinit(alloc);
    try expectFrameRowTextTrimmed(
        &armed_frame,
        armed_plan.paint.footer.hint,
        shell.layout.cols,
        "  press ctrl+c again to exit      typing not added while a sign-in field is open",
    );

    // On a narrow terminal the note takes the keys' place for its few
    // seconds, but an armed Ctrl+C keeps its row.
    shell.layout.cols = 40;
    planner_input.ctx.ctrl_c_pending = false;
    const narrow_plan = planFooterPaint(&shell, planner_input);
    var narrow_frame = try composeFooterFrame(alloc, &shell, planner_input, narrow_plan.paint);
    defer narrow_frame.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), narrow_frame.rows.items.len);
    try expectFrameRowContains(&narrow_frame, narrow_plan.paint.footer.hint, shell.layout.cols, "typing not added");
    try std.testing.expect(std.mem.find(u8, narrow_frame.rows.items[0].text.items, "esc close") == null);

    planner_input.ctx.ctrl_c_pending = true;
    const narrow_armed_plan = planFooterPaint(&shell, planner_input);
    var narrow_armed_frame = try composeFooterFrame(alloc, &shell, planner_input, narrow_armed_plan.paint);
    defer narrow_armed_frame.deinit(alloc);
    try expectFrameRowTextTrimmed(
        &narrow_armed_frame,
        narrow_armed_plan.paint.footer.hint,
        shell.layout.cols,
        "  press ctrl+c again to exit",
    );
}

test "transcript viewer footer says when older history could not load or is damaged" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 80,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
            .divider_bottom_row = 11,
            .hint_row = 12,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 8,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);
    var ctx = testContext(&input);
    ctx.transcript_depth = .full;
    const planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = false,
        .composer_top_chrome_rows = 0,
        .picker_rows = 0,
        .banner_active = false,
        .allocated_rows = footer_layout.transcript_viewer_rows,
    };
    for ([_]struct { failed: bool, damaged: bool, text: []const u8 }{
        .{ .failed = true, .damaged = false, .text = "  couldn't load older history · pgup to retry · esc close" },
        // A failed read says to retry even when an earlier read hit damage.
        .{ .failed = true, .damaged = true, .text = "  couldn't load older history · pgup to retry · esc close" },
        .{ .failed = false, .damaged = true, .text = "  part of older history couldn't be read · fx doctor sessions · esc close" },
        .{ .failed = false, .damaged = false, .text = "  esc close · pgup/pgdn scroll" },
    }) |case| {
        shell.transcript_archive_failed = case.failed;
        shell.transcript_archive_damaged = case.damaged;
        const frame_plan = planFooterPaint(&shell, planner_input);
        var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
        defer frame.deinit(alloc);
        try expectFrameRowTextTrimmed(&frame, frame_plan.paint.footer.hint, shell.layout.cols, case.text);
    }
}

fn composeFooterFrameAndFree(alloc: Allocator, shell: *TranscriptRuntime, planner_input: FooterPlannerInput) !void {
    const frame_plan = planFooterPaint(shell, planner_input);
    var frame = try composeFooterFrame(alloc, shell, planner_input, frame_plan.paint);
    frame.deinit(alloc);
}

fn pushQuestionPanelRowsAndFree(alloc: Allocator, plan: PaintPlan, projection: question_state.Projection) !void {
    var frame = footer_viewport.ComposedFooterFrame{};
    defer frame.deinit(alloc);
    try pushQuestionPanelRows(alloc, &frame, plan, plan.footer.hint, 3, projection, 200);
}

test "a footer row that runs out of memory before its push is freed" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 80,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
            .divider_bottom_row = 11,
            .hint_row = 12,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 8,
        .cursor_col = 1,
    };
    defer shell.deinit(std.testing.allocator);
    var ctx = testContext(&input);
    ctx.transcript_depth = .full;
    const planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = false,
        .composer_top_chrome_rows = 0,
        .picker_rows = 0,
        .banner_active = false,
        .allocated_rows = footer_layout.transcript_viewer_rows,
    };
    // The transcript viewer's keys row, alone and with a status note.
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, composeFooterFrameAndFree, .{ &shell, planner_input });
    var noted_input = planner_input;
    noted_input.ctx.status_note = "typing not added while a sign-in field is open";
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, composeFooterFrameAndFree, .{ &shell, noted_input });

    // A question panel's rows. The writer of the panel's text reports a failed
    // allocation as WriteFailed, which `checkAllAllocationFailures` does not
    // take, so each allocation fails in turn here, and the leak check after
    // the test finds a row that is not freed.
    var prompt = question_state.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    // Rows long enough to grow their list after the first append.
    const options = [_]types.QuestionOption{
        .{ .label = "Yes, ship the release now", .description = "the gate passed on every check that the release needs" },
        .{ .label = "No, wait for the next build", .description = "the macOS check still runs on the release branch" },
    };
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Should we ship the release that the team prepared for this week, now that the gate passed on every check and the notes for the changes that people will see are written and read?", .options = &options }};
    try prompt.syncFrom(std.testing.allocator, &entries);
    const plan = planFooterPaint(&shell, planner_input).paint;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = fail_index });
        pushQuestionPanelRowsAndFree(failing.allocator(), plan, prompt.projection().?) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => {},
            else => return err,
        };
        if (!failing.has_induced_failure) break;
    }
    // The rows' own appends come after the panel's text.
    try std.testing.expect(fail_index > 2);
}

test "footer paints an inline completion suffix without moving the composer cursor" {
    const alloc = std.testing.allocator;
    ui_render.initTheme(false, null);
    defer ui_render.initTheme(false, null);

    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.textReplacementState().replace(alloc, "explain $man");

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 18,
            .cols = 40,
            .content_bottom = 12,
            .divider_top_row = 13,
            .input_row = 14,
            .divider_bottom_row = 15,
            .hint_row = 16,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 8,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);

    var ctx = testContext(&input);
    ctx.inline_completion_suffix = "aged-menu";
    const geometry = input_presentation.measureRawInputGeometry(
        ctx,
        shell.layout.cols,
        shell.layout.content_bottom,
        true,
        false,
        false,
        false,
    );
    const planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = geometry.input_extra,
        .input_visible = true,
        .composer_top_chrome_rows = composerTopChromeRows(),
        .picker_rows = 0,
        .banner_active = false,
        .input_summary = geometry.summary,
        .input_window = geometry.window,
        .total_lines = geometry.total_lines,
    };

    const frame_plan = planFooterPaint(&shell, planner_input);
    var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
    defer frame.deinit(alloc);

    try expectFrameRowTextTrimmed(
        &frame,
        frame_plan.paint.footer.input_base,
        shell.layout.cols,
        "┃ explain $managed-menu",
    );
    try std.testing.expectEqualStrings("explain $man", input.edit_state.input.items);
    try std.testing.expectEqual(
        visual_layout.terminalColumn(geometry.summary.cursor, shell.layout.cols),
        frame.cursor.col,
    );
    try expectFrameCellForeground(
        &frame,
        frame_plan.paint.footer.input_base,
        shell.layout.cols,
        frame.cursor.col,
        .{ .indexed = 245 },
    );
}

test "steering banner keeps two clean lines and a composer gap in both delivery modes" {
    for ([_]bool{ false, true }) |waiting| {
        const alloc = std.testing.allocator;

        var input = InputRuntime{};
        defer input.deinit(alloc);

        var shell = TranscriptRuntime{
            .layout = .{
                .rows = 12,
                .cols = 48,
                .content_bottom = 6,
                .divider_top_row = 7,
                .input_row = 8,
                .divider_bottom_row = 9,
                .hint_row = 10,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
            .cursor_row = 4,
            .cursor_col = 1,
        };
        defer shell.deinit(alloc);

        const messages = [_][]const u8{"FIRST_LINE\nSECOND_LINE\nHIDDEN_END"};
        var ctx = testContext(&input);
        ctx.steering_messages = &messages;
        ctx.steering_waits_for_boundary = waiting;
        const planner_input: FooterPlannerInput = .{
            .active_label = null,
            .ctx = ctx,
            .place_mid_line_active = false,
            .input_extra = 0,
            .input_visible = true,
            .composer_top_chrome_rows = composerTopChromeRows(),
            .picker_rows = 0,
            .footer_extra_rows = 3,
            .banner_active = true,
            .banner_rows = 3,
        };

        const frame_plan = planFooterPaint(&shell, planner_input);
        var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
        defer frame.deinit(alloc);

        const banner = frame_plan.paint.footer.banner;
        try expectFrameRowContains(&frame, banner, shell.layout.cols, if (waiting) "┋ FIRST_LINE" else "FIRST_LINE");
        try expectFrameRowContains(&frame, banner + 1, shell.layout.cols, "SECOND_LINE…");
        try expectFrameRowTextTrimmed(&frame, banner + 2, shell.layout.cols, "");
        try expectFrameCellForeground(&frame, banner, shell.layout.cols, 1, .{ .indexed = if (waiting) 245 else 255 });
    }
}

test "a steering banner too short for its newest messages counts every one it hides" {
    const alloc = std.testing.allocator;

    var input = InputRuntime{};
    defer input.deinit(alloc);

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 16,
            .cols = 60,
            .content_bottom = 10,
            .divider_top_row = 11,
            .input_row = 12,
            .divider_bottom_row = 13,
            .hint_row = 14,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 4,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);

    const messages = [_][]const u8{ "long-1\nmore", "long-2\nmore", "long-3\nmore", "long-4\nmore", "long-5\nmore" };
    var ctx = testContext(&input);
    ctx.steering_messages = &messages;
    ctx.steering_waits_for_boundary = true;
    // Five rows for the banner, after its composer gap: the count row and two messages of two rows each.
    const planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = true,
        .composer_top_chrome_rows = composerTopChromeRows(),
        .picker_rows = 0,
        .footer_extra_rows = 6,
        .banner_active = true,
        .banner_rows = 6,
    };

    const frame_plan = planFooterPaint(&shell, planner_input);
    var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
    defer frame.deinit(alloc);

    const banner = frame_plan.paint.footer.banner;
    try expectFrameRowContains(&frame, banner, shell.layout.cols, "┋ … 3 more queued");
    try expectFrameRowContains(&frame, banner + 1, shell.layout.cols, "┋ long-4");
    try expectFrameRowContains(&frame, banner + 3, shell.layout.cols, "┋ long-5");
    try expectFrameRowTextTrimmed(&frame, banner + 5, shell.layout.cols, "");
}

test "current composer renders a white connected rail across its rows" {
    const alloc = std.testing.allocator;
    ui_render.initTheme(false, null);
    defer ui_render.initTheme(false, null);
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "one\ntwo\nthree");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 18,
            .cols = 12,
            .content_bottom = 12,
            .divider_top_row = 13,
            .input_row = 14,
            .divider_bottom_row = 15,
            .hint_row = 16,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);

    const ctx = testContext(&input);
    const geometry = input_presentation.measureRawInputGeometry(ctx, shell.layout.cols, shell.layout.content_bottom, true, false, false, false);
    const planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = geometry.input_extra,
        .input_visible = true,
        .composer_top_chrome_rows = composerTopChromeRows(),
        .picker_rows = 0,
        .banner_active = false,
        .input_summary = geometry.summary,
        .input_window = geometry.window,
        .total_lines = geometry.total_lines,
    };

    const frame_plan = planFooterPaint(&shell, planner_input);
    var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
    defer frame.deinit(alloc);

    try std.testing.expectEqual(@as(u16, 0), frame_plan.paint.footer.composer_top_chrome_rows);
    const first_input_row = frame_plan.paint.footer.input_base - 2;
    try expectFrameRowTextTrimmed(&frame, first_input_row, shell.layout.cols, "┃ one");
    try expectFrameRowTextTrimmed(&frame, first_input_row + 1, shell.layout.cols, "┃ two");
    try expectFrameRowTextTrimmed(&frame, frame_plan.paint.footer.input_base, shell.layout.cols, "┃ three");
    try expectFrameCellForeground(&frame, first_input_row, shell.layout.cols, 1, .{ .indexed = 255 });
    try expectFrameCellForeground(&frame, first_input_row + 1, shell.layout.cols, 1, .{ .indexed = 255 });
    try expectFrameCellForeground(&frame, frame_plan.paint.footer.input_base, shell.layout.cols, 1, .{ .indexed = 255 });
    try expectFrameCellPlain(&frame, first_input_row, shell.layout.cols, 3, 'o');
    try expectFrameRowDefaultBackground(&frame, frame_plan.paint.footer.input_base, shell.layout.cols);
    try expectFrameRowTextTrimmed(&frame, frame_plan.paint.footer.bottom_divider, shell.layout.cols, "");
    try std.testing.expectEqual(@as(u16, 8), frame.cursor.col);
}

fn expectGenericPickerSelectionAtRow(
    kind: input_presentation.PickerKind,
    selection_index: usize,
    window_start: usize,
    relative_row: u16,
) !void {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 100,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);

    const items: []const []const u8 = &.{
        "picker item 0",
        "picker item 1",
        "picker item 2",
        "picker item 3",
        "picker item 4",
        "picker item 5",
        "picker item 6",
        "picker item 7",
        "picker item 8",
        "picker item 9",
        "picker item 10",
    };
    var file_items: [11]file_index.SearchResult = undefined;
    for (items, 0..) |item, index| {
        file_items[index] = .{ .path = item, .kind = .file, .matched_spans = &.{} };
    }
    const ctx = testContext(&input);
    const planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = true,
        .picker_rows = 6,
        .banner_active = false,
        .show_picker = true,
        .picker_kind = kind,
        .picker_items = if (kind == .file) &.{} else items,
        .file_picker_items = if (kind == .file) &file_items else &.{},
        .picker_selection_index = selection_index,
        .picker_window_start = window_start,
    };

    const frame_plan = planFooterPaint(&shell, planner_input);
    try frame_plan.paint.validate();

    var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
    defer frame.deinit(alloc);

    const selected_row = frame_plan.paint.footer.picker_start + relative_row;
    // The `@` list marks its selection bright and bold with no fill, as the
    // model list does.
    const selected_style = switch (kind) {
        .model_stage, .file => ui_render.selected_completion_style,
        else => ui_render.approval_button_inactive_style,
    };
    var saw_selected_bottom = false;
    for (frame.rows.items) |row| {
        if (row.row != selected_row) continue;
        saw_selected_bottom = saw_selected_bottom or
            std.mem.find(u8, row.text.items, selected_style) != null and
                std.mem.find(u8, row.text.items, items[selection_index]) != null;
    }
    try std.testing.expect(saw_selected_bottom);
}

fn expectGenericPickerSelectionAtBottom(kind: input_presentation.PickerKind) !void {
    try expectGenericPickerSelectionAtRow(kind, 5, 0, 5);
}

test "footer generic picker selection reaches bottom before scrolling" {
    try expectGenericPickerSelectionAtBottom(.model_stage);
    try expectGenericPickerSelectionAtBottom(.file);
}

test "footer generic picker selection moves up before reverse scrolling" {
    try expectGenericPickerSelectionAtRow(.model_stage, 5, 1, 4);
    // The `@` list's tabs and the blank row under them take its first two
    // rows, so four file rows show 1 to 4 and file 3 sits on the third.
    try expectGenericPickerSelectionAtRow(.file, 3, 1, 4);
}

/// The screen for a menu footer test at `cols` columns.
fn armedMenuShell(cols: u16) TranscriptRuntime {
    return .{
        .layout = .{
            .rows = 24,
            .cols = cols,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
    };
}

fn armedMenuInput(input: *const InputRuntime, note: []const u8, warns: bool) FooterPlannerInput {
    var ctx = testContext(input);
    ctx.ctrl_c_pending = true;
    ctx.status_note = note;
    ctx.status_note_warns = warns;
    return .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = true,
        .picker_rows = 3,
        .banner_active = false,
        .show_picker = true,
        .picker_kind = .help,
        .picker_items = &.{ "help item 0", "help item 1", "help item 2" },
    };
}

test "a narrow menu keeps its pending ctrl+c cue whole when a status note shows" {
    const display_width = @import("../../core/shared/display_width.zig");
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    const cue = "press ctrl+c again to exit";
    const note = "No assistant reply to copy right now.";
    // The cue takes 26 columns, and a note beside it takes a 4-column gap and at least 16 columns: 46 in all.
    const cases = [_]struct { cols: u16, shows_cue: bool, shows_note: bool }{
        .{ .cols = 20, .shows_cue = false, .shows_note = false },
        .{ .cols = 40, .shows_cue = true, .shows_note = false },
        .{ .cols = 45, .shows_cue = true, .shows_note = false },
        .{ .cols = 46, .shows_cue = true, .shows_note = true },
        .{ .cols = 80, .shows_cue = true, .shows_note = true },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |warns| {
            var shell = armedMenuShell(case.cols);
            defer shell.deinit(alloc);
            const planner_input = armedMenuInput(&input, note, warns);
            const frame_plan = planFooterPaint(&shell, planner_input);
            try frame_plan.paint.validate();
            var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
            defer frame.deinit(alloc);
            var hint_text: []const u8 = "";
            for (frame.rows.items) |row| {
                if (row.row == frame_plan.paint.footer.hint) hint_text = row.text.items;
            }
            errdefer std.debug.print("cols={d} warns={} row={s}\n", .{ case.cols, warns, hint_text });
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(hint_text) <= case.cols);
            try std.testing.expectEqual(case.shows_cue, std.mem.find(u8, hint_text, cue) != null);
            // Too narrow for the whole cue, the row shows its start, never the note.
            if (!case.shows_cue) try std.testing.expect(std.mem.find(u8, hint_text, "press") != null);
            try std.testing.expectEqual(case.shows_note, std.mem.find(u8, hint_text, "No assistant") != null);
            if (case.shows_note) try std.testing.expectEqual(warns, std.mem.find(u8, hint_text, ui_render.red_style) != null);
        }
    }
}

test "a menu's hint row that runs out of memory beside a status note is freed" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    // A note long enough to grow the row's list when it is added, on a row wide enough to show it.
    const long_note = "Trace saved. Review and redact it before sharing, since it can hold the prompts, the tool results, and the paths of the files the session read or wrote.";
    for ([_]u16{ 40, 80, 240 }) |cols| {
        var shell = armedMenuShell(cols);
        defer shell.deinit(std.testing.allocator);
        // Armed, the note waits or shows beside the cue; not armed, a narrow note takes the row's place.
        var armed = armedMenuInput(&input, long_note, false);
        try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, composeFooterFrameAndFree, .{ &shell, armed });
        armed.ctx.ctrl_c_pending = false;
        try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, composeFooterFrameAndFree, .{ &shell, armed });
    }
}

test "footer picker status frame owns unused reserved picker rows" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 14,
            .cols = 80,
            .content_bottom = 10,
            .divider_top_row = 11,
            .input_row = 12,
            .divider_bottom_row = 13,
            .hint_row = 14,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);

    const planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = testContext(&input),
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = true,
        .picker_rows = input_presentation.max_model_picker_rows,
        .footer_extra_rows = input_presentation.max_model_picker_rows + 1,
        .banner_active = false,
        .show_picker = true,
        .picker_kind = .model_stage,
        .picker_items = &.{},
        .picker_loading = false,
        .picker_failed = false,
    };

    const frame_plan = planFooterPaint(&shell, planner_input);
    try frame_plan.paint.validate();

    var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
    defer frame.deinit(alloc);

    var shadow = try vt_emulator.Grid.init(alloc, shell.layout.cols, shell.layout.rows);
    defer shadow.deinit();
    try shadow.feed("\x1b[8;1Hstale picker row");

    var surface = try render_engine.frame_surface.FrameSurface.initFromShadow(alloc, frame_plan.paint, shadow);
    defer surface.deinit();
    _ = try footer_viewport.paintFooterIntoSurface(&surface, &frame);

    var target = try surface.copyToTargetGrid(alloc);
    defer target.deinit();

    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(alloc);

    try target.rowTextTrimmed(frame_plan.paint.footer.picker_start, &row_buf);
    try std.testing.expect(std.mem.find(u8, row_buf.items, "no matching models") != null);

    var row = frame_plan.paint.footer.picker_start + 1;
    while (row < frame_plan.paint.footer.bottom_divider) : (row += 1) {
        row_buf.clearRetainingCapacity();
        try target.rowTextTrimmed(row, &row_buf);
        try std.testing.expectEqual(@as(usize, 0), row_buf.items.len);
        const cell = surface.cellAt(row, 1) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(engine_paint_plan.CellOwner.footer, cell.owner);
    }
}

test "footer paint plan keeps cursor visible during transient activity when input is visible" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
    };
    defer shell.deinit(std.testing.allocator);

    const ctx: render_input.RenderContext = .{
        .stream = .{ .active = true },
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
    };

    const frame_plan = planFooterPaint(&shell, .{
        .active_label = "thinking",
        .activity_projection = .{ .turn_thinking = .{ .label = "thinking" } },
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = true,
        .picker_rows = 0,
        .banner_active = false,
    });

    switch (frame_plan.paint.activity) {
        .transient_row => {},
        .none, .overlay_entry => return error.TestUnexpectedResult,
    }
    try frame_plan.paint.validate();
    try std.testing.expectEqual(frame_plan.paint.activity.transcriptReservationRows(), frame_plan.paint.bottom_reserved_rows);
    try std.testing.expect(frame_plan.paint.cursor_target != null);
    try std.testing.expect(frame_plan.paint.cursor_target.?.visible);
}

test "approval footer composition hides cursor while rendering command prompt" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, .{ .label = "shell.run echo permission test" }));

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 40,
            .cols = 80,
            .content_bottom = 36,
            .divider_top_row = 37,
            .input_row = 38,
            .divider_bottom_row = 39,
            .hint_row = 40,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);

    const ctx: render_input.RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
    };
    const request = approval.request.?.view();
    const picker_rows = try approval_ui.inlineApprovalPanelRowsForCommand(
        alloc,
        request.label,
        request.command,
        shell.layout.cols,
        shell.layout.rows,
    );
    const planner_input: FooterPlannerInput = .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .input_visible = false,
        .picker_rows = picker_rows,
        .banner_active = false,
        .approval = approval.projection(),
    };

    const frame_plan = planFooterPaint(&shell, planner_input);
    try frame_plan.paint.validate();

    var frame = try composeFooterFrame(alloc, &shell, planner_input, frame_plan.paint);
    defer frame.deinit(alloc);

    try std.testing.expect(!frame.cursor_visible);

    var saw_prompt = false;
    var saw_default_reason = false;
    var saw_selected_choice = false;
    var prompt_row: ?usize = null;
    var command_row: ?usize = null;
    var choice_three_row: ?u16 = null;
    var controls_row: ?u16 = null;
    var controls_count: u8 = 0;
    for (frame.rows.items, 0..) |row, row_index| {
        saw_prompt = saw_prompt or std.mem.find(u8, row.text.items, "Would you like to run the following command?") != null;
        saw_default_reason = saw_default_reason or std.mem.find(u8, row.text.items, "fx needs your approval before running this shell command") != null;
        saw_selected_choice = saw_selected_choice or std.mem.find(u8, row.text.items, "1. Yes") != null;
        if (std.mem.find(u8, row.text.items, "Would you like to run the following command?") != null) {
            prompt_row = row_index;
        }
        if (std.mem.find(u8, row.text.items, "$ echo permission test") != null) {
            command_row = row_index;
        }
        if (std.mem.find(u8, row.text.items, "3. No") != null) {
            choice_three_row = row.row;
        }
        if (std.mem.find(u8, row.text.items, "1–3 choose") != null) {
            controls_row = row.row;
            controls_count += 1;
            try std.testing.expect(std.mem.find(u8, row.text.items, "gpt-5.1") == null);
        }
    }
    try std.testing.expect(saw_prompt);
    try std.testing.expect(!saw_default_reason);
    try std.testing.expect(saw_selected_choice);
    try std.testing.expectEqual(prompt_row.? + 2, command_row.?);
    try std.testing.expectEqual(@as(u8, 1), controls_count);
    try std.testing.expectEqual(frame_plan.paint.footer.hint, controls_row.?);
    try std.testing.expectEqual(choice_three_row.? + 2, frame_plan.paint.footer.bottom_divider);
}

test "footer paint plan keeps compact transient activity adjacent to footer" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 46,
            .cols = 167,
            .content_bottom = 42,
            .divider_top_row = 43,
            .input_row = 44,
            .divider_bottom_row = 45,
            .hint_row = 46,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
        .last_visible_transcript_tail_kind = .user_turn,
    };
    defer shell.deinit(std.testing.allocator);
    const prompt = try std.testing.allocator.dupe(u8, "tell me a story in 200 words\n");
    try shell.notebook.entries.append(std.testing.allocator, .{
        .raw_bytes = .{ .id = 1, .bytes = prompt, .class = .unknown_raw },
    });

    const ctx: render_input.RenderContext = .{
        .stream = .{ .active = true },
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
    };
    const selection: ViewportSelection = .{
        .top_row = 1,
        .bottom_row = 9,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = 9,
        .last_visible_row = 9,
        .last_visible_row_blank = false,
        .tail_kind = .user_turn,
    };

    const frame_plan = planFooterPaint(&shell, .{
        .active_label = "thinking",
        .activity_projection = .{ .turn_thinking = .{ .label = "thinking" } },
        .ctx = ctx,
        .place_mid_line_active = true,
        .input_extra = 0,
        .picker_rows = 0,
        .banner_active = false,
        .applied_bottom_reserved_rows = 2,
        .transcript_state = .{
            .selection = selection,
            .cursor_row = 10,
            .cursor_col = 1,
            .replaceable_row = 10,
            .bottom_reserved_rows = 2,
        },
    });

    try frame_plan.paint.validate();
    try std.testing.expectEqual(@as(u16, 9), frame_plan.paint.transcript_band.bottom);
    try std.testing.expectEqual(@as(u16, 11), frame_plan.paint.activity_band.top);
    try std.testing.expectEqual(@as(u16, 13), frame_plan.paint.footer_band.top);
    try std.testing.expect(frame_plan.paint.invalidation.isEmpty());
}

test "footer paint plan owns reserved idle gap row without invalidation" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 45,
            .cols = 168,
            .content_bottom = 41,
            .divider_top_row = 42,
            .input_row = 43,
            .divider_bottom_row = 44,
            .hint_row = 45,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 41,
        .cursor_col = 1,
        .last_visible_transcript_last_row = 40,
        .last_visible_transcript_tail_kind = .assistant_turn,
        .last_viewport_selection = .{
            .top_row = 1,
            .bottom_row = 40,
            .start_line = 3,
            .partial_skip_rows = 0,
            .line_count = 43,
            .last_visible_row = 40,
            .tail_kind = .assistant_turn,
        },
    };
    defer shell.deinit(std.testing.allocator);

    const ctx: render_input.RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
    };

    const frame_plan = planFooterPaint(&shell, .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .picker_rows = 0,
        .banner_active = false,
        .applied_bottom_reserved_rows = 1,
    });

    try frame_plan.paint.validate();
    try std.testing.expectEqual(@as(u16, 40), frame_plan.paint.transcript_band.bottom);
    try std.testing.expectEqual(
        engine_paint_plan.FrameBand{ .top = 41, .bottom = 41, .owner = .gap },
        frame_plan.paint.blank_band,
    );
    try std.testing.expectEqual(@as(u16, 42), frame_plan.paint.footer_band.top);
    try std.testing.expect(frame_plan.paint.invalidation.isEmpty());
}

test "footer paint plan uses transcript preview for idle reservation" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 45,
            .cols = 168,
            .content_bottom = 41,
            .divider_top_row = 42,
            .input_row = 43,
            .divider_bottom_row = 44,
            .hint_row = 45,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
        .last_visible_transcript_last_row = 10,
        .last_visible_transcript_tail_kind = .user_turn,
    };
    defer shell.deinit(std.testing.allocator);

    const ctx: render_input.RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
    };

    const preview_selection: ViewportSelection = .{
        .top_row = 1,
        .bottom_row = 41,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = 41,
        .last_visible_row = 41,
        .last_visible_row_blank = false,
        .tail_kind = .assistant_turn,
    };
    const frame_plan = planFooterPaint(&shell, .{
        .active_label = null,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .picker_rows = 0,
        .banner_active = false,
        .transcript_state = .{
            .selection = preview_selection,
            .cursor_row = 41,
            .cursor_col = 1,
            .replaceable_row = 41,
            .bottom_reserved_rows = 0,
        },
    });

    try frame_plan.paint.validate();
    try std.testing.expectEqual(BottomReservationReason.idle_footer_gap, frame_plan.bottom_reservation_reason);
    try std.testing.expectEqual(@as(u16, 1), frame_plan.paint.bottom_reserved_rows);
    try std.testing.expectEqual(@as(u16, 41), frame_plan.paint.viewport.last_visible_row);
}

test "footer paint plan keeps active tool in the transient band" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 80,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
            .divider_bottom_row = 11,
            .hint_row = 12,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 8,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);

    var metrics = Metrics{};
    try shell.writeTranscript(alloc, &metrics, "one\ntwo\nthree\nfour\n", true);
    const status_id = try shell.appendRawTranscriptEntryClassified(alloc, "running read-only tools\n", .tool_status);

    const selection: ViewportSelection = .{
        .top_row = 1,
        .bottom_row = 8,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = 8,
        .last_visible_row = 8,
        .tail_kind = .assistant_turn,
    };
    shell.last_viewport_selection = selection;

    const ctx: render_input.RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .activity = .{ .tool_slot = .{
            .entry_id = status_id,
            .fallback_label = "running read-only tools",
            .active = true,
            .kind = .read,
        } },
        .input = &input,
    };

    const frame_plan = planFooterPaint(&shell, .{
        .active_label = null,
        .activity_projection = ctx.activity,
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .picker_rows = 0,
        .banner_active = false,
        .applied_bottom_reserved_rows = 4,
        .transcript_state = .{
            .selection = selection,
            .cursor_row = 8,
            .cursor_col = 1,
            .replaceable_row = 8,
            .bottom_reserved_rows = 4,
        },
    });

    switch (frame_plan.resolved_activity) {
        .transient_row => {},
        .none, .overlay_entry => return error.TestUnexpectedResult,
    }
    switch (frame_plan.paint.activity) {
        .transient_row => {},
        .none, .overlay_entry => return error.TestUnexpectedResult,
    }
    try frame_plan.paint.validate();
}

test "footer paint plan suppresses transient activity when footer clamps into its row" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 80,
            .content_bottom = 5,
            .divider_top_row = 6,
            .input_row = 7,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 5,
        .cursor_col = 1,
    };
    defer shell.deinit(std.testing.allocator);

    const ctx: render_input.RenderContext = .{
        .stream = .{ .active = true },
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
    };

    const frame_plan = planFooterPaint(&shell, .{
        .active_label = "thinking",
        .activity_projection = .{ .turn_thinking = .{ .label = "thinking" } },
        .ctx = ctx,
        .place_mid_line_active = false,
        .input_extra = 0,
        .picker_rows = 0,
        .banner_active = false,
    });

    try frame_plan.paint.validate();
    switch (frame_plan.resolved_activity) {
        .transient_row => |activity| try std.testing.expectEqual(@as(u16, 5), activity.row),
        .none, .overlay_entry => return error.TestUnexpectedResult,
    }
    switch (frame_plan.paint.activity) {
        .none => {},
        .transient_row, .overlay_entry => return error.TestUnexpectedResult,
    }
    try std.testing.expect(frame_plan.paint.activity_band.isEmpty());
    try std.testing.expectEqual(BottomReservationReason.transient_midline, frame_plan.bottom_reservation_reason);
    try std.testing.expectEqual(@as(u16, 1), frame_plan.paint.bottom_reserved_rows);
}
