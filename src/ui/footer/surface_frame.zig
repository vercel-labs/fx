const std = @import("std");
const experiment_build = @import("../../core/config/experiment_build.zig");
const command_specs = @import("../../core/slash_commands/command_specs.zig");
const composer_menu = @import("../../core/app/composer_menu.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const diagnostics = @import("../../core/workspace/diagnostics.zig");
const diff_mod = @import("../../core/output/diff.zig");
const io_mod = @import("../../core/shared/io.zig");
const permission_request = @import("../../core/permissions/permission_request.zig");
const approval_prompt = @import("../../core/permissions/approval_prompt.zig");
const file_index = @import("../../core/workspace/file_index.zig");
const types = @import("../../core/shared/types.zig");
const activity_runtime = @import("../../core/output/activity_runtime.zig");
const footer_viewport = @import("viewport.zig");
const approval_ui = @import("approval_ui.zig");
const compact_command_menu_presentation = @import("compact_command_menu_presentation.zig");
const input_presentation = @import("input_presentation.zig");
const interaction_state = @import("interaction_state.zig");
const picker_presentation = @import("picker_presentation.zig");
const model_menu_presentation = @import("model_menu_presentation.zig");
const skills_menu_presentation = @import("skills_menu_presentation.zig");
const help_menu_presentation = @import("help_menu_presentation.zig");
const settings_menu_presentation = @import("settings_menu_presentation.zig");
const mcp_host_menu_presentation = @import("mcp_host_menu_presentation.zig");
const monitor_menu_presentation = @import("monitor_menu_presentation.zig");
const resume_menu_presentation = @import("resume_menu_presentation.zig");
const effort_menu_presentation = @import("effort_menu_presentation.zig");
const fork_menu_presentation = @import("fork_menu_presentation.zig");
const agents_menu_presentation = @import("agents_menu_presentation.zig");
const usage_presentation = @import("usage_presentation.zig");
const question_ui = @import("question_ui.zig");
const wait_card_ui = @import("wait_card_ui.zig");
const render_input = @import("render_input.zig");
const surface_invalidation = @import("surface_invalidation.zig");
const footer_paint_plan = @import("paint_plan.zig");
const core_input_runtime = @import("../../core/input/runtime.zig");
const visual_layout = @import("../input/visual_layout.zig");
const render_engine = @import("../render_engine.zig");
const render_request = @import("../render_request.zig");
const transcript_runtime = @import("../transcript/runtime.zig");
const text_utils = @import("../../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const activity_overlay = render_engine.activity_overlay;
const footer_layout = render_engine.footer_layout;
const paint_plan = render_engine.paint_plan;
const Metrics = types.Metrics;
const ActivityProjection = activity_runtime.ActivityProjection;
const ActivityPlacement = activity_overlay.ActivityPlacement;
const FooterRows = footer_layout.FooterRows;
const FrameInvalidationSet = paint_plan.FrameInvalidationSet;
const PaintPlan = paint_plan.PaintPlan;
const ApprovalPrompt = approval_prompt.ApprovalPrompt;
const ApprovalProjection = approval_prompt.Projection;
const InputRuntime = core_input_runtime.Runtime;
const PickerKind = input_presentation.PickerKind;
const RenderContext = render_input.RenderContext;
const FooterPlannerInput = footer_paint_plan.FooterPlannerInput;
const FooterTranscriptState = footer_paint_plan.FooterTranscriptState;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

const SurfaceFooterReservation = struct {
    bottom_reserved_rows: u16 = 0,
    place_mid_line_active: bool = false,
    precomputed: bool = false,
    transcript_state: ?FooterTranscriptState = null,
};

pub const SurfaceFooterFrame = struct {
    paint: PaintPlan,
    composed: footer_viewport.ComposedFooterFrame,
    activity_label: std.ArrayList(u8) = .empty,
    tool_activity_label: std.ArrayList(u8) = .empty,
    shimmer_pos: i16 = -render_request.animation_padding,
    thinking_blink: render_request.ActivityBlink = .animation,
    trace_paint_frame: bool = false,

    pub fn deinit(self: *SurfaceFooterFrame, alloc: Allocator) void {
        self.composed.deinit(alloc);
        self.activity_label.deinit(alloc);
        self.tool_activity_label.deinit(alloc);
    }

    pub fn label(self: *const SurfaceFooterFrame) []const u8 {
        return self.activity_label.items;
    }

    pub fn toolLabel(self: *const SurfaceFooterFrame) ?[]const u8 {
        return if (self.tool_activity_label.items.len > 0) self.tool_activity_label.items else null;
    }
};

const FooterSurfaceProjectionMode = enum {
    measurement,
    reservation,
    frame,
};

const FooterSurfaceActivity = struct {
    projection: ActivityProjection,
    active_label: ?[]const u8,

    fn resolve(
        buf: []u8,
        shell: *TranscriptRuntime,
        approval: ?ApprovalProjection,
        ctx: RenderContext,
    ) FooterSurfaceActivity {
        const projection = render_input.frameOwnedActivityProjection(buf, shell, ctx, approval);
        return .{
            .projection = projection,
            .active_label = render_input.activityProjectionLabel(projection),
        };
    }
};

const FooterSurfaceProjection = struct {
    active_label: ?[]const u8,
    activity_projection: ActivityProjection,
    input_display: []const u8,
    input_cursor: usize,
    input_summary: visual_layout.Summary,
    input_window: visual_layout.VisibleWindow,
    input_extra: u16,
    input_visible: bool,
    key_field_shows: bool,
    composer_top_chrome_rows: u16,
    picker_rows: u16,
    top_gap_rows: u16,
    footer_gap_active: bool,
    banner_active: bool,
    banner_rows: u16,
    footer_extra: u16,
    total_lines: u16,
    show_picker: bool,
    picker_kind: PickerKind,
    picker_items: []const []const u8,
    picker_annotations: []const []const u8,
    picker_detail_lines: []const []const u8,
    file_picker_items: []const file_index.SearchResult,
    picker_selection_index: usize,
    picker_window_start: usize,
    picker_loading: bool,
    picker_failed: bool,
    slash_completion_count: usize,
    slash_menu_layout: ?picker_presentation.SlashMenuLayout,
    prepared_slash_menu: picker_presentation.PreparedSlashMenu,
    picker_start_col: u16,
    file_approval_active: bool,
    transcript_viewer_active: bool,
    allocated_rows: ?u16,
    /// See `SurfaceFooterMeasurement.shown_surface`.
    shown_surface: []const u8 = "composer",

    fn deinit(self: *FooterSurfaceProjection, alloc: Allocator) void {
        self.prepared_slash_menu.deinit(alloc);
    }

    fn takePreparedSlashMenu(self: *FooterSurfaceProjection) picker_presentation.PreparedSlashMenu {
        const prepared = self.prepared_slash_menu;
        self.prepared_slash_menu = .{};
        return prepared;
    }

    fn framePlannerInput(
        self: *const FooterSurfaceProjection,
        ctx: RenderContext,
        approval: ?ApprovalProjection,
        place_mid_line_active: bool,
        applied_bottom_reserved_rows: u16,
        transcript_state: ?FooterTranscriptState,
    ) FooterPlannerInput {
        return .{
            .active_label = self.active_label,
            .activity_projection = self.activity_projection,
            .ctx = ctx,
            .place_mid_line_active = place_mid_line_active,
            .input_extra = self.input_extra,
            .input_visible = self.input_visible,
            .key_field_shows = self.key_field_shows,
            .composer_top_chrome_rows = self.composer_top_chrome_rows,
            .picker_rows = self.picker_rows,
            .footer_gap_active = self.footer_gap_active,
            .banner_active = self.banner_active,
            .banner_rows = self.banner_rows,
            .footer_extra_rows = self.footer_extra,
            .allocated_rows = self.allocated_rows,
            .applied_bottom_reserved_rows = applied_bottom_reserved_rows,
            .approval = approval,
            .input_display = self.input_display,
            .input_cursor = self.input_cursor,
            .input_summary = self.input_summary,
            .input_window = self.input_window,
            .total_lines = self.total_lines,
            .show_picker = self.show_picker,
            .picker_kind = self.picker_kind,
            .picker_items = self.picker_items,
            .picker_annotations = self.picker_annotations,
            .picker_detail_lines = self.picker_detail_lines,
            .file_picker_items = self.file_picker_items,
            .picker_selection_index = self.picker_selection_index,
            .picker_window_start = self.picker_window_start,
            .picker_loading = self.picker_loading,
            .picker_failed = self.picker_failed,
            .slash_completion_count = self.slash_completion_count,
            .slash_menu_layout = self.slash_menu_layout,
            .prepared_slash_menu = if (self.picker_kind == .slash) &self.prepared_slash_menu else null,
            .picker_start_col = self.picker_start_col,
            .transcript_state = transcript_state,
        };
    }

    fn reservationPlannerInput(
        self: *const FooterSurfaceProjection,
        ctx: RenderContext,
        place_mid_line_active: bool,
        applied_bottom_reserved_rows: u16,
        transcript_state: FooterTranscriptState,
    ) FooterPlannerInput {
        return .{
            .active_label = self.active_label,
            .activity_projection = self.activity_projection,
            .ctx = ctx,
            .place_mid_line_active = place_mid_line_active,
            .input_extra = self.input_extra,
            .input_visible = self.input_visible,
            .composer_top_chrome_rows = self.composer_top_chrome_rows,
            .picker_rows = self.picker_rows,
            .slash_completion_count = self.slash_completion_count,
            .banner_active = self.banner_active,
            .banner_rows = self.banner_rows,
            .allocated_rows = self.allocated_rows,
            .applied_bottom_reserved_rows = applied_bottom_reserved_rows,
            .transcript_state = transcript_state,
        };
    }
};

const BottomReservationState = struct {
    place_mid_line_active: bool = false,
    applied_bottom_reserved_rows: u16 = 0,
};

const BottomReservationTraceAnchor = struct {
    cursor_row: u16,
    cursor_col: u16,
    last_visible_row: u16,
};

fn bottomReservationTraceAnchorFromTranscript(state: FooterTranscriptState) BottomReservationTraceAnchor {
    return .{
        .cursor_row = state.cursor_row,
        .cursor_col = state.cursor_col,
        .last_visible_row = state.selection.last_visible_row,
    };
}

fn bottomReservationTraceAnchorFromShell(shell: *const TranscriptRuntime) BottomReservationTraceAnchor {
    return .{
        .cursor_row = shell.cursor_row,
        .cursor_col = shell.cursor_col,
        .last_visible_row = shell.last_visible_transcript_last_row,
    };
}

fn activeLabelHash(active_label: ?[]const u8) u64 {
    return if (active_label) |label| std.hash.Wyhash.hash(0, label) else 0;
}

fn activeLabelLen(active_label: ?[]const u8) usize {
    return if (active_label) |label| label.len else 0;
}

fn applyPreparedTransientReservation(
    bottom_reservation: *BottomReservationState,
    frame_plan: footer_paint_plan.FooterFramePlan,
    active_label: ?[]const u8,
    trace: BottomReservationTraceAnchor,
) void {
    if (frame_plan.bottom_reservation_reason != .transient_midline) return;
    debug_trace.logf(
        "frame_plan",
        "footer_reserve_transient_rows_prepared rows={d} cursor={d},{d} label_bytes={d} label_hash={x}",
        .{
            frame_plan.paint.bottom_reserved_rows,
            trace.cursor_row,
            trace.cursor_col,
            activeLabelLen(active_label),
            activeLabelHash(active_label),
        },
    );
    bottom_reservation.place_mid_line_active = true;
    bottom_reservation.applied_bottom_reserved_rows = frame_plan.paint.bottom_reserved_rows;
}

fn replanWithBottomReservation(
    shell: *TranscriptRuntime,
    frame_plan: *footer_paint_plan.FooterFramePlan,
    bottom_reservation: BottomReservationState,
    base_input: FooterPlannerInput,
) void {
    var replanned_input = base_input;
    replanned_input.place_mid_line_active = bottom_reservation.place_mid_line_active;
    replanned_input.applied_bottom_reserved_rows = bottom_reservation.applied_bottom_reserved_rows;
    frame_plan.* = footer_paint_plan.planFooterPaint(shell, replanned_input);
}

fn applyResolvedBottomReservation(
    shell: *TranscriptRuntime,
    frame_plan: *footer_paint_plan.FooterFramePlan,
    bottom_reservation: *BottomReservationState,
    active_label: ?[]const u8,
    trace: BottomReservationTraceAnchor,
    force_redraw: *bool,
    base_input: FooterPlannerInput,
) void {
    if (frame_plan.bottom_reservation_reason == .transient_midline) {
        debug_trace.logf(
            "frame_plan",
            "footer_reserve_transient_rows rows={d} cursor={d},{d} label_bytes={d} label_hash={x}",
            .{
                frame_plan.paint.bottom_reserved_rows,
                trace.cursor_row,
                trace.cursor_col,
                activeLabelLen(active_label),
                activeLabelHash(active_label),
            },
        );
        bottom_reservation.place_mid_line_active = true;
        bottom_reservation.applied_bottom_reserved_rows = frame_plan.paint.bottom_reserved_rows;
        replanWithBottomReservation(shell, frame_plan, bottom_reservation.*, base_input);
        force_redraw.* = true;
    }

    if (frame_plan.bottom_reservation_reason != .idle_footer_gap) return;
    debug_trace.logf(
        "frame_plan",
        "footer_reserve_idle_gap rows={d} cursor={d},{d} last_row={d}",
        .{
            frame_plan.paint.bottom_reserved_rows,
            trace.cursor_row,
            trace.cursor_col,
            trace.last_visible_row,
        },
    );
    bottom_reservation.applied_bottom_reserved_rows = frame_plan.paint.bottom_reserved_rows;
    replanWithBottomReservation(shell, frame_plan, bottom_reservation.*, base_input);
    force_redraw.* = true;
}

fn steeringBannerRowsForLayout(
    ctx: RenderContext,
    terminal_cols: u16,
    terminal_rows: u16,
    input_visible: bool,
    composer_top_chrome_rows: u16,
    input_extra: u16,
) u16 {
    const requested = render_input.steeringBannerRows(ctx, terminal_cols);
    return clampSteeringBannerRows(
        requested,
        terminal_rows,
        input_visible,
        composer_top_chrome_rows,
        input_extra,
    );
}

pub fn clampSteeringBannerRows(
    requested: u16,
    terminal_rows: u16,
    input_visible: bool,
    composer_top_chrome_rows: u16,
    input_extra: u16,
) u16 {
    if (requested == 0) return 0;
    const non_banner_rows: u16 = if (input_visible)
        footer_layout.reservedBaseRows(true, composer_top_chrome_rows) +| 1 +| input_extra
    else
        3;
    return @min(requested, terminal_rows -| non_banner_rows);
}

/// The sign-in picker as `ctx` projects it.
fn signInPickerOf(ctx: RenderContext) composer_menu.SignInPicker {
    return .{
        .open = ctx.auth_picker.active,
        .full_transcript_shows = ctx.transcript_depth.active(),
        .key_in_composer = ctx.auth_picker.stage == .api_key and ctx.auth_picker.api_key_inline,
        .turn_running = ctx.stream.active,
        .turn_waits_for_sign_in = ctx.auth_picker_during_turn,
    };
}

/// The surfaces open in the footer's menu block, as `ctx` projects them.
fn openMenuBlockSurfaces(ctx: RenderContext) composer_menu.SurfaceSet {
    var open = composer_menu.SurfaceSet.empty;
    open.setPresent(.sign_in, signInPickerOf(ctx).place() == .menu_block);
    open.setPresent(.agents, ctx.agents_menu.active());
    open.setPresent(.settings, ctx.settings_menu.active);
    open.setPresent(.mcp, ctx.mcp_host_menu.active());
    if (comptime experiment_build.included) open.setPresent(.monitors, ctx.monitor_menu.active());
    open.setPresent(.help, ctx.help_menu.active);
    open.setPresent(.sessions, ctx.session_menu.active);
    open.setPresent(.fork_question, ctx.fork_menu.active() and ctx.fork_menu.question != null);
    open.setPresent(.fork, ctx.fork_menu.active() and ctx.fork_menu.question == null);
    open.setPresent(.model, ctx.model_menu.active);
    open.setPresent(.effort, ctx.effort_menu.active);
    open.setPresent(.usage, ctx.usage_menu.active);
    open.setPresent(.skills, ctx.skills_menu.active);
    return open;
}

fn buildFooterSurfaceProjection(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
    activity: FooterSurfaceActivity,
    mode: FooterSurfaceProjectionMode,
) !FooterSurfaceProjection {
    const viewer_active = ctx.transcript_depth.active();
    const activity_projection: ActivityProjection = if (viewer_active) .none else activity.projection;
    const active_label = if (viewer_active) null else activity.active_label;
    const approval_active = approval != null;
    const question_projection = switch (mode) {
        .reservation => null,
        .measurement, .frame => if (!viewer_active and !approval_active) ctx.question else null,
    };
    // The wait card takes the block the question panel takes, and only when
    // no approval or question has it.
    const wait_card_projection = switch (mode) {
        .reservation => null,
        .measurement, .frame => if (!viewer_active and !approval_active and question_projection == null) ctx.wait_card else null,
    };
    const compact_command_menu = if (!viewer_active and !approval_active and question_projection == null and wait_card_projection == null)
        render_input.activeCompactCommandMenu(ctx)
    else
        null;
    const compact_command_active = compact_command_menu != null;
    const modal_active = !viewer_active and switch (mode) {
        .reservation => approval_active or compact_command_active,
        .measurement, .frame => approval_active or question_projection != null or wait_card_projection != null or compact_command_active,
    };
    const input_visible = ctx.composer_visible and !modal_active and !viewer_active;
    const composer_top_chrome_rows = footer_paint_plan.composerTopChromeRows();
    // The menu block draws only the surface on top, the one the keys go to
    // (`composer_menu.Surface`).
    const top_surface = if (viewer_active or modal_active) null else composer_menu.topOf(openMenuBlockSurfaces(ctx));
    const show_auth_picker = top_surface == .sign_in;
    const show_settings_menu = top_surface == .settings;
    const show_mcp_menu = top_surface == .mcp;
    const show_monitor_menu = experiment_build.included and top_surface == .monitors;
    const show_help_menu = top_surface == .help;
    const show_session_menu = top_surface == .sessions;
    // The fork menu draws its question in place of its list.
    const show_fork_menu = top_surface == .fork or top_surface == .fork_question;
    const show_agents_menu = top_surface == .agents;
    const show_models_menu = top_surface == .model;
    const show_effort_menu = top_surface == .effort;
    const show_usage_menu = top_surface == .usage;
    const show_inline_catalog = show_settings_menu or show_mcp_menu or show_monitor_menu or show_help_menu or show_session_menu or show_fork_menu or show_agents_menu or show_models_menu or show_effort_menu or show_usage_menu;
    const show_skills_query = top_surface == .skills;
    const show_model_query = !viewer_active and !show_auth_picker and !show_inline_catalog and !show_skills_query and !modal_active and
        ctx.model_query_active;
    // The key field takes the keys whenever the composer shows it, under a
    // running turn too (`composer_menu.SignInPicker.place`), so the column
    // draws it and the hint row names its keys (`paint_plan.signInOnScreen`).
    // The column stays in the composer while its key saves, after the field
    // closed, and says so (`provider_picker_runtime.settleKeyColumn`). The
    // rest of the `/provider` flow moves no row while a turn runs.
    const show_key_field = input_visible and top_surface == null and signInPickerOf(ctx).place() == .composer;
    const show_key_column = show_key_field or (input_visible and top_surface == null and ctx.provider_picker_stage == .api_key);
    const show_provider_query = !viewer_active and !show_auth_picker and !show_inline_catalog and !show_skills_query and !modal_active and
        (show_key_column or !ctx.stream.active or ctx.provider_picker_during_turn) and
        ctx.provider_query_active and !show_model_query;
    const show_file_query = !viewer_active and !show_inline_catalog and !show_skills_query and !modal_active and ctx.file_query_active and !show_model_query and !show_provider_query;
    const prepared_slash_prefix = if (!show_auth_picker and
        !show_inline_catalog and
        !show_skills_query)
        input_presentation.slashCompletionPickerPrefix(
            ctx,
            modal_active,
            show_model_query,
            show_provider_query or show_file_query,
        )
    else
        null;
    var prepared_slash_menu = if (prepared_slash_prefix) |prefix|
        try picker_presentation.prepareSlashMenu(
            alloc,
            ctx.slash_registry,
            prefix,
            ctx.skills_menu.items,
        )
    else
        picker_presentation.PreparedSlashMenu{};
    errdefer prepared_slash_menu.deinit(alloc);
    const geometry = input_presentation.measureRawInputGeometryPreparedWithProvider(
        ctx,
        shell.layout.cols,
        shell.layout.content_bottom,
        input_visible,
        modal_active,
        show_model_query,
        show_provider_query,
        show_file_query,
        if (prepared_slash_prefix != null) prepared_slash_menu.resultCount() else null,
    );
    const show_slash_query = prepared_slash_prefix != null and geometry.show_slash_query;
    const show_picker = show_auth_picker or show_inline_catalog or show_skills_query or show_model_query or show_provider_query or show_file_query or show_slash_query;
    const picker_items: []const []const u8 = if (show_model_query)
        ctx.model_completions
    else if (show_provider_query)
        ctx.provider_picker_completions
    else
        &.{};
    const picker_annotations: []const []const u8 = if (show_provider_query) ctx.provider_picker_annotations else &.{};
    const picker_detail_lines: []const []const u8 = if (show_provider_query) ctx.provider_picker_detail_lines else &.{};
    const file_picker_items: []const file_index.SearchResult = if (show_file_query) ctx.file_completions else &.{};
    const picker_selection_index: usize = if (show_skills_query)
        ctx.skills_menu.selected_index
    else if (show_slash_query)
        ctx.input.picker.draft.slash_completion_index
    else if (show_auth_picker)
        ctx.auth_picker.selectedIndex()
    else if (show_model_query)
        ctx.model_completion_index
    else if (show_provider_query)
        ctx.provider_picker_completion_index
    else if (show_file_query)
        ctx.file_completion_index
    else
        0;
    const picker_window_start: usize = if (show_skills_query)
        ctx.skills_menu.window_start
    else if (show_slash_query)
        ctx.input.picker.draft.slash_completion_window_start
    else if (show_model_query)
        ctx.model_completion_window_start
    else if (show_provider_query)
        ctx.provider_picker_completion_window_start
    else if (show_file_query)
        ctx.file_completion_window_start
    else
        0;
    const picker_loading: bool = if (show_model_query)
        ctx.model_completions_loading
    else if (show_file_query)
        ctx.file_completions_loading
    else
        false;
    const picker_failed: bool = if (show_model_query)
        ctx.model_completions_failed
    else if (show_file_query)
        ctx.file_completions_failed
    else
        false;
    const picker_kind: PickerKind = if (show_skills_query)
        .skills
    else if (show_settings_menu)
        .settings
    else if (show_mcp_menu)
        .mcp
    else if (show_monitor_menu)
        .monitors
    else if (show_help_menu)
        .help
    else if (show_session_menu)
        .sessions
    else if (show_fork_menu)
        .fork
    else if (show_agents_menu)
        .agents
    else if (show_models_menu)
        .models
    else if (show_effort_menu)
        .effort
    else if (show_usage_menu)
        .usage
    else if (show_slash_query)
        .slash
    else if (show_auth_picker)
        .auth
    else if (show_model_query)
        if (ctx.copy_query_active) .copy_stage else .model_stage
    else if (show_provider_query)
        .provider_stage
    else if (show_file_query)
        .file
    else
        .model_stage;
    const sizing_request = if (approval) |value| value.request else null;
    const file_request = if (sizing_request) |request| request.file else null;
    const banner_rows = if (viewer_active) 0 else steeringBannerRowsForLayout(
        ctx,
        shell.layout.cols,
        shell.layout.rows,
        input_visible,
        composer_top_chrome_rows,
        geometry.input_extra,
    );
    const banner_active = switch (mode) {
        .reservation => modal_active or banner_rows > 0,
        .measurement, .frame => banner_rows > 0,
    };
    const list_picker_rows = picker_presentation.activeListPickerReservedRows(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
    );
    const slash_menu_layout = if (show_slash_query)
        picker_presentation.preparedSlashMenuLayout(
            &prepared_slash_menu,
            picker_selection_index,
            picker_window_start,
            shell.layout.rows,
            geometry.input_extra,
            banner_rows,
        )
    else
        null;
    const inline_picker_row_budget = picker_presentation.inlinePickerRowBudget(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
    );
    const expanded_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        resume_menu_presentation.max_inline_rows,
    );
    const settings_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        settings_menu_presentation.max_inline_rows,
    );
    const models_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        model_menu_presentation.max_inline_rows,
    );
    const mcp_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        mcp_host_menu_presentation.maxInlineRows(ctx.mcp_host_menu),
    );
    const monitor_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        monitor_menu_presentation.max_inline_rows,
    );
    const fork_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        fork_menu_presentation.max_inline_rows,
    );
    const effort_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        effort_menu_presentation.max_inline_rows,
    );
    const agents_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        agents_menu_presentation.max_inline_rows,
    );
    const picker_rows: u16 = if (sizing_request) |request|
        if (request.file) |request_file|
            approval_ui.fileApprovalPickerRows(request_file)
        else
            try inlineApprovalPanelRowsForRequest(
                alloc,
                request,
                shell.layout.cols,
                shell.layout.rows,
            )
    else if (question_projection) |projection|
        try question_ui.questionPanelRowsForLayout(
            alloc,
            projection,
            shell.layout.cols,
            question_ui.questionPanelRowBudget(shell.layout.rows, banner_rows),
        )
    else if (wait_card_projection) |card|
        wait_card_ui.rowCount(card, question_ui.questionPanelRowBudget(shell.layout.rows, banner_rows))
    else if (compact_command_menu) |menu|
        compact_command_menu_presentation.footerRowCount(menu, shell.layout.cols, shell.layout.rows)
    else if (show_auth_picker)
        picker_presentation.authPickerReservedRows(
            ctx.auth_picker,
            shell.layout.rows,
            geometry.input_extra,
            banner_rows,
        )
    else if (show_settings_menu)
        settings_menu_presentation.menuRowCount(
            ctx.settings_menu,
            shell.layout.cols,
            settings_picker_row_budget,
        )
    else if (show_mcp_menu)
        try mcp_host_menu_presentation.menuRowCount(
            alloc,
            ctx.mcp_host_menu,
            shell.layout.cols,
            mcp_picker_row_budget,
        )
    else if (show_monitor_menu)
        try monitor_menu_presentation.menuRowCount(
            alloc,
            ctx.monitor_menu,
            shell.layout.cols,
            monitor_picker_row_budget,
        )
    else if (show_help_menu)
        help_menu_presentation.menuRowCount(
            ctx.help_menu,
            shell.layout.cols,
            expanded_picker_row_budget,
        )
    else if (show_session_menu)
        resume_menu_presentation.menuRowCount(
            ctx.session_menu,
            shell.layout.cols,
            expanded_picker_row_budget,
        )
    else if (show_fork_menu)
        fork_menu_presentation.menuRowCount(
            ctx.fork_menu,
            shell.layout.cols,
            fork_picker_row_budget,
        )
    else if (show_agents_menu)
        agents_menu_presentation.menuRowCount(ctx.agents_menu, agents_picker_row_budget)
    else if (show_models_menu)
        model_menu_presentation.menuRowCount(
            ctx.model_menu,
            shell.layout.cols,
            models_picker_row_budget,
        )
    else if (show_effort_menu)
        effort_menu_presentation.menuRowCount(ctx.effort_menu, effort_picker_row_budget)
    else if (show_usage_menu)
        picker_presentation.inlinePickerRowBudgetCapped(
            shell.layout.rows,
            geometry.input_extra,
            banner_rows,
            @intCast(@min(usage_presentation.desiredRowCount(ctx.usage_menu), std.math.maxInt(u16))),
        )
    else if (show_skills_query)
        skills_menu_presentation.inlineMenuRowCount(
            ctx.skills_menu,
            inline_picker_row_budget,
        )
    else if (slash_menu_layout) |layout|
        layout.row_count
    else if (show_file_query)
        picker_presentation.filePickerReservedRows(shell.layout.rows, geometry.input_extra, banner_rows)
    else if (show_picker)
        list_picker_rows
    else
        0;
    const allocated_rows: ?u16 = switch (mode) {
        .measurement => null,
        .reservation, .frame => if (viewer_active)
            footer_layout.transcript_viewer_rows
        else if (file_request) |request|
            approval_ui.fileApprovalDesiredRows(request.preview) +| banner_rows
        else
            null,
    };
    const picker_extra: u16 = footer_layout.pickerBlockRows(input_visible, picker_rows);
    return .{
        .active_label = active_label,
        .activity_projection = activity_projection,
        .input_display = ctx.input.edit_state.input.items,
        .input_cursor = ctx.input.edit_state.cursor,
        .input_summary = geometry.summary,
        .input_window = geometry.window,
        .input_extra = geometry.input_extra,
        .input_visible = input_visible,
        .key_field_shows = show_key_field,
        .composer_top_chrome_rows = composer_top_chrome_rows,
        .picker_rows = picker_rows,
        .top_gap_rows = if (viewer_active) footer_layout.transcript_viewer_gap_rows else if (modal_active) 1 else 0,
        .footer_gap_active = !viewer_active and (modal_active or ctx.steering_messages.len > 0),
        .banner_active = banner_active,
        .banner_rows = banner_rows,
        .footer_extra = geometry.input_extra + banner_rows + picker_extra,
        .total_lines = geometry.total_lines,
        .show_picker = show_picker,
        .picker_kind = picker_kind,
        .picker_items = picker_items,
        .picker_annotations = picker_annotations,
        .picker_detail_lines = picker_detail_lines,
        .file_picker_items = file_picker_items,
        .picker_selection_index = picker_selection_index,
        .picker_window_start = picker_window_start,
        .picker_loading = picker_loading,
        .picker_failed = picker_failed,
        .slash_completion_count = geometry.slash_completion_count,
        .slash_menu_layout = slash_menu_layout,
        .prepared_slash_menu = prepared_slash_menu,
        .picker_start_col = geometry.picker_start_col,
        .file_approval_active = file_request != null,
        .transcript_viewer_active = viewer_active,
        .allocated_rows = allocated_rows,
        .shown_surface = if (viewer_active)
            "full_transcript"
        else if (sizing_request) |request|
            approvalSurface(request)
        else if (question_projection != null)
            "question"
        else if (wait_card_projection != null)
            "wait_card"
        else if (compact_command_active)
            "compact_command"
        else if (show_picker)
            @tagName(picker_kind)
        else
            "composer",
    };
}

fn appendActivityLabels(
    alloc: Allocator,
    primary: *std.ArrayList(u8),
    tool: *std.ArrayList(u8),
    projection: ActivityProjection,
    ctx: RenderContext,
    cols: u16,
) !void {
    var primary_buf: [256]u8 = undefined;
    try primary.appendSlice(alloc, render_input.activityFallbackLabel(&primary_buf, projection, ctx));
    try render_input.appendActivityToolLabel(alloc, tool, projection, cols);
}

const FooterFrameTraceInput = struct {
    rows: FooterRows,
    activity: ActivityPlacement,
    footer_clean_allowed: bool,
    activity_projection: ActivityProjection,
    force_redraw: bool,
};

fn recordFooterFrameTrace(
    shell: *TranscriptRuntime,
    ctx: RenderContext,
    input: FooterFrameTraceInput,
) bool {
    const activity_kind_id: u8 = switch (input.activity) {
        .none => 0,
        .transient_row => 1,
        .overlay_entry => 2,
    };
    const trace_external_invalid = !input.footer_clean_allowed and
        shell.paint_trace.transcript_log_frame;
    const footer_trace_frame = !shell.paint_trace.footer_initialized or
        shell.paint_trace.footer_top != input.rows.top or
        shell.paint_trace.footer_input_base != input.rows.input_base or
        shell.paint_trace.footer_hint != input.rows.hint or
        shell.paint_trace.footer_activity_row != input.activity.row() or
        shell.paint_trace.footer_activity_reserved != input.activity.reservedFooterRows() or
        shell.paint_trace.footer_activity_kind != activity_kind_id or
        trace_external_invalid;
    shell.paint_trace.footer_initialized = true;
    shell.paint_trace.footer_top = input.rows.top;
    shell.paint_trace.footer_input_base = input.rows.input_base;
    shell.paint_trace.footer_hint = input.rows.hint;
    shell.paint_trace.footer_activity_row = input.activity.row();
    shell.paint_trace.footer_activity_reserved = input.activity.reservedFooterRows();
    shell.paint_trace.footer_activity_kind = activity_kind_id;

    if (footer_trace_frame) {
        const activity_kind: []const u8 = switch (input.activity) {
            .none => "none",
            .transient_row => "transient",
            .overlay_entry => "overlay_entry",
        };
        var fallback_label_buf: [256]u8 = undefined;
        const label = render_input.activityFallbackLabel(&fallback_label_buf, input.activity_projection, ctx);
        debug_trace.logf(
            "frame_plan",
            "footer_layout top={d} top_divider={d} input_base={d} bottom_divider={d} hint={d} activity_kind={s} activity_row={d} activity_reserved={d} force_redraw={s} external_invalid={s} cursor={d},{d} label_bytes={d} label_hash={x}",
            .{
                input.rows.top,
                input.rows.top_divider,
                input.rows.input_base,
                input.rows.bottom_divider,
                input.rows.hint,
                activity_kind,
                input.activity.row() orelse 0,
                input.activity.reservedFooterRows(),
                if (input.force_redraw) "true" else "false",
                if (!input.footer_clean_allowed) "true" else "false",
                shell.cursor_row,
                shell.cursor_col,
                label.len,
                std.hash.Wyhash.hash(0, label),
            },
        );
    }

    return footer_trace_frame;
}

const SurfaceFooterFrameAssembly = struct {
    paint: PaintPlan,
    planner_input: FooterPlannerInput,
    activity_projection: ActivityProjection,
    trace_paint_frame: bool,
};

fn assembleSurfaceFooterFrame(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    assembly: SurfaceFooterFrameAssembly,
) !SurfaceFooterFrame {
    var paint = assembly.paint;
    var composed = try footer_paint_plan.composeFooterFrame(
        alloc,
        shell,
        assembly.planner_input,
        paint,
    );
    errdefer composed.deinit(alloc);
    if (paint.cursor_target) |cursor| {
        paint.cursor_target = .{
            .row = composed.cursor.row,
            .col = composed.cursor.col,
            .visible = cursor.visible,
        };
    }
    try paint.validate();

    var activity_label: std.ArrayList(u8) = .empty;
    errdefer activity_label.deinit(alloc);
    var tool_activity_label: std.ArrayList(u8) = .empty;
    errdefer tool_activity_label.deinit(alloc);
    try appendActivityLabels(
        alloc,
        &activity_label,
        &tool_activity_label,
        assembly.activity_projection,
        assembly.planner_input.ctx,
        shell.layout.cols,
    );

    return .{
        .paint = paint,
        .composed = composed,
        .activity_label = activity_label,
        .tool_activity_label = tool_activity_label,
        .shimmer_pos = assembly.planner_input.ctx.shimmer_pos,
        .thinking_blink = render_input.frameActivityBlink(assembly.planner_input.ctx),
        .trace_paint_frame = assembly.trace_paint_frame,
    };
}

pub fn retargetSurfaceFooterFrame(frame: *SurfaceFooterFrame, requested_plan: PaintPlan) void {
    var plan = requested_plan;
    const old_footer = frame.paint.footer;
    for (frame.composed.rows.items) |*row| {
        row.row = retargetFooterRow(row.row, old_footer, plan.footer);
    }
    frame.composed.cursor.row = retargetFooterRow(frame.composed.cursor.row, old_footer, plan.footer);
    if (plan.cursor_target) |cursor| {
        plan.cursor_target = .{
            .row = frame.composed.cursor.row,
            .col = frame.composed.cursor.col,
            .visible = cursor.visible,
        };
    }
    frame.paint = plan;
}

fn retargetFooterRow(row: u16, old_footer: footer_layout.FooterRows, new_footer: footer_layout.FooterRows) u16 {
    if (row < old_footer.top or row > old_footer.hint) return row;
    return new_footer.top + (row - old_footer.top);
}

pub const SurfaceFooterMeasurement = struct {
    active_label: std.ArrayList(u8) = .empty,
    active_label_present: bool = false,
    activity_projection: ActivityProjection = .none,
    input_display_owned: std.ArrayList(u8) = .empty,
    input_display: []const u8 = "",
    input_cursor: usize = 0,
    input_summary: visual_layout.Summary = .{
        .total_rows = 1,
        .cursor = .{ .raw_offset = 0, .row_index = 0, .content_column = 0 },
        .anchor = null,
    },
    input_window: visual_layout.VisibleWindow = .{ .first_row = 0, .row_count = 1 },
    input_extra: u16 = 0,
    input_visible: bool = true,
    key_field_shows: bool = false,
    composer_top_chrome_rows: u16 = 1,
    picker_rows: u16 = 0,
    top_gap_rows: u16 = 0,
    footer_gap_active: bool = false,
    banner_active: bool = false,
    banner_rows: u16 = 0,
    footer_extra: u16 = 0,
    total_lines: u16 = 1,
    show_picker: bool = false,
    picker_kind: PickerKind = .model_stage,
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
    prepared_slash_menu: picker_presentation.PreparedSlashMenu = .{},
    picker_start_col: u16 = 1,
    file_approval_active: bool = false,
    transcript_viewer_active: bool = false,
    /// The surface on top of the footer, the one the keys go to: `composer`,
    /// `full_transcript`, `file_approval`, `approval`, `question`,
    /// `wait_card`, `compact_command`, or a picker's kind, such as `models`
    /// or `slash`. Static text; never anything the person typed.
    shown_surface: []const u8 = "composer",

    pub fn deinit(self: *SurfaceFooterMeasurement, alloc: Allocator) void {
        self.active_label.deinit(alloc);
        self.input_display_owned.deinit(alloc);
        self.prepared_slash_menu.deinit(alloc);
    }

    fn activeLabel(self: *const SurfaceFooterMeasurement) ?[]const u8 {
        return render_input.activityProjectionLabel(self.activity_projection);
    }

    pub fn changesFooterReservation(self: *const SurfaceFooterMeasurement, shell: *const TranscriptRuntime) bool {
        return self.footer_extra != shell.extra_input_rows or
            self.footerReservedBaseRows() != shell.footer_reserved_base_rows;
    }

    pub fn replaysDisplacedTranscriptHistory(
        self: *const SurfaceFooterMeasurement,
        shell: *const TranscriptRuntime,
    ) bool {
        const measured_rows = @as(u32, self.footer_extra) +
            @as(u32, self.footerReservedBaseRows());
        const committed_rows = @as(u32, shell.extra_input_rows) +
            @as(u32, shell.footer_reserved_base_rows);
        return measured_rows > committed_rows;
    }

    pub fn frameInvalidationUpdate(self: *const SurfaceFooterMeasurement) surface_invalidation.FooterExtraUpdate {
        return .{
            .footer_extra = self.footer_extra,
            .footer_reserved_base_rows = self.footerReservedBaseRows(),
            .input_extra = self.input_extra,
            .banner_active = self.banner_active,
            .picker_rows = self.picker_rows,
            .show_picker = self.show_picker,
        };
    }

    pub noinline fn footerReservedBaseRows(self: *const SurfaceFooterMeasurement) u16 {
        return footer_layout.surfaceBaseRows(self.transcript_viewer_active, self.input_visible, self.composer_top_chrome_rows);
    }

    pub noinline fn frameLayoutMeasurement(self: *const SurfaceFooterMeasurement) render_engine.frame_layout.FooterMeasurement {
        const banner_rows: u16 = if (self.banner_rows > 0) self.banner_rows else if (self.banner_active) 1 else 0;
        const picker_block_rows: u16 = footer_layout.pickerBlockRows(self.input_visible, self.picker_rows);
        const input_rows: u16 = if (self.transcript_viewer_active)
            footer_layout.transcript_viewer_rows
        else
            footer_layout.totalReservedRows(self.input_visible, self.composer_top_chrome_rows, if (self.input_visible) self.input_extra else 0);
        const natural_rows = input_rows +| banner_rows +| picker_block_rows;
        return .{
            .placement_policy = if (self.show_picker and self.picker_kind == .agents) .anchor_bottom else .compact_until_full,
            .natural_rows = natural_rows,
            .min_rows = 1,
            .max_rows = natural_rows,
            .top_gap_rows = self.top_gap_rows,
            .input_rows = if (self.input_visible) self.total_lines else 0,
            .picker_rows = self.picker_rows,
            .banner_rows = banner_rows,
        };
    }

    pub noinline fn frameLayoutRows(self: *const SurfaceFooterMeasurement, terminal_rows: u16, top: u16) FooterRows {
        const banner_rows: u16 = if (self.banner_rows > 0) self.banner_rows else if (self.banner_active) 1 else 0;
        const natural_rows = self.frameLayoutMeasurement().natural_rows;
        const available_rows = if (top > 0 and top <= terminal_rows)
            terminal_rows - top + 1
        else
            1;
        return footer_layout.resolve(.{
            .footer_top_for_extra = top,
            .terminal_rows = terminal_rows,
            .activity_offset = 0,
            .extra_input_rows = self.footer_extra,
            .input_extra = self.input_extra,
            .input_visible = self.input_visible,
            .composer_top_chrome_rows = self.composer_top_chrome_rows,
            .picker_rows = self.picker_rows,
            .banner_active = self.banner_active,
            .banner_rows = banner_rows,
            .allocated_rows = if (self.file_approval_active or self.transcript_viewer_active)
                @min(natural_rows, available_rows)
            else
                null,
        });
    }

    fn plannerInput(
        self: *const SurfaceFooterMeasurement,
        ctx: RenderContext,
        approval: ?ApprovalProjection,
        place_mid_line_active: bool,
        applied_bottom_reserved_rows: u16,
        transcript_state: ?FooterTranscriptState,
        banner_active: bool,
        input_extra: u16,
        picker_rows: u16,
    ) FooterPlannerInput {
        const banner_rows: u16 = if (self.banner_rows > 0) self.banner_rows else if (banner_active) 1 else 0;
        return .{
            .active_label = self.activeLabel(),
            .activity_projection = self.activity_projection,
            .ctx = ctx,
            .place_mid_line_active = place_mid_line_active,
            .input_extra = input_extra,
            .input_visible = self.input_visible,
            .key_field_shows = self.key_field_shows,
            .composer_top_chrome_rows = self.composer_top_chrome_rows,
            .picker_rows = picker_rows,
            .footer_gap_active = self.footer_gap_active,
            .banner_active = banner_active,
            .banner_rows = banner_rows,
            .footer_extra_rows = self.footer_extra,
            .allocated_rows = if (self.file_approval_active or self.transcript_viewer_active)
                self.frameLayoutMeasurement().natural_rows
            else
                null,
            .applied_bottom_reserved_rows = applied_bottom_reserved_rows,
            .approval = approval,
            .input_display = self.input_display,
            .input_cursor = self.input_cursor,
            .input_summary = self.input_summary,
            .input_window = self.input_window,
            .total_lines = self.total_lines,
            .show_picker = self.show_picker,
            .picker_kind = self.picker_kind,
            .picker_items = self.picker_items,
            .picker_annotations = self.picker_annotations,
            .picker_detail_lines = self.picker_detail_lines,
            .file_picker_items = self.file_picker_items,
            .picker_selection_index = self.picker_selection_index,
            .picker_window_start = self.picker_window_start,
            .picker_loading = self.picker_loading,
            .picker_failed = self.picker_failed,
            .slash_completion_count = self.slash_completion_count,
            .slash_menu_layout = self.slash_menu_layout,
            .prepared_slash_menu = if (self.picker_kind == .slash) &self.prepared_slash_menu else null,
            .picker_start_col = self.picker_start_col,
            .transcript_state = transcript_state,
        };
    }

    fn actualPlannerInput(
        self: *const SurfaceFooterMeasurement,
        ctx: RenderContext,
        approval: ?ApprovalProjection,
        place_mid_line_active: bool,
        applied_bottom_reserved_rows: u16,
        transcript_state: ?FooterTranscriptState,
    ) FooterPlannerInput {
        return self.plannerInput(
            ctx,
            approval,
            place_mid_line_active,
            applied_bottom_reserved_rows,
            transcript_state,
            self.banner_active,
            self.input_extra,
            self.picker_rows,
        );
    }
};

pub fn commandApprovalFitsInline(
    alloc: Allocator,
    label: []const u8,
    command: ?[]const u8,
    layout: types.Layout,
    banner_row_count: usize,
) !bool {
    // A command with no room for even one column cannot fit inline; the review
    // screen shows it instead.
    const picker_rows = approval_ui.inlineApprovalPanelRowsForCommand(
        alloc,
        label,
        command,
        layout.cols,
        layout.rows,
    ) catch |err| switch (err) {
        error.CommandDoesNotFit => return false,
        else => return err,
    };
    const banner_rows: u16 = @intCast(@min(banner_row_count, std.math.maxInt(u16)));
    const measurement = SurfaceFooterMeasurement{
        .input_visible = false,
        .picker_rows = picker_rows,
        .banner_active = banner_rows > 0,
        .banner_rows = banner_rows,
    };
    return measurement.frameLayoutMeasurement().natural_rows <= layout.rows;
}

fn inlineApprovalPanelRowsForRequest(
    alloc: Allocator,
    request: anytype,
    width: u16,
    terminal_rows: u16,
) !u16 {
    // The review screen replaces the inline panel for a command that cannot be
    // laid out at this width, so the footer reserves no picker rows for it.
    return approval_ui.inlineApprovalPanelRowsForCommand(
        alloc,
        request.label,
        request.command,
        width,
        terminal_rows,
    ) catch |err| switch (err) {
        error.CommandDoesNotFit => 0,
        else => return err,
    };
}

pub noinline fn measureSurfaceFooter(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
) !SurfaceFooterMeasurement {
    var measurement = SurfaceFooterMeasurement{};
    errdefer measurement.deinit(alloc);

    var active_buf: [256]u8 = undefined;
    const activity = FooterSurfaceActivity.resolve(&active_buf, shell, approval, ctx);
    var projection = try buildFooterSurfaceProjection(
        alloc,
        shell,
        approval,
        ctx,
        activity,
        .measurement,
    );
    defer projection.deinit(alloc);
    switch (projection.activity_projection) {
        .none => {},
        .tool_slot => |slot| {
            var copied = slot;
            if (slot.thinking_label) |label| {
                try measurement.active_label.appendSlice(alloc, label);
                measurement.active_label_present = true;
                copied.thinking_label = measurement.active_label.items;
            }
            measurement.activity_projection = .{ .tool_slot = copied };
        },
        .turn_thinking => |thinking| {
            try measurement.active_label.appendSlice(alloc, thinking.label);
            measurement.active_label_present = true;
            measurement.activity_projection = .{ .turn_thinking = .{
                .label = measurement.active_label.items,
                .tone = thinking.tone,
            } };
        },
    }

    measurement.input_display = projection.input_display;
    measurement.input_cursor = projection.input_cursor;
    measurement.input_summary = projection.input_summary;
    measurement.input_window = projection.input_window;
    measurement.total_lines = projection.total_lines;
    measurement.input_extra = projection.input_extra;
    measurement.composer_top_chrome_rows = projection.composer_top_chrome_rows;
    measurement.slash_completion_count = projection.slash_completion_count;
    measurement.slash_menu_layout = projection.slash_menu_layout;
    measurement.prepared_slash_menu = projection.takePreparedSlashMenu();
    measurement.input_visible = projection.input_visible;
    measurement.key_field_shows = projection.key_field_shows;
    measurement.show_picker = projection.show_picker;
    measurement.picker_items = projection.picker_items;
    measurement.picker_annotations = projection.picker_annotations;
    measurement.picker_detail_lines = projection.picker_detail_lines;
    measurement.file_picker_items = projection.file_picker_items;
    measurement.picker_selection_index = projection.picker_selection_index;
    measurement.picker_window_start = projection.picker_window_start;
    measurement.picker_loading = projection.picker_loading;
    measurement.picker_failed = projection.picker_failed;
    measurement.picker_kind = projection.picker_kind;
    measurement.picker_start_col = projection.picker_start_col;
    measurement.file_approval_active = projection.file_approval_active;
    measurement.transcript_viewer_active = projection.transcript_viewer_active;
    measurement.shown_surface = projection.shown_surface;
    measurement.picker_rows = projection.picker_rows;
    measurement.top_gap_rows = projection.top_gap_rows;
    measurement.footer_gap_active = projection.footer_gap_active;
    measurement.banner_active = projection.banner_active;
    measurement.banner_rows = projection.banner_rows;
    if (measurement.footer_gap_active) {
        switch (measurement.activity_projection) {
            .tool_slot => measurement.activity_projection = .none,
            .none, .turn_thinking => {},
        }
    }
    measurement.footer_extra = projection.footer_extra;

    return measurement;
}

pub noinline fn prepareMeasuredSurfaceFooterFrameForPlan(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    force_redraw: *bool,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
    measurement: *const SurfaceFooterMeasurement,
    plan: PaintPlan,
    attempt_invalidations: FrameInvalidationSet,
) !SurfaceFooterFrame {
    var paint = plan;
    const footer_reservation_changed = measurement.changesFooterReservation(shell);
    try surface_invalidation.appendMeasuredFooterExtraInvalidation(
        shell,
        &paint,
        force_redraw,
        measurement.frameInvalidationUpdate(),
    );
    surface_invalidation.mergeAttemptInvalidations(attempt_invalidations, &paint);
    if (footer_reservation_changed) paint.footer_clean_allowed = false;
    try paint.validate();

    const footer_trace_frame = recordFooterFrameTrace(shell, ctx, .{
        .rows = paint.footer,
        .activity = paint.activity,
        .footer_clean_allowed = paint.footer_clean_allowed,
        .activity_projection = measurement.activity_projection,
        .force_redraw = force_redraw.*,
    });

    return assembleSurfaceFooterFrame(alloc, shell, .{
        .paint = paint,
        .planner_input = measurement.actualPlannerInput(
            ctx,
            approval,
            false,
            0,
            null,
        ),
        .activity_projection = measurement.activity_projection,
        .trace_paint_frame = footer_trace_frame,
    });
}

pub fn commitSurfaceFooterFrame(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    frame: *SurfaceFooterFrame,
    measurement: ?*const SurfaceFooterMeasurement,
) void {
    var geometry = footerGeometryForRows(frame.paint.footer, frame.paint.activity);
    if (measurement) |measured| {
        shell.extra_input_rows = measured.footer_extra;
        shell.footer_reserved_base_rows = measured.footerReservedBaseRows();
        const input_row_count: u16 = @intCast(@min(
            measured.input_window.row_count,
            std.math.maxInt(u16),
        ));
        if (measured.input_visible and
            input_row_count > 0 and
            geometry.input_base >= input_row_count)
        {
            geometry.input_first = geometry.input_base - (input_row_count - 1);
            geometry.input_window_first = measured.input_window.first_row;
        }
        noteShownSurface(shell, measured.shown_surface);
    }
    shell.footer_viewport.installComposedFrame(
        alloc,
        geometry,
        &frame.composed,
    );
    shell.footer_viewport.trace_paint_frame = frame.trace_paint_frame;
}

/// The surface name of an approval, inline in the footer or on the approval screen.
pub fn approvalSurface(request: permission_request.PermissionRequest) []const u8 {
    return if (request.file != null) "file_approval" else "approval";
}

/// Records a `surface` render event when the surface on top of the footer changes, with the screen's size, so a
/// trace shows which picker, menu, or prompt the person saw and closed before the one it was taken from. It never
/// records keys or text. Every committed frame calls it, inline or on the alternate screen.
pub fn noteShownSurface(shell: *TranscriptRuntime, surface: []const u8) void {
    if (std.mem.eql(u8, shell.trace_shown_surface, surface)) return;
    diagnostics.recordRenderEvent(.surface, "surface={s} was={s} cols={d} rows={d}", .{ surface, shell.trace_shown_surface, shell.layout.cols, shell.layout.rows });
    shell.trace_shown_surface = surface;
}

pub noinline fn currentSurfaceFooterTranscriptState(shell: *const TranscriptRuntime) FooterTranscriptState {
    return .{
        .selection = footer_paint_plan.currentViewportSelection(shell),
        .cursor_row = shell.cursor_row,
        .cursor_col = shell.cursor_col,
        .replaceable_row = shell.replaceable_row,
        .bottom_reserved_rows = shell.last_paint_bottom_reserved_rows,
    };
}

noinline fn resolveSurfaceFooterReservation(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    force_redraw: *bool,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
    transcript_state: FooterTranscriptState,
) !SurfaceFooterReservation {
    var active_buf: [256]u8 = undefined;
    const activity = FooterSurfaceActivity.resolve(&active_buf, shell, approval, ctx);
    const activity_projection = activity.projection;
    const active_label = activity.active_label;
    const trace = bottomReservationTraceAnchorFromTranscript(transcript_state);

    var bottom_reservation = BottomReservationState{};
    const input_visible_for_transient =
        ctx.composer_visible and approval == null;
    const composer_top_chrome_rows_for_transient = footer_paint_plan.composerTopChromeRows();
    const banner_rows_for_transient = steeringBannerRowsForLayout(
        ctx,
        shell.layout.cols,
        shell.layout.rows,
        input_visible_for_transient,
        composer_top_chrome_rows_for_transient,
        0,
    );
    const banner_active_for_transient = approval != null or banner_rows_for_transient > 0;
    var frame_plan = footer_paint_plan.planFooterPaint(shell, .{
        .active_label = active_label,
        .activity_projection = activity_projection,
        .ctx = ctx,
        .place_mid_line_active = bottom_reservation.place_mid_line_active,
        .input_extra = 0,
        .input_visible = input_visible_for_transient,
        .composer_top_chrome_rows = composer_top_chrome_rows_for_transient,
        .picker_rows = 0,
        .banner_active = banner_active_for_transient,
        .banner_rows = banner_rows_for_transient,
        .transcript_state = transcript_state,
    });
    applyPreparedTransientReservation(&bottom_reservation, frame_plan, active_label, trace);

    var projection = try buildFooterSurfaceProjection(
        alloc,
        shell,
        approval,
        ctx,
        activity,
        .reservation,
    );
    defer projection.deinit(alloc);
    if (try surface_invalidation.applyReservationFooterExtraUpdate(shell, force_redraw, .{
        .footer_extra = projection.footer_extra,
        .footer_reserved_base_rows = footer_layout.surfaceBaseRows(projection.transcript_viewer_active, projection.input_visible, projection.composer_top_chrome_rows),
        .input_extra = projection.input_extra,
        .banner_active = projection.banner_active,
        .picker_rows = projection.picker_rows,
        .show_picker = projection.show_picker,
    })) {
        bottom_reservation.applied_bottom_reserved_rows = 0;
    }

    const reservation_input = projection.reservationPlannerInput(
        ctx,
        bottom_reservation.place_mid_line_active,
        bottom_reservation.applied_bottom_reserved_rows,
        transcript_state,
    );
    frame_plan = footer_paint_plan.planFooterPaint(shell, reservation_input);
    applyResolvedBottomReservation(shell, &frame_plan, &bottom_reservation, active_label, trace, force_redraw, reservation_input);

    return .{
        .bottom_reserved_rows = bottom_reservation.applied_bottom_reserved_rows,
        .place_mid_line_active = bottom_reservation.place_mid_line_active,
        .precomputed = true,
    };
}

noinline fn prepareSurfaceFooterFrameWithReservation(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    force_redraw: *bool,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
    reservation: SurfaceFooterReservation,
    attempt_invalidations: FrameInvalidationSet,
) !SurfaceFooterFrame {
    return prepareSurfaceFooterFrameInternal(alloc, shell, metrics, force_redraw, approval, ctx, reservation, attempt_invalidations);
}

fn prepareSurfaceFooterFrameInternal(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    force_redraw: *bool,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
    reservation: SurfaceFooterReservation,
    attempt_invalidations: FrameInvalidationSet,
) !SurfaceFooterFrame {
    _ = metrics;
    var active_buf: [256]u8 = undefined;
    const activity = FooterSurfaceActivity.resolve(&active_buf, shell, approval, ctx);
    const activity_projection = activity.projection;
    const active_label = activity.active_label;
    const trace = bottomReservationTraceAnchorFromShell(shell);

    var bottom_reservation = BottomReservationState{
        .place_mid_line_active = reservation.place_mid_line_active,
        .applied_bottom_reserved_rows = reservation.bottom_reserved_rows,
    };
    var frame_plan: footer_paint_plan.FooterFramePlan = undefined;

    if (!reservation.precomputed) {
        const input_visible_for_transient =
            ctx.composer_visible and approval == null;
        const composer_top_chrome_rows_for_transient = footer_paint_plan.composerTopChromeRows();
        const banner_rows_for_transient = steeringBannerRowsForLayout(
            ctx,
            shell.layout.cols,
            shell.layout.rows,
            input_visible_for_transient,
            composer_top_chrome_rows_for_transient,
            0,
        );
        const banner_active_for_transient = approval != null or banner_rows_for_transient > 0;
        const visible_banner_active_for_transient = banner_rows_for_transient > 0;
        frame_plan = footer_paint_plan.planFooterPaint(shell, .{
            .active_label = active_label,
            .activity_projection = activity_projection,
            .ctx = ctx,
            .place_mid_line_active = bottom_reservation.place_mid_line_active,
            .input_extra = 0,
            .input_visible = input_visible_for_transient,
            .composer_top_chrome_rows = composer_top_chrome_rows_for_transient,
            .picker_rows = 0,
            .footer_gap_active = banner_active_for_transient,
            .banner_active = visible_banner_active_for_transient,
            .banner_rows = banner_rows_for_transient,
        });
        bottom_reservation.applied_bottom_reserved_rows = 0;
        applyPreparedTransientReservation(&bottom_reservation, frame_plan, active_label, trace);
    }

    var projection = try buildFooterSurfaceProjection(
        alloc,
        shell,
        approval,
        ctx,
        activity,
        .frame,
    );
    defer projection.deinit(alloc);
    const footer_extra_update: surface_invalidation.FooterExtraUpdate = .{
        .footer_extra = projection.footer_extra,
        .footer_reserved_base_rows = footer_layout.surfaceBaseRows(projection.transcript_viewer_active, projection.input_visible, projection.composer_top_chrome_rows),
        .input_extra = projection.input_extra,
        .banner_active = projection.footer_gap_active,
        .picker_rows = projection.picker_rows,
        .show_picker = projection.show_picker,
    };
    const footer_extra_invalidation = try surface_invalidation.frameFooterExtraInvalidation(shell, footer_extra_update);
    if (surface_invalidation.applyFrameFooterExtraUpdate(shell, force_redraw, footer_extra_update)) {
        if (!reservation.precomputed) bottom_reservation.applied_bottom_reserved_rows = 0;
    }

    const frame_input = projection.framePlannerInput(
        ctx,
        null,
        bottom_reservation.place_mid_line_active,
        bottom_reservation.applied_bottom_reserved_rows,
        reservation.transcript_state,
    );
    frame_plan = footer_paint_plan.planFooterPaint(shell, frame_input);
    if (!reservation.precomputed) {
        applyResolvedBottomReservation(shell, &frame_plan, &bottom_reservation, active_label, trace, force_redraw, frame_input);
    }

    if (footer_extra_invalidation) |range| {
        footer_paint_plan.appendFooterFrameInvalidation(&frame_plan.paint.invalidation, range);
    }
    surface_invalidation.mergeAttemptInvalidations(attempt_invalidations, &frame_plan.paint);
    var structural_plan = frame_plan.paint;
    structural_plan.cursor_target = null;
    try structural_plan.validate();

    const footer_trace_frame = recordFooterFrameTrace(shell, ctx, .{
        .rows = frame_plan.paint.footer,
        .activity = frame_plan.paint.activity,
        .footer_clean_allowed = frame_plan.paint.footer_clean_allowed,
        .activity_projection = projection.activity_projection,
        .force_redraw = force_redraw.*,
    });

    return assembleSurfaceFooterFrame(alloc, shell, .{
        .paint = frame_plan.paint,
        .planner_input = projection.framePlannerInput(
            ctx,
            approval,
            bottom_reservation.place_mid_line_active,
            bottom_reservation.applied_bottom_reserved_rows,
            null,
        ),
        .activity_projection = projection.activity_projection,
        .trace_paint_frame = footer_trace_frame,
    });
}

fn footerGeometryForRows(rows: FooterRows, activity: ActivityPlacement) footer_viewport.Geometry {
    return .{
        .top = rows.top,
        .top_divider = rows.top_divider,
        .input_base = rows.input_base,
        .bottom_divider = rows.bottom_divider,
        .hint = rows.hint,
        .activity_row = activity.row(),
    };
}

const surface_test_slash_specs = [_]command_specs.SlashSpec{
    .{ .kind = .help, .command = "/help", .help_entry = "/help", .completion_description = "show available slash commands", .presentation_category = .general },
    .{ .kind = .feedback, .command = "/feedback", .help_entry = "/feedback", .completion_description = "open the fx feedback form", .presentation_category = .product },
};
const surface_test_slash_registry = command_specs.SlashRegistry.fromSpecs(surface_test_slash_specs[0..]);

fn surfaceTestContext(input: *InputRuntime) RenderContext {
    return .{
        .slash_registry = surface_test_slash_registry,
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = input,
    };
}

test "a change of the footer's top surface is one renderer event with the screen size, and no change records none" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = surfaceTestShell(13, 38);
    defer shell.deinit(alloc);

    // A footer with nothing open names the composer, which is where a shell starts.
    var measurement = try measureSurfaceFooter(alloc, &shell, null, surfaceTestContext(&input));
    defer measurement.deinit(alloc);
    try std.testing.expectEqualStrings("composer", measurement.shown_surface);

    noteShownSurface(&shell, "composer");
    noteShownSurface(&shell, "models");
    noteShownSurface(&shell, "models");
    shell.layout.cols = 104;
    shell.layout.rows = 28;
    noteShownSurface(&shell, "composer");
    var events: [diagnostics.render_ring_capacity]diagnostics.RenderEvent = undefined;
    const count = diagnostics.snapshotRenderEvents(&events);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(diagnostics.RenderEventKind.surface, events[0].kind);
    try std.testing.expectEqualStrings("surface=models was=composer cols=38 rows=13", events[0].detail());
    try std.testing.expectEqualStrings("surface=composer was=models cols=104 rows=28", events[1].detail());
}

test "the measured footer names the surface the keys go to: the transcript, a prompt, a menu, or the composer" {
    const question_prompt = @import("../../core/agent/question_prompt.zig");
    const wait_card = @import("../../core/agent/wait_card.zig");
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = surfaceTestShell(24, 96);
    defer shell.deinit(alloc);
    var no_approval = ApprovalPrompt{};
    defer no_approval.deinit(alloc);
    var command_approval = ApprovalPrompt{};
    defer command_approval.deinit(alloc);
    try std.testing.expect(try command_approval.syncRequest(alloc, .{ .label = "shell.run echo named" }));
    var file_approval = ApprovalPrompt{};
    defer file_approval.deinit(alloc);
    try std.testing.expect(try file_approval.syncRequest(alloc, .{
        .label = "write_file src/profile.txt",
        .file = surfaceTestApprovalFileRequest(surfaceTestApprovalProfilePreview()),
    }));
    var question = question_prompt.QuestionPrompt{};
    defer question.deinit(alloc);
    const options = [_]types.QuestionOption{ .{ .label = "Alpha" }, .{ .label = "Bravo" } };
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Which way?", .options = &options }};
    try question.syncFrom(alloc, &entries);
    var card: wait_card.WaitCardPrompt = .{};
    var status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = .quota };
    const reason = "Out of credits";
    @memcpy(status.text.bytes[0..reason.len], reason);
    status.text.len = reason.len;
    _ = card.sync(1, status, "payer");

    const Cover = enum { none, full_transcript, file_approval, approval, question, wait_card, compact_command, help, slash };
    const cases = [_]struct { cover: Cover, name: []const u8 }{
        .{ .cover = .none, .name = "composer" },
        // The full transcript covers an approval that waits under it.
        .{ .cover = .full_transcript, .name = "full_transcript" },
        .{ .cover = .file_approval, .name = "file_approval" },
        .{ .cover = .approval, .name = "approval" },
        .{ .cover = .question, .name = "question" },
        .{ .cover = .wait_card, .name = "wait_card" },
        .{ .cover = .compact_command, .name = "compact_command" },
        .{ .cover = .help, .name = "help" },
        .{ .cover = .slash, .name = "slash" },
    };
    for (cases) |case| {
        var ctx = surfaceTestContext(&input);
        try input.textReplacementState().replace(alloc, if (case.cover == .slash) "/he" else "");
        var shown_approval = no_approval.projection();
        switch (case.cover) {
            .none, .slash => {},
            .full_transcript => {
                ctx.transcript_depth = .full;
                shown_approval = command_approval.projection();
            },
            .file_approval => shown_approval = file_approval.projection(),
            .approval => shown_approval = command_approval.projection(),
            .question => ctx.question = question.projection(),
            .wait_card => ctx.wait_card = &card,
            .compact_command => ctx.statusline_menu.active = true,
            .help => ctx.help_menu.active = true,
        }
        var measurement = try measureSurfaceFooter(alloc, &shell, shown_approval, ctx);
        defer measurement.deinit(alloc);
        try std.testing.expectEqualStrings(case.name, measurement.shown_surface);
    }
    // The approval screen names its request the way the footer does.
    try std.testing.expectEqualStrings("file_approval", approvalSurface(file_approval.projection().?.request));
    try std.testing.expectEqualStrings("approval", approvalSurface(command_approval.projection().?.request));
}

test "surface footer frame snapshots manual compaction blink with an inactive stream" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = surfaceTestShell(24, 80);
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var force_redraw = false;
    var ctx = surfaceTestContext(&input);
    ctx.compaction = .{ .revision = 1, .operation = .{
        .id = @fromBackingInt(@intCast(1)),
        .turn_id = 1,
        .origin = .manual,
        .phase = .{ .running = .summary },
        .started_at_ms = 1_000,
    } };
    ctx.now_ms = 1_500;
    var frame = try prepareSurfaceFooterFrameWithReservation(alloc, &shell, &metrics, &force_redraw, null, ctx, .{}, FrameInvalidationSet.empty());
    defer frame.deinit(alloc);
    try std.testing.expectEqual(render_request.ActivityBlink.dark, frame.thinking_blink);
    try std.testing.expect(std.mem.find(u8, frame.activity_label.items, "Compacting 0% (0s)") != null);
    try std.testing.expect(!ctx.stream.active);
}

test "surface footer frame snapshots the thinking blink from the frame clock" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    const approval = ApprovalPrompt{};

    const cases = [_]struct {
        now_ms: i64,
        expected: bool,
    }{
        .{ .now_ms = 1_000, .expected = true },
        .{ .now_ms = 1_500, .expected = false },
    };
    for (cases) |case| {
        var shell = surfaceTestShell(24, 80);
        defer shell.deinit(alloc);
        var metrics = Metrics{};
        var force_redraw = false;
        var ctx = surfaceTestContext(&input);
        ctx.stream = .{ .active = true, .turn_started_ms = 1_000 };
        ctx.now_ms = case.now_ms;

        var frame = try prepareSurfaceFooterFrameWithReservation(
            alloc,
            &shell,
            &metrics,
            &force_redraw,
            approval.projection(),
            ctx,
            .{},
            FrameInvalidationSet.empty(),
        );
        defer frame.deinit(alloc);

        try std.testing.expectEqual(render_request.ActivityBlink.of(case.expected), frame.thinking_blink);
    }
}

test "a waiting prompt's first frame paints its bullet whatever animation phase the last animated row left" {
    const shimmer_runtime = @import("../transcript/shimmer_runtime.zig");
    const vt_emulator = @import("../../core/terminal/engine.zig");
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = surfaceTestShell(24, 80);
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var force_redraw = false;
    // A prompt sent while "Waiting on 1 subagent" was animating, at a phase
    // in the bullet's off half. Its clock starts at that Enter.
    var ctx = surfaceTestContext(&input);
    ctx.pending_prompt_activity = true;
    ctx.waiting_clock = .{ .started_ms = 20_000 };
    ctx.now_ms = 20_000;
    ctx.shimmer_pos = 4;
    try std.testing.expect(!render_request.markerBlinkVisible(ctx.shimmer_pos));

    var frame = try prepareSurfaceFooterFrameWithReservation(alloc, &shell, &metrics, &force_redraw, null, ctx, .{}, FrameInvalidationSet.empty());
    defer frame.deinit(alloc);
    try std.testing.expectEqualStrings("• Working (0s)", frame.label());

    var shadow = try vt_emulator.Grid.init(alloc, 80, 24);
    defer shadow.deinit();
    var surface = try render_engine.frame_surface.FrameSurface.initFromShadow(alloc, frame.paint, shadow);
    defer surface.deinit();
    const painted = try shimmer_runtime.paintActivityIntoSurface(&surface, .{
        .label = frame.label(),
        .tool_label = frame.toolLabel(),
        .shimmer_pos = frame.shimmer_pos,
        .style = .live,
        .thinking_blink = frame.thinking_blink,
    });
    try std.testing.expect(painted.painted);
    try std.testing.expectEqual(@as(u21, '•'), surface.cellAt(painted.row, 1).?.codepoint);
}

fn surfaceTestShell(rows: u16, cols: u16) TranscriptRuntime {
    return .{
        .layout = .{
            .rows = rows,
            .cols = cols,
            .content_bottom = @max(rows -| 4, 1),
            .divider_top_row = @max(rows -| 3, 1),
            .input_row = @max(rows -| 2, 1),
            .divider_bottom_row = @max(rows -| 1, 1),
            .hint_row = rows,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = @min(@as(u16, 10), rows),
        .cursor_col = 1,
    };
}

fn expectMeasuredPickerRows(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
    expected_kind: PickerKind,
    expected_rows: u16,
) !void {
    var measurement = try measureSurfaceFooter(alloc, shell, approval, ctx);
    defer measurement.deinit(alloc);

    try std.testing.expect(measurement.show_picker);
    try std.testing.expectEqual(expected_kind, measurement.picker_kind);
    try std.testing.expectEqual(expected_rows, measurement.picker_rows);
}

test "surface footer measurement preserves the narrow tool activity projection" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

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
        .last_visible_transcript_tail_kind = .tool_status,
    };
    defer shell.deinit(alloc);

    const approval = ApprovalPrompt{};
    const ctx: RenderContext = .{
        .stream = .{ .active = true, .last_activity_kind = .read, .read_count = 1 },
        .has_api_key = true,
        .model = "gpt-5.1",
        .activity = .{ .tool_slot = .{
            .entry_id = 123,
            .fallback_label = "reading src/main.zig",
            .active = true,
            .kind = .read,
        } },
        .input = &input,
    };

    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
    defer measurement.deinit(alloc);

    try std.testing.expect(measurement.active_label_present);
    switch (measurement.activity_projection) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqual(ActivityProjection.Tone.thinking, thinking.tone);
            try std.testing.expectEqualStrings("• Working", thinking.label);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "surface footer measurement preserves route recovery status tone" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    var shell = TranscriptRuntime{};
    defer shell.deinit(alloc);

    const approval = ApprovalPrompt{};
    const ctx = RenderContext{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .activity = .{ .turn_thinking = .{
            .label = "⚠ blocked · content filter",
            .tone = .danger,
        } },
        .input = &input,
    };

    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
    defer measurement.deinit(alloc);

    try std.testing.expect(measurement.active_label_present);
    switch (measurement.activity_projection) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqual(ActivityProjection.Tone.danger, thinking.tone);
            try std.testing.expectEqualStrings("⚠ blocked · content filter", thinking.label);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "surface footer measurement keeps clipped command status transcript-owned" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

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
        .last_visible_transcript_tail_kind = .assistant_turn,
    };
    defer shell.deinit(alloc);

    var metrics = Metrics{};
    try shell.writeTranscript(alloc, &metrics, "one\ntwo\nthree\nfour\n", true);
    const status_id = try shell.appendRawTranscriptEntryClassified(alloc, "running read-only tools\n", .tool_status);
    shell.last_viewport_selection = .{
        .top_row = 1,
        .bottom_row = 20,
        .start_line = 6,
        .partial_skip_rows = 0,
        .line_count = 1,
        .last_visible_row = 1,
        .tail_kind = .assistant_turn,
    };
    try std.testing.expect(shell.rowForEntryId(status_id) == null);

    const approval = ApprovalPrompt{};
    const ctx: RenderContext = .{
        .stream = .{
            .active = true,
            .command_count = 1,
            .last_activity_kind = .command,
            .token_progress = .{ .input_tokens = 10, .output_tokens = 20 },
        },
        .has_api_key = true,
        .model = "gpt-5.1",
        .activity = .{ .tool_slot = .{
            .entry_id = status_id,
            .fallback_label = "running read-only tools",
            .active = true,
            .kind = .command,
        } },
        .input = &input,
    };

    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
    defer measurement.deinit(alloc);

    try std.testing.expect(measurement.active_label_present);
    switch (measurement.activity_projection) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqual(ActivityProjection.Tone.thinking, thinking.tone);
            try std.testing.expectEqualStrings("• Working (↑10 ↓20)", thinking.label);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "surface footer measurement reserves rows for vertical slash completions" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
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
    defer shell.deinit(alloc);

    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), surfaceTestContext(&input));
    defer measurement.deinit(alloc);

    try std.testing.expect(measurement.show_picker);
    try std.testing.expectEqual(PickerKind.slash, measurement.picker_kind);
    try std.testing.expect(measurement.picker_rows > 1);
    try std.testing.expect(measurement.footer_extra >= measurement.picker_rows + 1);
}

test "surface footer measurement reserves six inline skill choices" {
    const alloc = std.testing.allocator;
    const skills = [_]@import("../../core/skills/skill_runtime.zig").Skill{
        .{ .name = "one", .description = "", .path = "/tmp/one", .source = .global_fx },
        .{ .name = "two", .description = "", .path = "/tmp/two", .source = .global_fx },
        .{ .name = "three", .description = "", .path = "/tmp/three", .source = .global_fx },
        .{ .name = "four", .description = "", .path = "/tmp/four", .source = .global_fx },
        .{ .name = "five", .description = "", .path = "/tmp/five", .source = .global_fx },
        .{ .name = "six", .description = "", .path = "/tmp/six", .source = .global_fx },
        .{ .name = "seven", .description = "", .path = "/tmp/seven", .source = .global_fx },
    };
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "$");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var shell = surfaceTestShell(24, 80);
    defer shell.deinit(alloc);
    var ctx = surfaceTestContext(&input);
    ctx.skills_menu = .{
        .active = true,
        .items = &skills,
    };

    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
    defer measurement.deinit(alloc);
    try std.testing.expect(measurement.show_picker);
    try std.testing.expectEqual(PickerKind.skills, measurement.picker_kind);
    try std.testing.expectEqual(@as(u16, 8), measurement.picker_rows);
}

test "surface footer omits the picker for zero slash results" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "/not-a-command");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var shell = surfaceTestShell(24, 80);
    defer shell.deinit(alloc);

    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), surfaceTestContext(&input));
    defer measurement.deinit(alloc);

    try std.testing.expect(!measurement.show_picker);
    try std.testing.expectEqual(@as(usize, 0), measurement.slash_completion_count);
    try std.testing.expectEqual(@as(u16, 0), measurement.picker_rows);
    try std.testing.expectEqual(@as(u16, 0), measurement.footer_extra);
    try std.testing.expect(measurement.slash_menu_layout == null);
}

test "surface footer measurement reserves capped picker rows for active list pickers" {
    const alloc = std.testing.allocator;
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);

    const expected_rows = input_presentation.max_model_picker_rows;

    var slash_input = InputRuntime{};
    defer slash_input.deinit(alloc);
    try slash_input.edit_state.input.appendSlice(alloc, "/fe");
    slash_input.edit_state.cursor = slash_input.edit_state.input.items.len;
    var slash_shell = surfaceTestShell(24, 80);
    defer slash_shell.deinit(alloc);
    try expectMeasuredPickerRows(
        alloc,
        &slash_shell,
        approval.projection(),
        surfaceTestContext(&slash_input),
        .slash,
        input_presentation.max_model_picker_rows + 2,
    );

    var model_input = InputRuntime{};
    defer model_input.deinit(alloc);
    var model_shell = surfaceTestShell(24, 80);
    defer model_shell.deinit(alloc);
    var model_ctx = surfaceTestContext(&model_input);
    model_ctx.model_query_active = true;
    model_ctx.model_completions = &.{"gpt-test-model"};
    try expectMeasuredPickerRows(alloc, &model_shell, approval.projection(), model_ctx, .model_stage, expected_rows);

    var model_empty_shell = surfaceTestShell(24, 80);
    defer model_empty_shell.deinit(alloc);
    model_ctx.model_completions = &.{};
    model_ctx.model_completions_loading = true;
    try expectMeasuredPickerRows(alloc, &model_empty_shell, approval.projection(), model_ctx, .model_stage, expected_rows);

    var file_input = InputRuntime{};
    defer file_input.deinit(alloc);
    var file_shell = surfaceTestShell(24, 80);
    defer file_shell.deinit(alloc);
    var file_ctx = surfaceTestContext(&file_input);
    file_ctx.file_query_active = true;
    file_ctx.file_completions = &.{.{ .path = "src/main.zig", .kind = .file, .matched_spans = &.{} }};
    // The file picker grows to ten rows on a 24-row terminal.
    const file_rows: u16 = 10;
    try expectMeasuredPickerRows(alloc, &file_shell, approval.projection(), file_ctx, .file, file_rows);

    var file_empty_shell = surfaceTestShell(24, 80);
    defer file_empty_shell.deinit(alloc);
    file_ctx.file_completions = &.{};
    file_ctx.file_completions_failed = true;
    try expectMeasuredPickerRows(alloc, &file_empty_shell, approval.projection(), file_ctx, .file, file_rows);
}

test "surface footer exposes file picker while a response streams" {
    const alloc = std.testing.allocator;
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = surfaceTestShell(24, 80);
    defer shell.deinit(alloc);
    var ctx = surfaceTestContext(&input);
    ctx.stream.active = true;
    ctx.file_query_active = true;
    ctx.file_completions = &.{.{ .path = "src/main.zig", .kind = .file, .matched_spans = &.{} }};

    var visible = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
    defer visible.deinit(alloc);
    try std.testing.expect(visible.show_picker);
    try std.testing.expectEqual(PickerKind.file, visible.picker_kind);
    try std.testing.expect(visible.picker_rows > 0);
}

test "surface footer exposes model picker while a response streams" {
    const alloc = std.testing.allocator;
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = surfaceTestShell(24, 80);
    defer shell.deinit(alloc);
    var ctx = surfaceTestContext(&input);
    ctx.stream.active = true;
    ctx.model_query_active = true;
    ctx.model_completions = &.{"provider/visible-model"};

    var visible = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
    defer visible.deinit(alloc);
    try std.testing.expect(visible.show_picker);
    try std.testing.expectEqual(PickerKind.model_stage, visible.picker_kind);
    try std.testing.expect(visible.picker_rows > 0);
}

test "the footer draws /fork's question over the sign-in picker, and the picker over /fork's list" {
    const auth_runtime = @import("../../core/auth/auth_runtime.zig");
    const session_adapter = @import("../../core/session/session_adapter.zig");
    const alloc = std.testing.allocator;
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var prompt = "first".*;
    const points = [_]session_adapter.Session.ForkPoint{.{ .turn = 1, .prompt = &prompt }};
    for ([_]?usize{ 1, null }) |question| {
        errdefer std.debug.print("question={?d}\n", .{question});
        var shell = surfaceTestShell(24, 80);
        defer shell.deinit(alloc);
        var ctx = surfaceTestContext(&input);
        ctx.auth_picker = .{
            .active = true,
            .available_sources = auth_runtime.SourceSet.initOne(.fx_login),
            .selected_choice = null,
            .active_source = null,
            .include_skip = false,
        };
        ctx.fork_menu = .{ .points = &points, .question = question };
        var footer = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
        defer footer.deinit(alloc);
        try std.testing.expect(footer.show_picker);
        try std.testing.expectEqual(if (question != null) PickerKind.fork else PickerKind.auth, footer.picker_kind);
    }
}

/// Writes the hint row of the footer that `approval` and `ctx` draw, as a
/// terminal shows it, to `out`.
fn surfaceTestHintRow(alloc: Allocator, approval: ?ApprovalProjection, ctx: RenderContext, out: *std.ArrayList(u8)) !void {
    const vt_emulator = @import("../../core/terminal/engine.zig");
    const cols: u16 = 100;
    var shell = surfaceTestShell(24, cols);
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var force_redraw = false;
    var frame = try prepareSurfaceFooterFrameWithReservation(
        alloc,
        &shell,
        &metrics,
        &force_redraw,
        approval,
        ctx,
        .{},
        FrameInvalidationSet.empty(),
    );
    defer frame.deinit(alloc);
    for (frame.composed.rows.items) |row| {
        if (row.row != frame.paint.footer.hint) continue;
        var grid = try vt_emulator.Grid.init(alloc, cols, 1);
        defer grid.deinit();
        try grid.feed(row.text.items);
        return grid.rowTextTrimmed(1, out);
    }
    return error.TestUnexpectedResult;
}

test "the hint row names the sign-in picker's keys only while the footer draws the picker or its key field" {
    const auth_runtime = @import("../../core/auth/auth_runtime.zig");
    const question_prompt = @import("../../core/agent/question_prompt.zig");
    const session_adapter = @import("../../core/session/session_adapter.zig");
    const wait_card = @import("../../core/agent/wait_card.zig");
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var no_approval = ApprovalPrompt{};
    defer no_approval.deinit(alloc);
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, .{ .label = "shell.run echo over the picker" }));

    // A background step opened the team picker, as a subagent's expired
    // sign-in does.
    const team_picker: auth_runtime.PickerView = .{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = .fx_login,
        .include_skip = false,
        .stage = .change_team,
        .fx_login_session_available = true,
    };
    var key_field = team_picker;
    key_field.stage = .api_key;
    key_field.api_key_inline = true;
    const team_hint = "type to search     ↑↓ navigate     enter use     esc back";
    const key_hint = "enter saves";
    const model_line = "gpt-5.1";

    var card: wait_card.WaitCardPrompt = .{};
    var status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = .sign_in };
    const reason = "Sign-in expired";
    @memcpy(status.text.bytes[0..reason.len], reason);
    status.text.len = reason.len;
    _ = card.sync(1, status, "helper");

    var question = question_prompt.QuestionPrompt{};
    defer question.deinit(alloc);
    const options = [_]types.QuestionOption{ .{ .label = "Alpha" }, .{ .label = "Bravo" } };
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Which way?", .options = &options }};
    try question.syncFrom(alloc, &entries);

    var prompt = "first".*;
    const points = [_]session_adapter.Session.ForkPoint{.{ .turn = 1, .prompt = &prompt }};

    const Cover = enum { none, wait_card, question, approval, fork_question, turn, turn_waits_for_sign_in };
    const cases = [_]struct {
        picker: auth_runtime.PickerView,
        cover: Cover,
        shows: []const u8,
        hides: ?[]const u8,
    }{
        .{ .picker = team_picker, .cover = .none, .shows = team_hint, .hides = model_line },
        // The card covers the picker and takes its keys, so the hint row
        // says the model, as under the card alone.
        .{ .picker = team_picker, .cover = .wait_card, .shows = model_line, .hides = team_hint },
        .{ .picker = team_picker, .cover = .question, .shows = "enter answer", .hides = team_hint },
        .{ .picker = team_picker, .cover = .approval, .shows = "esc", .hides = team_hint },
        .{ .picker = team_picker, .cover = .fork_question, .shows = "enter yes", .hides = team_hint },
        // A running turn keeps its credential, so the picker waits unseen
        // (`composer_menu.SignInPicker`).
        .{ .picker = team_picker, .cover = .turn, .shows = model_line, .hides = team_hint },
        .{ .picker = team_picker, .cover = .turn_waits_for_sign_in, .shows = team_hint, .hides = null },
        // The key field shows with the composer, and takes the keys under a
        // running turn too, but not under a prompt.
        .{ .picker = key_field, .cover = .none, .shows = key_hint, .hides = null },
        .{ .picker = key_field, .cover = .turn, .shows = key_hint, .hides = null },
        .{ .picker = key_field, .cover = .wait_card, .shows = model_line, .hides = key_hint },
    };
    for (cases) |case| {
        errdefer std.debug.print("stage={t} cover={t}\n", .{ case.picker.stage, case.cover });
        var ctx = surfaceTestContext(&input);
        ctx.auth_picker = case.picker;
        switch (case.cover) {
            .none, .approval => {},
            .wait_card => ctx.wait_card = &card,
            .question => ctx.question = question.projection(),
            .fork_question => ctx.fork_menu = .{ .points = &points, .question = 1 },
            .turn => ctx.stream.active = true,
            .turn_waits_for_sign_in => {
                ctx.stream.active = true;
                ctx.auth_picker_during_turn = true;
            },
        }
        const shown_approval = if (case.cover == .approval) approval.projection() else no_approval.projection();
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try surfaceTestHintRow(alloc, shown_approval, ctx, &row);
        errdefer std.debug.print("hint row: {s}\n", .{row.items});
        try std.testing.expect(std.mem.find(u8, row.items, case.shows) != null);
        if (case.hides) |hidden| try std.testing.expect(std.mem.find(u8, row.items, hidden) == null);
    }
}

/// How a test prepares the footer frame: in one step, or as the app does
/// each frame, measured first and painted on the solved layout.
const SurfaceTestFramePath = enum { reservation, measured };

/// Writes every row of the footer that `approval` and `ctx` draw on `path`,
/// as a terminal shows them, one line each, to `screen`, and its hint row to
/// `hint`.
fn surfaceTestFooterScreen(
    alloc: Allocator,
    path: SurfaceTestFramePath,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
    screen: *std.ArrayList(u8),
    hint: *std.ArrayList(u8),
) !void {
    const vt_emulator = @import("../../core/terminal/engine.zig");
    const cols: u16 = 100;
    var shell = surfaceTestShell(24, cols);
    defer shell.deinit(alloc);
    var force_redraw = false;
    var frame = switch (path) {
        .reservation => reservation: {
            var metrics = Metrics{};
            break :reservation try prepareSurfaceFooterFrameWithReservation(
                alloc,
                &shell,
                &metrics,
                &force_redraw,
                approval,
                ctx,
                .{},
                FrameInvalidationSet.empty(),
            );
        },
        .measured => measured: {
            var measurement = try measureSurfaceFooter(alloc, &shell, approval, ctx);
            defer measurement.deinit(alloc);
            const solved = render_engine.frame_layout.solve(.{
                .terminal = shell.layout,
                .owned_top = shell.owned_top_row,
                .footer = measurement.frameLayoutMeasurement(),
                .transcript = .{ .natural_visual_rows = 0 },
            });
            const footer_rows = measurement.frameLayoutRows(shell.layout.rows, solved.footer_area.top);
            const plan = solved.toPaintPlan(.{
                .footer_rows = footer_rows,
                .viewport = currentSurfaceFooterTranscriptState(&shell).selection,
                .activity = .none,
                .cursor_target = .{ .row = footer_rows.input_base, .col = 1, .visible = true },
            });
            break :measured try prepareMeasuredSurfaceFooterFrameForPlan(
                alloc,
                &shell,
                &force_redraw,
                approval,
                ctx,
                &measurement,
                plan,
                FrameInvalidationSet.empty(),
            );
        },
    };
    defer frame.deinit(alloc);
    for (frame.composed.rows.items) |row| {
        var grid = try vt_emulator.Grid.init(alloc, cols, 1);
        defer grid.deinit();
        try grid.feed(row.text.items);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(alloc);
        try grid.rowTextTrimmed(1, &line);
        try screen.appendSlice(alloc, line.items);
        try screen.append(alloc, '\n');
        if (row.row == frame.paint.footer.hint) try hint.appendSlice(alloc, line.items);
    }
}

test "the key field, and its row while the key saves, shows in the composer column under a running turn too, and the field shows under no prompt" {
    const auth_runtime = @import("../../core/auth/auth_runtime.zig");
    const provider_picker_catalog = @import("../../core/auth/provider_picker_catalog.zig");
    const question_prompt = @import("../../core/agent/question_prompt.zig");
    const wait_card = @import("../../core/agent/wait_card.zig");
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var no_approval = ApprovalPrompt{};
    defer no_approval.deinit(alloc);
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, .{ .label = "shell.run echo over the field" }));

    // A hidden subagent's worker opened the Gemini key prompt, so the
    // composer holds its line and the column holds the masked field with
    // three bytes typed.
    const key_field: auth_runtime.PickerView = .{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .api_key,
        .api_key_inline = true,
        .api_key_mask_count = 3,
    };
    var field_buf: [provider_picker_catalog.max_key_field_bytes]u8 = undefined;
    const field_label = provider_picker_catalog.writeKeyField(&field_buf, 3);
    const field_items = [_][]const u8{field_label};
    const provider_items = [_][]const u8{ "vercel", "google" };
    const no_annotations = [_][]const u8{ "", "" };
    const field_row = "\u{2022}\u{2022}\u{2022}";
    const key_hint = "enter saves";
    const model_line = "gpt-5.1";

    var card: wait_card.WaitCardPrompt = .{};
    var status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = .quota };
    const reason = "Out of credits";
    @memcpy(status.text.bytes[0..reason.len], reason);
    status.text.len = reason.len;
    _ = card.sync(1, status, "payer");

    var question = question_prompt.QuestionPrompt{};
    defer question.deinit(alloc);
    const options = [_]types.QuestionOption{ .{ .label = "Alpha" }, .{ .label = "Bravo" } };
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Which way?", .options = &options }};
    try question.syncFrom(alloc, &entries);

    // Enter handed the key to the save thread: the sign-in picker left the
    // key stage, and the column says the key saves until the save ends
    // (`provider_picker_runtime.settleKeyColumn`).
    const saving_row = "saving the key...";
    const saving_items = [_][]const u8{saving_row};

    const Column = enum { key_field, key_saving, provider_list };
    const Cover = enum { none, turn, wait_card, question, approval };
    const cases = [_]struct {
        column: Column,
        cover: Cover,
        shows: []const []const u8,
        hides: []const []const u8,
    }{
        // The key field takes every key while it shows, whatever the turn
        // does, so the column draws it and the hint row names its keys.
        .{ .column = .key_field, .cover = .none, .shows = &.{ field_row, key_hint }, .hides = &.{model_line} },
        .{ .column = .key_field, .cover = .turn, .shows = &.{ field_row, key_hint }, .hides = &.{model_line} },
        // A prompt over the field takes its keys, so neither shows.
        .{ .column = .key_field, .cover = .wait_card, .shows = &.{model_line}, .hides = &.{ field_row, key_hint } },
        .{ .column = .key_field, .cover = .question, .shows = &.{"enter answer"}, .hides = &.{ field_row, key_hint } },
        .{ .column = .key_field, .cover = .approval, .shows = &.{"esc"}, .hides = &.{ field_row, key_hint } },
        // The column stays in the composer while its key saves, so its row
        // says so whatever the turn does.
        .{ .column = .key_saving, .cover = .none, .shows = &.{saving_row}, .hides = &.{} },
        .{ .column = .key_saving, .cover = .turn, .shows = &.{saving_row}, .hides = &.{} },
        // The `/provider` list moves no row while a turn runs, so it hides.
        .{ .column = .provider_list, .cover = .none, .shows = &.{"google"}, .hides = &.{} },
        .{ .column = .provider_list, .cover = .turn, .shows = &.{model_line}, .hides = &.{"google"} },
    };
    for (cases) |case| {
        var ctx = surfaceTestContext(&input);
        ctx.provider_query_active = true;
        switch (case.column) {
            .key_field => {
                try input.textReplacementState().replace(alloc, "/provider google api-key ");
                ctx.auth_picker = key_field;
                ctx.provider_picker_stage = .api_key;
                ctx.provider_picker_completions = &field_items;
                ctx.provider_picker_annotations = no_annotations[0..1];
            },
            .key_saving => {
                try input.textReplacementState().replace(alloc, "/provider google api-key ");
                ctx.provider_picker_stage = .api_key;
                ctx.provider_picker_completions = &saving_items;
                ctx.provider_picker_annotations = no_annotations[0..1];
            },
            .provider_list => {
                try input.textReplacementState().replace(alloc, "/provider ");
                ctx.provider_picker_stage = .provider;
                ctx.provider_picker_completions = &provider_items;
                ctx.provider_picker_annotations = &no_annotations;
            },
        }
        switch (case.cover) {
            .none, .approval => {},
            .turn => ctx.stream.active = true,
            .wait_card => ctx.wait_card = &card,
            .question => ctx.question = question.projection(),
        }
        const shown_approval = if (case.cover == .approval) approval.projection() else no_approval.projection();
        for (std.enums.values(SurfaceTestFramePath)) |path| {
            var screen: std.ArrayList(u8) = .empty;
            defer screen.deinit(alloc);
            var hint: std.ArrayList(u8) = .empty;
            defer hint.deinit(alloc);
            try surfaceTestFooterScreen(alloc, path, shown_approval, ctx, &screen, &hint);
            for (case.shows) |text| {
                // The hint row names the field's keys exactly when the
                // column draws the field.
                const where = if (std.mem.eql(u8, text, key_hint)) hint.items else screen.items;
                try std.testing.expect(std.mem.find(u8, where, text) != null);
            }
            for (case.hides) |text| try std.testing.expect(std.mem.find(u8, screen.items, text) == null);
        }
    }
}

test "the footer reads each surface of its menu block as composer_menu names it" {
    const auth_runtime = @import("../../core/auth/auth_runtime.zig");
    const session_adapter = @import("../../core/session/session_adapter.zig");
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var prompt = "first".*;
    const points = [_]session_adapter.Session.ForkPoint{.{ .turn = 1, .prompt = &prompt }};
    // The footer draws the first open surface in `Surface`'s order
    // (`composer_menu.topOf`), and the keys go to the one `Menus.top` reads
    // from the same order, so each surface must read as itself here.
    for (std.enums.values(composer_menu.Surface)) |surface| {
        var ctx = surfaceTestContext(&input);
        switch (surface) {
            .sign_in => ctx.auth_picker = .{
                .active = true,
                .available_sources = auth_runtime.SourceSet.initOne(.fx_login),
                .selected_choice = null,
                .active_source = null,
                .include_skip = false,
            },
            .agents => ctx.agents_menu.search = "x",
            .settings => ctx.settings_menu.active = true,
            .mcp => ctx.mcp_host_menu.state.active = true,
            .monitors => ctx.monitor_menu.state.active = true,
            .help => ctx.help_menu.active = true,
            .sessions => ctx.session_menu.active = true,
            .fork_question => ctx.fork_menu = .{ .points = &points, .question = 1 },
            .fork => ctx.fork_menu.points = &points,
            .model => ctx.model_menu.active = true,
            .effort => ctx.effort_menu.active = true,
            .usage => ctx.usage_menu.active = true,
            .skills => ctx.skills_menu.active = true,
        }
        try std.testing.expectEqual(composer_menu.SurfaceSet.initOne(surface), openMenuBlockSurfaces(ctx));
    }
}

// The frame draws no surface while the transcript shows (`viewer_active`), so
// this pins the projection itself: it must place the picker where the input
// side does (`composer_menu.Menus.signInPlace`), or a reader of the place
// that the frame does not gate would show a picker the keys never reach.
test "the footer places the sign-in picker and its key field as hidden under the full transcript" {
    const auth_runtime = @import("../../core/auth/auth_runtime.zig");
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    const menu: auth_runtime.PickerView = .{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
    };
    var key_field = menu;
    key_field.stage = .api_key;
    key_field.api_key_inline = true;
    const cases = [_]struct { picker: auth_runtime.PickerView, place: composer_menu.SignInPicker.Place }{
        .{ .picker = menu, .place = .menu_block },
        .{ .picker = key_field, .place = .composer },
    };
    for (cases) |case| {
        var ctx = surfaceTestContext(&input);
        ctx.auth_picker = case.picker;
        try std.testing.expectEqual(case.place, signInPickerOf(ctx).place());
        ctx.transcript_depth = .full;
        try std.testing.expectEqual(composer_menu.SignInPicker.Place.hidden, signInPickerOf(ctx).place());
    }
}

test "surface footer measurement reserves only the compact auth picker rows" {
    const auth_runtime = @import("../../core/auth/auth_runtime.zig");
    const alloc = std.testing.allocator;
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = surfaceTestShell(24, 80);
    defer shell.deinit(alloc);
    var ctx = surfaceTestContext(&input);
    ctx.auth_picker = auth_runtime.PickerView{
        .active = true,
        .available_sources = auth_runtime.SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login }),
        .selected_choice = .{ .source = .fx_login },
        .active_source = .fx_login,
        .include_skip = false,
    };

    try expectMeasuredPickerRows(
        alloc,
        &shell,
        approval.projection(),
        ctx,
        .auth,
        picker_presentation.authPickerReservedRows(ctx.auth_picker, 24, 0, 0),
    );
}

test "surface footer places the cursor after the Vercel team query" {
    const auth_runtime = @import("../../core/auth/auth_runtime.zig");
    const login_flow = @import("../../core/auth/login_flow.zig");
    const alloc = std.testing.allocator;
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = surfaceTestShell(24, 80);
    defer shell.deinit(alloc);
    var team_id = "team_123".*;
    var team_slug = "example-internal-team".*;
    var team_name = "Example Internal Team".*;
    const teams = [_]login_flow.Team{.{
        .id = &team_id,
        .slug = &team_slug,
        .name = &team_name,
    }};
    var ctx = surfaceTestContext(&input);
    ctx.auth_picker = auth_runtime.PickerView{
        .active = true,
        .available_sources = auth_runtime.SourceSet.initOne(.fx_login),
        .selected_choice = .{ .team = 0 },
        .active_source = .fx_login,
        .include_skip = false,
        .stage = .change_team,
        .fx_login_session_available = true,
        .teams = &teams,
        .team_query = "play",
    };

    var metrics = Metrics{};
    var force_redraw = false;
    var frame = try prepareSurfaceFooterFrameWithReservation(
        alloc,
        &shell,
        &metrics,
        &force_redraw,
        approval.projection(),
        ctx,
        .{},
        FrameInvalidationSet.empty(),
    );
    defer frame.deinit(alloc);

    try std.testing.expectEqual(frame.paint.footer.picker_start, frame.composed.cursor.row);
    try std.testing.expectEqual(@as(u16, 27), frame.composed.cursor.col);
    try std.testing.expect(frame.composed.cursor_visible);
}

fn expectHiddenCursorOnLastFooterRow(
    alloc: Allocator,
    rows: u16,
    cols: u16,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
) !void {
    var shell = surfaceTestShell(rows, cols);
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var force_redraw = false;
    var frame = try prepareSurfaceFooterFrameWithReservation(
        alloc,
        &shell,
        &metrics,
        &force_redraw,
        approval,
        ctx,
        .{},
        FrameInvalidationSet.empty(),
    );
    defer frame.deinit(alloc);

    // A short terminal can plan the hint row below the screen; the cursor
    // waits on the footer's last row that is on screen.
    const last_footer_row = @min(frame.paint.footer.hint, rows);
    try std.testing.expect(!frame.composed.cursor_visible);
    try std.testing.expectEqual(last_footer_row, frame.composed.cursor.row);
    try std.testing.expectEqual(@as(u16, 1), frame.composed.cursor.col);
    const target = frame.paint.cursor_target.?;
    try std.testing.expectEqual(last_footer_row, target.row);
    try std.testing.expect(!target.visible);

    // The live frame checks a hidden cursor's bounds too, which
    // `PaintPlan.validate` does not.
    const vt_emulator = @import("../../core/terminal/engine.zig");
    var shadow = try vt_emulator.Grid.init(alloc, cols, rows);
    defer shadow.deinit();
    var surface = try render_engine.frame_surface.FrameSurface.initFromShadow(alloc, frame.paint, shadow);
    defer surface.deinit();
    _ = try footer_viewport.paintFooterIntoSurface(&surface, &frame.composed);
    try surface.validate();
}

test "surface footer parks the hidden cursor on the hint row under a prompt" {
    // Phone terminal apps scroll the view only far enough to keep the cursor
    // above the on-screen keyboard, so a cursor at a tall prompt's top row
    // leaves its options under the keyboard.
    const question_prompt = @import("../../core/agent/question_prompt.zig");
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var no_approval = ApprovalPrompt{};
    defer no_approval.deinit(alloc);

    const description = "First line.\n\nSecond line.\n\nThird line.";
    const short_options = [_]types.QuestionOption{ .{ .label = "Alpha" }, .{ .label = "Bravo" } };
    const tall_options = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = description },
        .{ .label = "Bravo", .description = description },
        .{ .label = "Charlie", .description = description },
        .{ .label = "Delta", .description = description },
        .{ .label = "Echo", .description = description },
        .{ .label = "Foxtrot", .description = description },
    };
    const tall_question =
        \\Which way should we go?
        \\
        \\- line 01 of a long question
        \\- line 02 of a long question
        \\- line 03 of a long question
        \\- line 04 of a long question
        \\- line 05 of a long question
        \\- line 06 of a long question
        \\- line 07 of a long question
        \\- line 08 of a long question
        \\- line 09 of a long question
        \\- line 10 of a long question
        \\- line 11 of a long question
        \\- line 12 of a long question
        \\- line 13 of a long question
        \\- line 14 of a long question
        \\- line 15 of a long question
        \\- line 16 of a long question
        \\- line 17 of a long question
        \\- line 18 of a long question
        \\- line 19 of a long question
        \\- line 20 of a long question
    ;
    const batches = [_][1]types.QuestionBatchEntry{
        .{.{ .question = "Which way?", .options = &short_options, .markdown = true }},
        .{.{ .question = tall_question, .options = &tall_options, .markdown = true }},
    };
    const sizes = [_][2]u16{ .{ 24, 80 }, .{ 12, 60 }, .{ 40, 120 }, .{ 7, 80 }, .{ 6, 60 }, .{ 5, 40 }, .{ 4, 80 }, .{ 3, 60 }, .{ 2, 40 }, .{ 1, 20 } };

    for (&batches) |*batch| {
        var prompt = question_prompt.QuestionPrompt{};
        defer prompt.deinit(alloc);
        try prompt.syncFrom(alloc, batch);
        var ctx = surfaceTestContext(&input);
        for (sizes) |size| {
            ctx.question = prompt.projection();
            try expectHiddenCursorOnLastFooterRow(alloc, size[0], size[1], no_approval.projection(), ctx);
        }
        // The type-your-own slot draws its own cursor cell.
        prompt.moveChoice(-1);
        ctx.question = prompt.projection();
        try std.testing.expect(prompt.isFreeformSelected());
        for (sizes) |size| {
            try expectHiddenCursorOnLastFooterRow(alloc, size[0], size[1], no_approval.projection(), ctx);
        }
    }

    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, .{ .label = "shell.run echo hidden cursor" }));
    for (sizes) |size| {
        try expectHiddenCursorOnLastFooterRow(alloc, size[0], size[1], approval.projection(), surfaceTestContext(&input));
    }
}

test "surface footer keeps the Vercel team query and cursor in bounds at 1 to 4 rows" {
    const auth_runtime = @import("../../core/auth/auth_runtime.zig");
    const alloc = std.testing.allocator;
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var input = InputRuntime{};
    defer input.deinit(alloc);

    for ([_]u16{ 1, 2, 3, 4 }) |rows| {
        var shell = surfaceTestShell(rows, 80);
        defer shell.deinit(alloc);
        shell.layout.content_bottom = 1;
        shell.layout.divider_top_row = 1;
        shell.layout.input_row = @min(rows, 2);
        shell.layout.divider_bottom_row = @min(rows, 3);
        shell.layout.hint_row = rows;
        shell.cursor_row = 1;
        var ctx = surfaceTestContext(&input);
        ctx.auth_picker = auth_runtime.PickerView{
            .active = true,
            .available_sources = .empty,
            .selected_choice = null,
            .active_source = .fx_login,
            .include_skip = false,
            .stage = .change_team,
            .fx_login_session_available = true,
            .team_query = "play",
        };
        var metrics = Metrics{};
        var force_redraw = false;
        const reservation = try resolveSurfaceFooterReservation(
            alloc,
            &shell,
            &force_redraw,
            approval.projection(),
            ctx,
            currentSurfaceFooterTranscriptState(&shell),
        );
        var frame = try prepareSurfaceFooterFrameWithReservation(
            alloc,
            &shell,
            &metrics,
            &force_redraw,
            approval.projection(),
            ctx,
            reservation,
            FrameInvalidationSet.empty(),
        );
        defer frame.deinit(alloc);
        try std.testing.expect(frame.composed.cursor.row >= 1 and frame.composed.cursor.row <= rows);
        try std.testing.expect(frame.composed.cursor.col >= 1 and frame.composed.cursor.col <= 80);
        if (rows >= 3) {
            try std.testing.expectEqual(frame.paint.footer.picker_start, frame.composed.cursor.row);
        }
    }
}

test "surface footer renders menus and viewers at 1 to 4 rows with cursor in bounds" {
    const wait_card = @import("../../core/agent/wait_card.zig");
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var card: wait_card.WaitCardPrompt = .{};
    var status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = .quota };
    const reason = "Out of credits";
    @memcpy(status.text.bytes[0..reason.len], reason);
    status.text.len = reason.len;
    _ = card.sync(1, status, "payer");

    const Surface = enum { composer, slash, help, settings, statusline, wait_card, full_transcript };
    for ([_]u16{ 1, 2, 3, 4 }) |rows| {
        for ([_]Surface{ .composer, .slash, .help, .settings, .statusline, .wait_card, .full_transcript }) |surface| {
            var shell = surfaceTestShell(rows, 80);
            defer shell.deinit(alloc);
            var ctx = surfaceTestContext(&input);
            try input.textReplacementState().replace(alloc, if (surface == .slash) "/he" else "");
            switch (surface) {
                .composer, .slash => {},
                .help => ctx.help_menu.active = true,
                .settings => ctx.settings_menu.active = true,
                .statusline => ctx.statusline_menu.active = true,
                .wait_card => ctx.wait_card = &card,
                .full_transcript => ctx.transcript_depth = .full,
            }
            var metrics = Metrics{};
            var force_redraw = false;
            const reservation = try resolveSurfaceFooterReservation(
                alloc,
                &shell,
                &force_redraw,
                null,
                ctx,
                currentSurfaceFooterTranscriptState(&shell),
            );
            var frame = try prepareSurfaceFooterFrameWithReservation(
                alloc,
                &shell,
                &metrics,
                &force_redraw,
                null,
                ctx,
                reservation,
                FrameInvalidationSet.empty(),
            );
            defer frame.deinit(alloc);
            try std.testing.expect(frame.composed.cursor.row >= 1 and frame.composed.cursor.row <= rows);
            try std.testing.expect(frame.composed.cursor.col >= 1 and frame.composed.cursor.col <= 80);
        }
    }
}

test "surface footer keeps the Vercel team query and cursor visible at minimum height" {
    const auth_runtime = @import("../../core/auth/auth_runtime.zig");
    const alloc = std.testing.allocator;
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = surfaceTestShell(5, 80);
    defer shell.deinit(alloc);
    var ctx = surfaceTestContext(&input);
    ctx.auth_picker = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = .fx_login,
        .include_skip = false,
        .stage = .change_team,
        .fx_login_session_available = true,
        .team_query = "play",
    };

    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
    defer measurement.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 1), measurement.picker_rows);

    var metrics = Metrics{};
    var force_redraw = false;
    const reservation = try resolveSurfaceFooterReservation(
        alloc,
        &shell,
        &force_redraw,
        approval.projection(),
        ctx,
        currentSurfaceFooterTranscriptState(&shell),
    );
    var frame = try prepareSurfaceFooterFrameWithReservation(
        alloc,
        &shell,
        &metrics,
        &force_redraw,
        approval.projection(),
        ctx,
        reservation,
        FrameInvalidationSet.empty(),
    );
    defer frame.deinit(alloc);

    var query_visible = false;
    for (frame.composed.rows.items) |row| {
        if (row.row == frame.paint.footer.picker_start) {
            query_visible = std.mem.find(u8, row.text.items, "Search: play") != null;
            break;
        }
    }
    try std.testing.expect(query_visible);
    try std.testing.expectEqual(frame.paint.footer.picker_start, frame.composed.cursor.row);
    try std.testing.expectEqual(@as(u16, 27), frame.composed.cursor.col);
    try std.testing.expect(frame.composed.cursor_visible);
}

test "surface footer keeps the selected auth source visible at minimum height" {
    const auth_runtime = @import("../../core/auth/auth_runtime.zig");
    const alloc = std.testing.allocator;
    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var ctx = surfaceTestContext(&input);
    ctx.auth_picker = auth_runtime.PickerView{
        .active = true,
        .available_sources = auth_runtime.SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login }),
        .selected_choice = .{ .source = .fx_login },
        .active_source = .ai_gateway_api_key,
        .include_skip = false,
        .stage = .switch_credential,
    };

    var shell = surfaceTestShell(5, 80);
    defer shell.deinit(alloc);
    shell.cursor_row = 1;

    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
    defer measurement.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 1), measurement.picker_rows);

    var metrics = Metrics{};
    var force_redraw = false;
    const reservation = try resolveSurfaceFooterReservation(
        alloc,
        &shell,
        &force_redraw,
        approval.projection(),
        ctx,
        currentSurfaceFooterTranscriptState(&shell),
    );
    var frame = try prepareSurfaceFooterFrameWithReservation(
        alloc,
        &shell,
        &metrics,
        &force_redraw,
        approval.projection(),
        ctx,
        reservation,
        FrameInvalidationSet.empty(),
    );
    defer frame.deinit(alloc);

    for (frame.composed.rows.items) |row| {
        if (std.mem.find(u8, row.text.items, "fx login") != null) return;
    }
    return error.SelectedAuthSourceNotVisible;
}

test "surface footer measurement caps active picker reservation in tiny terminals" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var shell = surfaceTestShell(8, 80);
    defer shell.deinit(alloc);

    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), surfaceTestContext(&input));
    defer measurement.deinit(alloc);

    try std.testing.expect(measurement.show_picker);
    try std.testing.expectEqual(PickerKind.slash, measurement.picker_kind);
    try std.testing.expect(measurement.picker_rows < input_presentation.max_model_picker_rows);
    try std.testing.expectEqual(@as(u16, 1), measurement.picker_rows);
    try std.testing.expect(!measurement.slash_menu_layout.?.show_header);
    try std.testing.expect(measurement.frameLayoutMeasurement().natural_rows <= shell.layout.rows);

    const rows = measurement.frameLayoutRows(shell.layout.rows, 1);
    try std.testing.expect(rows.hint <= shell.layout.rows);
}

test "footer reservation traces stale off-screen external clear" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "frame_plan");

    var input = InputRuntime{};
    defer input.deinit(alloc);
    const approval = ApprovalPrompt{};
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 6,
            .cols = 8,
            .content_bottom = 2,
            .divider_top_row = 3,
            .input_row = 4,
            .divider_bottom_row = 5,
            .hint_row = 6,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 1,
        .cursor_col = 1,
        .extra_input_rows = 1,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry.top = 9;

    var force_redraw = false;
    _ = try resolveSurfaceFooterReservation(
        alloc,
        &shell,
        &force_redraw,
        approval.projection(),
        surfaceTestContext(&input),
        currentSurfaceFooterTranscriptState(&shell),
    );

    try std.testing.expectEqual(@as(u16, 0), shell.extra_input_rows);
    try std.testing.expect(shell.footer_viewport.externally_invalidated);
    try std.testing.expect(shell.render_requests.pendingInvalidations().isEmpty());
    try std.testing.expect(force_redraw);

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 4096);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "footer_extra_invalidation_skip reason=external_clear top=9 rows=6 skip=off_screen_stale_footer") != null);
}

test "measured footer preparation skips stale off-screen invalidation and stays dirty" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "a\nb");
    input.edit_state.cursor = input.edit_state.input.items.len;

    const approval = ApprovalPrompt{};
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 6,
            .cols = 8,
            .content_bottom = 2,
            .divider_top_row = 3,
            .input_row = 4,
            .divider_bottom_row = 5,
            .hint_row = 6,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 1,
        .cursor_col = 1,
        .extra_input_rows = 1,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry.top = 9;

    const ctx = surfaceTestContext(&input);
    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
    defer measurement.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 0), measurement.footer_extra);
    try std.testing.expectEqual(@as(u16, 2), measurement.footerReservedBaseRows());

    const solved = render_engine.frame_layout.solve(.{
        .terminal = shell.layout,
        .owned_top = shell.owned_top_row,
        .footer = measurement.frameLayoutMeasurement(),
        .transcript = .{ .natural_visual_rows = 0 },
    });
    const footer_rows = measurement.frameLayoutRows(shell.layout.rows, solved.footer_area.top);
    const plan = solved.toPaintPlan(.{
        .footer_rows = footer_rows,
        .viewport = currentSurfaceFooterTranscriptState(&shell).selection,
        .activity = .none,
        .cursor_target = .{ .row = footer_rows.input_base, .col = 1, .visible = true },
    });
    try plan.validate();

    var force_redraw = false;
    var frame = try prepareMeasuredSurfaceFooterFrameForPlan(
        alloc,
        &shell,
        &force_redraw,
        approval.projection(),
        ctx,
        &measurement,
        plan,
        FrameInvalidationSet.empty(),
    );
    defer frame.deinit(alloc);

    try std.testing.expect(frame.paint.invalidation.isEmpty());
    try std.testing.expect(!frame.paint.footer_clean_allowed);
    try std.testing.expectEqual(@as(u16, 3), shell.footer_reserved_base_rows);
    try std.testing.expect(force_redraw);
}

test "measured footer preparation propagates invalid zero geometry" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "a\nb");
    input.edit_state.cursor = input.edit_state.input.items.len;

    const approval = ApprovalPrompt{};
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 6,
            .cols = 8,
            .content_bottom = 2,
            .divider_top_row = 3,
            .input_row = 4,
            .divider_bottom_row = 5,
            .hint_row = 6,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 1,
        .cursor_col = 1,
        .extra_input_rows = 1,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry.top = 0;

    const ctx = surfaceTestContext(&input);
    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
    defer measurement.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 0), measurement.footer_extra);
    try std.testing.expectEqual(@as(u16, 2), measurement.footerReservedBaseRows());

    const solved = render_engine.frame_layout.solve(.{
        .terminal = shell.layout,
        .owned_top = shell.owned_top_row,
        .footer = measurement.frameLayoutMeasurement(),
        .transcript = .{ .natural_visual_rows = 0 },
    });
    const footer_rows = measurement.frameLayoutRows(shell.layout.rows, solved.footer_area.top);
    const plan = solved.toPaintPlan(.{
        .footer_rows = footer_rows,
        .viewport = currentSurfaceFooterTranscriptState(&shell).selection,
        .activity = .none,
        .cursor_target = .{ .row = footer_rows.input_base, .col = 1, .visible = true },
    });

    var force_redraw = false;
    try std.testing.expectError(
        error.InvalidFooterInvalidationGeometry,
        prepareMeasuredSurfaceFooterFrameForPlan(
            alloc,
            &shell,
            &force_redraw,
            approval.projection(),
            ctx,
            &measurement,
            plan,
            FrameInvalidationSet.empty(),
        ),
    );

    try std.testing.expectEqual(@as(u16, 1), shell.extra_input_rows);
    try std.testing.expectEqual(@as(u16, 3), shell.footer_reserved_base_rows);
    try std.testing.expect(shell.render_requests.pendingInvalidations().isEmpty());
    try std.testing.expect(!force_redraw);
}

test "surface footer reservation rejects zero invalidation geometry before mutation" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    const approval = ApprovalPrompt{};
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 6,
            .cols = 8,
            .content_bottom = 2,
            .divider_top_row = 3,
            .input_row = 4,
            .divider_bottom_row = 5,
            .hint_row = 6,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 1,
        .cursor_col = 1,
        .extra_input_rows = 1,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry.top = 0;

    var force_redraw = false;
    const ctx = surfaceTestContext(&input);
    try std.testing.expectError(
        error.InvalidFooterInvalidationGeometry,
        resolveSurfaceFooterReservation(
            alloc,
            &shell,
            &force_redraw,
            approval.projection(),
            ctx,
            currentSurfaceFooterTranscriptState(&shell),
        ),
    );

    try std.testing.expectEqual(@as(u16, 1), shell.extra_input_rows);
    try std.testing.expectEqual(@as(u16, 3), shell.footer_reserved_base_rows);
    try std.testing.expect(!shell.footer_viewport.externally_invalidated);
    try std.testing.expect(shell.render_requests.pendingInvalidations().isEmpty());
    try std.testing.expect(!force_redraw);
}

test "surface footer preparation rejects zero invalidation geometry before mutation" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    const approval = ApprovalPrompt{};
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 6,
            .cols = 8,
            .content_bottom = 2,
            .divider_top_row = 3,
            .input_row = 4,
            .divider_bottom_row = 5,
            .hint_row = 6,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 1,
        .cursor_col = 1,
        .extra_input_rows = 1,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry.top = 0;

    var metrics = Metrics{};
    var force_redraw = false;
    const ctx = surfaceTestContext(&input);
    const result = prepareSurfaceFooterFrameWithReservation(
        alloc,
        &shell,
        &metrics,
        &force_redraw,
        approval.projection(),
        ctx,
        .{ .precomputed = true },
        FrameInvalidationSet.empty(),
    );
    if (result) |frame_value| {
        var frame = frame_value;
        defer frame.deinit(alloc);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.InvalidFooterInvalidationGeometry, err);
    }

    try std.testing.expectEqual(@as(u16, 1), shell.extra_input_rows);
    try std.testing.expectEqual(@as(u16, 3), shell.footer_reserved_base_rows);
    try std.testing.expect(!shell.footer_viewport.externally_invalidated);
    try std.testing.expect(shell.render_requests.pendingInvalidations().isEmpty());
    try std.testing.expect(!force_redraw);
}

test "surface footer preparation retains stale and current footer invalidations" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    const approval = ApprovalPrompt{};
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
        .cursor_row = 1,
        .cursor_col = 1,
        .extra_input_rows = 1,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry.top = 3;

    var metrics = Metrics{};
    var force_redraw = false;
    var frame = try prepareSurfaceFooterFrameWithReservation(
        alloc,
        &shell,
        &metrics,
        &force_redraw,
        approval.projection(),
        surfaceTestContext(&input),
        .{ .precomputed = true },
        FrameInvalidationSet.empty(),
    );
    defer frame.deinit(alloc);

    try frame.paint.validate();
    try std.testing.expect(surfaceHasInvalidation(
        frame.paint.invalidation,
        .external_clear,
        1,
        3,
    ));
    try std.testing.expect(surfaceHasInvalidation(
        frame.paint.invalidation,
        .external_clear,
        3,
        24,
    ));
    try std.testing.expectEqual(@as(u16, 0), shell.extra_input_rows);
    try std.testing.expect(shell.footer_viewport.externally_invalidated);
    try std.testing.expect(force_redraw);
}

fn surfaceHasInvalidation(
    set: paint_plan.FrameInvalidationSet,
    reason: paint_plan.FrameInvalidationReason,
    top: u16,
    bottom: u16,
) bool {
    for (set.ranges()) |range| {
        if (range.reason == reason and range.top == top and range.bottom == bottom) return true;
    }
    return false;
}

test "surface footer measurement exposes neutral frame layout measurement" {
    const measurement = SurfaceFooterMeasurement{
        .input_extra = 2,
        .picker_rows = 3,
        .banner_active = true,
        .total_lines = 3,
        .show_picker = true,
    };

    const neutral = measurement.frameLayoutMeasurement();

    try std.testing.expectEqual(@as(u16, 11), neutral.natural_rows);
    try std.testing.expectEqual(@as(u16, 1), neutral.min_rows);
    try std.testing.expectEqual(@as(u16, 11), neutral.max_rows);
    try std.testing.expectEqual(@as(u16, 3), neutral.input_rows);
    try std.testing.expectEqual(@as(u16, 3), neutral.picker_rows);
    try std.testing.expectEqual(@as(u16, 1), neutral.banner_rows);
    try std.testing.expectEqual(@as(u16, 0), neutral.top_gap_rows);
}

test "surface footer measurement collapses tint top chrome only for visible input" {
    const lines = SurfaceFooterMeasurement{
        .input_extra = 0,
        .total_lines = 1,
        .composer_top_chrome_rows = 1,
    };
    const tint = SurfaceFooterMeasurement{
        .input_extra = 0,
        .total_lines = 1,
        .composer_top_chrome_rows = 0,
    };
    const multiline_tint = SurfaceFooterMeasurement{
        .input_extra = 1,
        .total_lines = 2,
        .composer_top_chrome_rows = 0,
        .show_picker = true,
        .picker_rows = 3,
        .footer_extra = 5,
    };
    const modal = SurfaceFooterMeasurement{
        .input_visible = false,
        .composer_top_chrome_rows = 0,
        .picker_rows = 7,
        .footer_extra = 7,
        .top_gap_rows = 1,
    };

    try std.testing.expectEqual(@as(u16, 4), lines.frameLayoutMeasurement().natural_rows);
    try std.testing.expectEqual(@as(u16, 3), tint.frameLayoutMeasurement().natural_rows);
    try std.testing.expectEqual(@as(u16, 8), multiline_tint.frameLayoutMeasurement().natural_rows);
    try std.testing.expectEqual(@as(u16, 10), modal.frameLayoutMeasurement().natural_rows);
    try std.testing.expectEqual(@as(u16, 1), modal.frameLayoutMeasurement().top_gap_rows);

    const tint_rows = tint.frameLayoutRows(24, 20);
    try std.testing.expectEqual(tint_rows.top_divider, tint_rows.input_base);
    try std.testing.expectEqual(@as(u16, 3), tint_rows.total_rows);

    const multiline_rows = multiline_tint.frameLayoutRows(24, 17);
    try std.testing.expectEqual(@as(u16, 17), multiline_rows.top_divider);
    try std.testing.expectEqual(@as(u16, 18), multiline_rows.input_base);
    try std.testing.expectEqual(@as(u16, 19), multiline_rows.picker_divider);

    const modal_rows = modal.frameLayoutRows(24, 14);
    try std.testing.expectEqual(@as(u16, 14), modal_rows.top_divider);
    try std.testing.expectEqual(@as(u16, 14), modal_rows.input_base);
    try std.testing.expectEqual(@as(u16, 15), modal_rows.picker_start);
}

test "approval surface footer measurement accounts for both divider rails" {
    const measurement = SurfaceFooterMeasurement{
        .input_visible = false,
        .picker_rows = interaction_state.approval_panel_rows_spacious,
    };

    const neutral = measurement.frameLayoutMeasurement();

    try std.testing.expectEqual(interaction_state.approval_panel_rows_spacious + 3, neutral.natural_rows);
    try std.testing.expectEqual(@as(u16, 1), neutral.min_rows);
    try std.testing.expectEqual(interaction_state.approval_panel_rows_spacious + 3, neutral.max_rows);
    try std.testing.expectEqual(@as(u16, 0), neutral.input_rows);
    try std.testing.expectEqual(interaction_state.approval_panel_rows_spacious, neutral.picker_rows);
}

test "command approval fit includes the steering banner" {
    const layout: types.Layout = .{
        .rows = 11,
        .cols = 20,
        .content_bottom = 7,
        .divider_top_row = 8,
        .input_row = 9,
        .divider_bottom_row = 10,
        .hint_row = 11,
    };
    const label = "shell.run 12345678901234567";

    try std.testing.expect(try commandApprovalFitsInline(
        std.testing.allocator,
        label,
        null,
        layout,
        0,
    ));
    try std.testing.expect(!try commandApprovalFitsInline(
        std.testing.allocator,
        label,
        null,
        layout,
        1,
    ));
}

test "zero-width command approval footer sizing reserves no inline rows" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, .{
        .label = "shell.run printf short",
        .command = "printf short",
    }));

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 30,
            .cols = 1,
            .content_bottom = 26,
            .divider_top_row = 27,
            .input_row = 28,
            .divider_bottom_row = 29,
            .hint_row = 30,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);

    var measured = try measureSurfaceFooter(
        alloc,
        &shell,
        prompt.projection(),
        surfaceTestContext(&input),
    );
    defer measured.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 0), measured.picker_rows);

    const request = prompt.request.?.view();
    try std.testing.expect(!try commandApprovalFitsInline(
        alloc,
        request.label,
        request.command,
        shell.layout,
        0,
    ));
}

test "command approval footer sizing paths use the complete command" {
    const alloc = std.testing.allocator;
    const command = "printf 'SURFACE_COMMAND_START_" ++ text_utils.repeat("x", 88) ++ "_SURFACE_COMMAND_END'";
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, .{
        .label = "shell.run printf 'SURFACE_COMMAND_START...",
        .command = command,
    }));

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 30,
            .cols = 80,
            .content_bottom = 26,
            .divider_top_row = 27,
            .input_row = 28,
            .divider_bottom_row = 29,
            .hint_row = 30,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);

    const request = prompt.request.?.view();
    const label_only_rows = try approval_ui.inlineApprovalPanelRows(
        alloc,
        request.label,
        shell.layout.cols,
        shell.layout.rows,
    );
    const expected_rows = try approval_ui.inlineApprovalPanelRowsForCommand(
        alloc,
        request.label,
        request.command,
        shell.layout.cols,
        shell.layout.rows,
    );
    try std.testing.expect(expected_rows > label_only_rows);

    try std.testing.expect(try commandApprovalFitsInline(
        alloc,
        request.label,
        request.command,
        shell.layout,
        0,
    ));

    const ctx = surfaceTestContext(&input);
    var measured = try measureSurfaceFooter(
        alloc,
        &shell,
        prompt.projection(),
        ctx,
    );
    defer measured.deinit(alloc);
    try std.testing.expect(!measured.input_visible);
    try std.testing.expectEqual(@as(u16, 3), measured.footerReservedBaseRows());
    try std.testing.expectEqual(expected_rows + 3, measured.frameLayoutMeasurement().natural_rows);
    try std.testing.expectEqual(expected_rows, measured.picker_rows);

    var force_redraw = false;
    _ = try resolveSurfaceFooterReservation(
        alloc,
        &shell,
        &force_redraw,
        prompt.projection(),
        ctx,
        currentSurfaceFooterTranscriptState(&shell),
    );
    try std.testing.expectEqual(expected_rows, shell.extra_input_rows);
    try std.testing.expectEqual(@as(u16, 3), shell.footer_reserved_base_rows);

    shell.extra_input_rows = 0;
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry = .{
        .top = 27,
        .top_divider = 27,
        .input_base = 28,
        .bottom_divider = 29,
        .hint = 30,
    };
    var metrics = Metrics{};
    var frame = try prepareSurfaceFooterFrameWithReservation(
        alloc,
        &shell,
        &metrics,
        &force_redraw,
        prompt.projection(),
        ctx,
        .{ .precomputed = true },
        FrameInvalidationSet.empty(),
    );
    defer frame.deinit(alloc);

    try std.testing.expectEqual(expected_rows, shell.extra_input_rows);
    try std.testing.expectEqual(@as(u16, 3), shell.footer_reserved_base_rows);
    var saw_end = false;
    for (frame.composed.rows.items) |row| {
        saw_end = saw_end or std.mem.find(u8, row.text.items, "SURFACE_COMMAND_END") != null;
    }
    try std.testing.expect(saw_end);
}

test "surface footer measurement rows do not reserve activity space" {
    const measurement = SurfaceFooterMeasurement{
        .active_label_present = true,
        .input_extra = 1,
        .footer_extra = 1,
    };

    const rows = measurement.frameLayoutRows(46, 38);

    try std.testing.expectEqual(@as(u16, 38), rows.top);
    try std.testing.expectEqual(@as(u16, 38), rows.top_divider);
    try std.testing.expectEqual(@as(u16, 40), rows.input_base);
    try std.testing.expectEqual(@as(u16, 42), rows.hint);
}

test "current footer transcript state clamps stale viewport selection after shrink" {
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 80,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .viewport_top_row = 1,
        .owned_top_row = 1,
        .last_visible_transcript_top_row = 1,
        .last_visible_transcript_last_row = 21,
        .last_viewport_selection = .{
            .top_row = 1,
            .bottom_row = 21,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 3,
            .last_visible_row = 21,
        },
    };
    defer shell.deinit(std.testing.allocator);

    const state = currentSurfaceFooterTranscriptState(&shell);

    try std.testing.expectEqual(@as(u16, 1), state.selection.top_row);
    try std.testing.expectEqual(@as(u16, 4), state.selection.bottom_row);
    try std.testing.expectEqual(@as(u16, 4), state.selection.last_visible_row);
}

test "retargetSurfaceFooterFrame moves composed rows to solved footer plan" {
    const alloc = std.testing.allocator;
    var first = std.ArrayList(u8).empty;
    try first.appendSlice(alloc, "top");
    var input = std.ArrayList(u8).empty;
    try input.appendSlice(alloc, "input");

    var frame = SurfaceFooterFrame{
        .paint = surfaceTestRetargetPaintPlan(10),
        .composed = .{},
    };
    defer frame.deinit(alloc);
    try frame.composed.pushComposedRow(alloc, 10, &first);
    try frame.composed.pushComposedRow(alloc, 11, &input);
    frame.composed.cursor = .{ .row = 11, .col = 4 };

    var solved_plan = surfaceTestRetargetPaintPlan(20);
    solved_plan.cursor_target = .{
        .row = 41,
        .col = 81,
        .visible = true,
    };
    retargetSurfaceFooterFrame(&frame, solved_plan);

    try std.testing.expectEqual(@as(u16, 20), frame.paint.footer.top);
    try std.testing.expectEqual(@as(u16, 20), frame.composed.rows.items[0].row);
    try std.testing.expectEqual(@as(u16, 21), frame.composed.rows.items[1].row);
    try std.testing.expectEqual(@as(u16, 21), frame.composed.cursor.row);
    try std.testing.expectEqual(
        paint_plan.FrameCursorTarget{
            .row = 21,
            .col = 4,
            .visible = true,
        },
        frame.paint.cursor_target.?,
    );
    try frame.paint.validate();
}

test "commitSurfaceFooterFrame can commit footer viewport without measurement" {
    const alloc = std.testing.allocator;
    var input = std.ArrayList(u8).empty;
    try input.appendSlice(alloc, "input");

    var frame = SurfaceFooterFrame{
        .paint = surfaceTestRetargetPaintPlan(20),
        .composed = .{},
    };
    defer frame.deinit(alloc);
    try frame.composed.pushComposedRow(alloc, 21, &input);
    frame.composed.cursor = .{ .row = 21, .col = 6 };

    var shell = TranscriptRuntime{
        .layout = frame.paint.layout,
        .owned_top_row = 1,
        .extra_input_rows = 7,
    };
    defer shell.deinit(alloc);

    commitSurfaceFooterFrame(alloc, &shell, &frame, null);

    try std.testing.expectEqual(@as(u16, 7), shell.extra_input_rows);
    try std.testing.expect(shell.footer_viewport.has_frame);
    try std.testing.expectEqual(@as(u16, 21), shell.footer_viewport.cursor.row);
    try std.testing.expectEqual(@as(u16, 6), shell.footer_viewport.cursor.col);
}

test "commitSurfaceFooterFrame commits measured reserved base rows" {
    const alloc = std.testing.allocator;
    var input = std.ArrayList(u8).empty;
    try input.appendSlice(alloc, "input");

    var frame = SurfaceFooterFrame{
        .paint = surfaceTestRetargetPaintPlan(20),
        .composed = .{},
    };
    defer frame.deinit(alloc);
    try frame.composed.pushComposedRow(alloc, 20, &input);

    var shell = TranscriptRuntime{
        .layout = frame.paint.layout,
        .owned_top_row = 1,
        .extra_input_rows = 4,
        .footer_reserved_base_rows = 3,
    };
    defer shell.deinit(alloc);

    const measurement = SurfaceFooterMeasurement{
        .footer_extra = 0,
        .composer_top_chrome_rows = 0,
    };

    commitSurfaceFooterFrame(alloc, &shell, &frame, &measurement);

    try std.testing.expectEqual(@as(u16, 0), shell.extra_input_rows);
    try std.testing.expectEqual(@as(u16, 2), shell.footer_reserved_base_rows);
    try std.testing.expect(shell.footer_viewport.has_frame);
}

test "commitSurfaceFooterFrame preserves hidden composed cursor" {
    const alloc = std.testing.allocator;
    var title = std.ArrayList(u8).empty;
    try title.appendSlice(alloc, "  Bash command");

    var frame = SurfaceFooterFrame{
        .paint = surfaceTestRetargetPaintPlan(20),
        .composed = .{},
    };
    defer frame.deinit(alloc);
    try frame.composed.pushComposedRow(alloc, 20, &title);
    frame.composed.cursor = .{ .row = 20, .col = 1 };
    frame.composed.cursor_visible = false;

    var shell = TranscriptRuntime{
        .layout = frame.paint.layout,
        .owned_top_row = 1,
        .extra_input_rows = 7,
    };
    defer shell.deinit(alloc);

    commitSurfaceFooterFrame(alloc, &shell, &frame, null);

    try std.testing.expect(shell.footer_viewport.has_frame);
    try std.testing.expect(!shell.footer_viewport.cursor_visible);
}

test "transcript viewer reserves a blank row above its navigation footer" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 96,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 20,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);

    var ctx = surfaceTestContext(&input);
    ctx.transcript_depth = .full;
    var review = try measureSurfaceFooter(alloc, &shell, prompt.projection(), ctx);
    defer review.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 1), review.frameLayoutMeasurement().top_gap_rows);

    ctx.transcript_depth = .full;
    var full = try measureSurfaceFooter(alloc, &shell, prompt.projection(), ctx);
    defer full.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 1), full.frameLayoutMeasurement().top_gap_rows);
}

fn surfaceTestRetargetPaintPlan(top: u16) PaintPlan {
    const rows = footer_layout.FooterRows{
        .top = top,
        .top_divider = top,
        .banner = top,
        .banner_active = false,
        .input_base = top + 1,
        .picker_divider = top + 2,
        .picker_start = top + 3,
        .bottom_divider = top + 2,
        .hint = top + 3,
        .total_rows = 4,
    };
    return .{
        .layout = .{
            .rows = 40,
            .cols = 80,
            .content_bottom = top - 1,
            .divider_top_row = rows.top_divider,
            .input_row = rows.input_base,
            .divider_bottom_row = rows.bottom_divider,
            .hint_row = rows.hint,
        },
        .viewport = .{
            .top_row = 1,
            .bottom_row = top - 1,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 0,
        },
        .footer = rows,
        .activity = .none,
        .preserved_band = paint_plan.FrameBand.empty(.preserved_shell),
        .transcript_band = .{ .top = 1, .bottom = top - 1, .owner = .transcript },
        .activity_band = paint_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = top, .bottom = top + 3, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = top + 1, .col = 4, .visible = true },
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
    };
}

fn surfaceTestApprovalProfilePreview() diff_mod.FileChangePreview {
    return .{
        .path = "src/profile.txt",
        .lines = &.{
            .{ .op = .deletion, .old_line = 1, .text = "old one" },
            .{ .op = .addition, .new_line = 1, .text = "new one" },
            .{ .op = .deletion, .old_line = 2, .text = "old two" },
            .{ .op = .addition, .new_line = 2, .text = "new two" },
            .{ .op = .deletion, .old_line = 3, .text = "old three" },
            .{ .op = .addition, .new_line = 3, .text = "new three" },
        },
        .additions = 3,
        .deletions = 3,
        .truncated = false,
    };
}

fn surfaceTestApprovalFileRequest(
    preview: diff_mod.FileChangePreview,
) permission_request.FileApprovalRequest {
    return .{
        .kind = .edit,
        .intent = .mutation,
        .preview = preview,
        .scope = .workspace_files,
    };
}

test "file approval reservation-only sizing matches measured subagent view" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, .{
        .label = "ignored",
        .file = surfaceTestApprovalFileRequest(surfaceTestApprovalProfilePreview()),
    }));

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 96,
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

    const ctx = surfaceTestContext(&input);

    var measured = try measureSurfaceFooter(
        alloc,
        &shell,
        prompt.projection(),
        ctx,
    );
    defer measured.deinit(alloc);
    var force_redraw = false;
    _ = try resolveSurfaceFooterReservation(
        alloc,
        &shell,
        &force_redraw,
        prompt.projection(),
        ctx,
        currentSurfaceFooterTranscriptState(&shell),
    );
    try std.testing.expectEqual(
        measured.footer_extra,
        shell.extra_input_rows,
    );
    try std.testing.expectEqual(
        approval_ui.fileApprovalPickerRows(prompt.request.?.file.?),
        measured.picker_rows,
    );
}

test "file approval preparation over active subagent view keeps a valid footer invalidation" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, .{
        .label = "ignored",
        .file = surfaceTestApprovalFileRequest(surfaceTestApprovalProfilePreview()),
    }));

    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 40,
            .cols = 120,
            .content_bottom = 36,
            .divider_top_row = 37,
            .input_row = 38,
            .divider_bottom_row = 39,
            .hint_row = 40,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 41,
        .cursor_col = 121,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry = .{
        .top = 37,
        .top_divider = 37,
        .input_base = 38,
        .bottom_divider = 39,
        .hint = 40,
    };

    const ctx = surfaceTestContext(&input);

    var metrics = Metrics{};
    var force_redraw = false;
    var frame = try prepareSurfaceFooterFrameWithReservation(
        alloc,
        &shell,
        &metrics,
        &force_redraw,
        prompt.projection(),
        ctx,
        .{ .precomputed = true },
        FrameInvalidationSet.empty(),
    );
    defer frame.deinit(alloc);

    try frame.paint.validate();
    try std.testing.expect(surfaceHasInvalidation(
        frame.paint.invalidation,
        .reserved_gap_clear,
        37,
        40,
    ));
    try std.testing.expectEqual(
        approval_ui.fileApprovalPickerRows(prompt.request.?.file.?),
        shell.extra_input_rows,
    );
}

test "surface footer measurement matches footer layout when an active inline picker has zero rows" {
    const alloc = std.testing.allocator;
    var shell = surfaceTestShell(11, 60);
    defer shell.deinit(alloc);
    const measurement = SurfaceFooterMeasurement{
        .input_visible = true,
        .composer_top_chrome_rows = 0,
        .show_picker = true,
        .picker_rows = 0,
        .footer_extra = 0,
    };
    const neutral = measurement.frameLayoutMeasurement();
    const solved = render_engine.frame_layout.solve(.{
        .terminal = shell.layout,
        .owned_top = 1,
        .footer = neutral,
        .transcript = .{ .natural_visual_rows = 0 },
    });
    const footer_rows = measurement.frameLayoutRows(shell.layout.rows, solved.footer_area.top);
    const plan = solved.toPaintPlan(.{
        .footer_rows = footer_rows,
        .viewport = currentSurfaceFooterTranscriptState(&shell).selection,
        .activity = .none,
        .cursor_target = .{ .row = footer_rows.input_base, .col = 1, .visible = true },
    });
    try plan.validate();
    try std.testing.expectEqual(neutral.natural_rows, footer_rows.total_rows);
}

test "queued steering banner stays painted above bottom-anchored modal footers" {
    const alloc = std.testing.allocator;
    const single = [_][]const u8{"QUEUED_MSG"};
    const many = [_][]const u8{ "a1\na2", "b1\nb2", "c1\nc2", "QUEUED_MSG\nd2" };
    const Case = struct { rows: u16, cols: u16, body: u16, msgs: []const []const u8, file: bool, banner: u16, overflow: bool };
    for ([_]Case{
        .{ .rows = 20, .cols = 80, .body = 30, .msgs = &single, .file = false, .banner = 2, .overflow = false },
        .{ .rows = 79, .cols = 155, .body = 100, .msgs = &many, .file = false, .banner = 8, .overflow = false },
        .{ .rows = 4, .cols = 80, .body = 10, .msgs = &single, .file = false, .banner = 1, .overflow = true },
        .{ .rows = 20, .cols = 80, .body = 2, .msgs = &single, .file = false, .banner = 2, .overflow = false },
        .{ .rows = 8, .cols = 80, .body = 30, .msgs = &single, .file = false, .banner = 2, .overflow = true },
        .{ .rows = 5, .cols = 40, .body = 30, .msgs = &single, .file = false, .banner = 2, .overflow = true },
        .{ .rows = 40, .cols = 120, .body = 50, .msgs = &single, .file = true, .banner = 2, .overflow = false },
    }) |c| {
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var approval = ApprovalPrompt{};
        defer approval.deinit(alloc);
        if (c.file) try std.testing.expect(try approval.syncRequest(alloc, .{ .label = "ignored", .file = surfaceTestApprovalFileRequest(surfaceTestApprovalProfilePreview()) }));
        var ctx = surfaceTestContext(&input);
        ctx.statusline_menu.active = !c.file;
        ctx.steering_messages = c.msgs;
        ctx.steering_waits_for_boundary = true;
        var shell = surfaceTestShell(c.rows, c.cols);
        defer shell.deinit(alloc);
        var measured = try measureSurfaceFooter(alloc, &shell, approval.projection(), ctx);
        defer measured.deinit(alloc);
        const solved = render_engine.frame_layout.solve(.{ .terminal = shell.layout, .owned_top = 1, .footer = measured.frameLayoutMeasurement(), .transcript = .{ .natural_visual_rows = c.body } });
        const plan = solved.toPaintPlan(.{ .footer_rows = measured.frameLayoutRows(shell.layout.rows, solved.footer_area.top), .viewport = currentSurfaceFooterTranscriptState(&shell).selection, .cursor_target = .{ .row = solved.footer_area.bottom, .col = 1, .visible = false } });
        try std.testing.expectEqual(c.banner, plan.footer.banner_rows);
        try std.testing.expectEqual(c.overflow, plan.footer.hint > c.rows);
        var force = false;
        var frame = try prepareMeasuredSurfaceFooterFrameForPlan(alloc, &shell, &force, approval.projection(), ctx, &measured, plan, FrameInvalidationSet.empty());
        defer frame.deinit(alloc);
        var saw = false;
        for (frame.composed.rows.items) |r| {
            if (r.row >= plan.footer.banner and r.row < plan.footer.top_divider and std.mem.find(u8, r.text.items, "┋ QUEUED_MSG") != null) saw = true;
        }
        try std.testing.expect(saw);
    }
    var shell = surfaceTestShell(5, 40);
    defer shell.deinit(alloc);
    const one = SurfaceFooterMeasurement{ .input_visible = false, .composer_top_chrome_rows = 0, .banner_active = true, .banner_rows = 1, .footer_extra = 1, .top_gap_rows = 1 };
    const solved = render_engine.frame_layout.solve(.{ .terminal = shell.layout, .owned_top = 1, .footer = one.frameLayoutMeasurement(), .transcript = .{ .natural_visual_rows = 10 } });
    const plan = solved.toPaintPlan(.{ .footer_rows = one.frameLayoutRows(5, solved.footer_area.top), .viewport = currentSurfaceFooterTranscriptState(&shell).selection, .cursor_target = .{ .row = 5, .col = 1, .visible = false } });
    try std.testing.expectEqual(@as(u16, 2), plan.footer.top);
    try std.testing.expectEqual(@as(u16, 1), plan.footer.banner_rows);
}
