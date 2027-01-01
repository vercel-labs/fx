const std = @import("std");
const monitor_supported = @import("../monitor/monitor.zig").supported;
const agents = @import("../agents/agents.zig");
const question_prompt = @import("../agent/question_prompt.zig");
const input_completion_runtime = @import("input_completion_runtime.zig");
const app_auth_runtime = @import("app_auth_runtime.zig");
const app_commands = @import("app_commands.zig");
const composer_menu = @import("composer_menu.zig");
const app_lifecycle = @import("app_lifecycle.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const response_language = @import("../agent/runtime/response_language.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const env_settings = @import("../config/env_settings.zig");
const picker_state = @import("../input/picker_state.zig");
const effort_menu = @import("../input/effort_menu.zig");
const core_input_runtime = @import("../input/runtime.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const model_cache_runtime = @import("model_cache_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const loop_trace = @import("../shared/loop_trace.zig");
const diff_mod = @import("../output/diff.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const permission_request = @import("../permissions/permission_request.zig");
const subagent_execution = @import("../subagent/execution.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const types = @import("../shared/types.zig");
const file_index = @import("../workspace/file_index.zig");
const statusline_identity = @import("../workspace/statusline_identity.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const activity_runtime = @import("../output/activity_runtime.zig");
const activity_status = @import("../output/activity_status.zig");
const event_loop = @import("../../ui/event_loop.zig");
const surface_frame = @import("../../ui/footer/surface_frame.zig");
const surface_invalidation = @import("../../ui/footer/surface_invalidation.zig");
const interaction_state = @import("../../ui/footer/interaction_state.zig");
const approval_ui = @import("../../ui/footer/approval_ui.zig");
const approval_prompt = @import("../permissions/approval_prompt.zig");
const render_input = @import("../../ui/footer/render_input.zig");
const turn_clock = @import("../output/turn_clock.zig");
const picker_presentation = @import("../../ui/footer/picker_presentation.zig");
const footer_viewport = @import("../../ui/footer/viewport.zig");
const render_request = @import("../../ui/render_request.zig");
const ui_input = @import("../../ui/input/runtime.zig");
const theme_monitor = @import("../../ui/terminal/theme_monitor.zig");
const registered_entities = @import("../input/registered_entities.zig");
const approval_screen = @import("../../ui/approval_screen.zig");
const full_transcript_screen = @import("../../ui/full_transcript_screen.zig");
const session_child_store = @import("../session/session_child_store.zig");
const session_commands = @import("../session/session_commands.zig");
const render_engine = @import("../../ui/render_engine.zig");
const app_theme_preview_runtime = @import("app_theme_preview_runtime.zig");
const build_checkpoint = @import("../../ui/render_engine/build_checkpoint.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const shimmer_runtime = @import("../../ui/transcript/shimmer_runtime.zig");
const vt_emulator = @import("../terminal/engine.zig");
const transcript_painter = @import("../../ui/transcript/painter.zig");
const resume_projection = @import("../../ui/transcript/resume_projection.zig");
const transcript_io = @import("../../ui/transcript/io.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const ui_render = @import("../../ui/render.zig");
const shared_theme = @import("../shared/theme.zig");
const session_persistence = @import("../session/session_persistence.zig");
const themes = @import("../themes/themes.zig");
const assistant_pacer = @import("../../ui/assistant/pacer.zig");
const user_message_card = @import("../../ui/assistant/user_message_card.zig");

fn set_transcript_assistant_tail_writable(
    runtime: *transcript_runtime.TranscriptRuntime,
    writable: bool,
) void {
    if (runtime.notebook.transcript_release.assistant_tail_writable == writable) return;
    runtime.notebook.transcript_release = runtime.notebook.transcript_release.with_assistant_tail_writable(writable);
    debug_trace.logf(
        "scroll",
        "assistant tail writability changed writable={s}",
        .{if (writable) "true" else "false"},
    );
}

const VisualEpochResetTrigger = enum {
    native_clear_probe,
    ctrl_l,
};

const FrameAttemptResult = struct {
    shadow_state: render_engine.terminal_diff.ShadowCommitState,
    animation_visible: bool,
    yolo_warning_visible: bool = false,
    pending_prompt_presented: bool = false,
    file_picker_receipt: ?input_completion_runtime.FilePickerReceipt = null,
    /// What this frame showed of an approval, inline or on its own screen,
    /// recorded once it commits (`noteApprovalOnTerminal`).
    approval_receipt: ?interaction_state.ApprovalScreenCommit = null,
    /// Stamp of the lent question prompt shown on this frame, or 0.
    question_stamp: u64 = 0,

    fn is_committed(self: FrameAttemptResult) bool {
        return self.shadow_state.is_committed();
    }
};

/// What an inline frame showed of `approval`, or null when the footer could
/// not hold the whole panel. Inline is chosen only when the panel fits, so a
/// footer band at its natural height shows the command, or the request, whole.
fn inlineApprovalReceipt(
    approval: ?approval_prompt.Projection,
    layout: types.Layout,
    footer_shown: bool,
    footer_band: render_engine.paint_plan.FrameBand,
    footer_natural_rows: ?u16,
) ?interaction_state.ApprovalScreenCommit {
    const shown = approval orelse return null;
    if (!footer_shown or shown.request.file != null) return null;
    const natural_rows = footer_natural_rows orelse return null;
    if (footer_band.isEmpty() or footer_band.bottom < footer_band.top) return null;
    if (footer_band.bottom - footer_band.top + 1 < natural_rows) return null;
    const labels_whole = approval_ui.approvalChoiceLabelsWhole(shown, layout.cols);
    return .{
        .request_id = shown.request.id,
        .rows = layout.rows,
        .cols = layout.cols,
        .identity_visible = true,
        .all_decision_controls_visible = labels_whole[0] and labels_whole[1] and labels_whole[2],
        .changed_or_notice_visible = false,
        .document_scrollable = false,
        .choice_index = shown.choice_index,
        .choice_labels_whole = labels_whole,
    };
}

const InlineRenderReconciliation = struct {
    alternate_screen_owns_rendering: bool = false,
    terminal_transition: render_engine.terminal_diff.FrameTerminalTransition = .none,
};

/// Couples the physical terminal buffer with the logical presentation that
/// owns retry invalidations.
const SurfaceFrameShell = struct {
    output: *transcript_runtime.TranscriptRuntime,
    invalidation_owner: *transcript_runtime.TranscriptRuntime,
    shadow_vt: ?*vt_emulator.Grid,
    committed_frame_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
    history_reset_uses_ris: bool,
    frame_presentation: render_engine.frame_builder.FramePresentation,
    paste_events_enabled: bool,

    fn init(
        output: *transcript_runtime.TranscriptRuntime,
        invalidation_owner: *transcript_runtime.TranscriptRuntime,
        committed_frame_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
        paste_events_enabled: bool,
    ) SurfaceFrameShell {
        return .{
            .output = output,
            .invalidation_owner = invalidation_owner,
            .shadow_vt = output.shadow_vt,
            .committed_frame_layout = committed_frame_layout,
            .history_reset_uses_ris = output.history_reset_uses_ris,
            .frame_presentation = output.frame_presentation,
            .paste_events_enabled = paste_events_enabled,
        };
    }

    pub fn frameSink(
        self: *SurfaceFrameShell,
    ) render_engine.terminal_diff.FrameSink {
        return self.output.frameSink();
    }

    pub fn recordFrameInvalidation(
        self: *SurfaceFrameShell,
        range: render_engine.paint_plan.FrameInvalidationRange,
    ) !void {
        try self.invalidation_owner.recordFrameInvalidation(range);
    }

    pub fn provisionalLaunchState(
        self: *SurfaceFrameShell,
    ) ?*?render_engine.terminal_diff.ProvisionalRelativeState {
        return self.output.provisionalLaunchState();
    }
};

const RenderReconciliation = union(enum) {
    inline_render: InlineRenderReconciliation,
    file_approval_screen,
};

const SteeringProjection = struct {
    messages: [][]u8 = &.{},
    pending_feedback: [][]u8 = &.{},
    waits_for_boundary: bool = false,

    fn deinit(self: *SteeringProjection, alloc: std.mem.Allocator) void {
        for (self.messages) |message| alloc.free(message);
        if (self.messages.len > 0) alloc.free(self.messages);
        for (self.pending_feedback) |message| alloc.free(message);
        if (self.pending_feedback.len > 0) alloc.free(self.pending_feedback);
        self.* = .{};
    }
};

const PendingCardProjection = struct {
    bytes: []u8,
    row_count: u16,
    paint_row_count: u16,
    leading_advance_rows: u16,

    fn overlaps_flow_endpoint(self: PendingCardProjection, cursor_col: u16) bool {
        return self.leading_advance_rows == 0 and cursor_col > 1;
    }

    fn deinit(self: *PendingCardProjection, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
        self.* = undefined;
    }
};

const PendingCardPaintContext = struct {
    bytes: []const u8,
    row: u16,
    max_rows: u16,

    fn init(
        card: PendingCardProjection,
        band: render_engine.paint_plan.FrameBand,
        canonical_cursor_row: ?u16,
        activity_visible: bool,
    ) ?PendingCardPaintContext {
        if (band.isEmpty()) return null;
        const row = if (canonical_cursor_row) |base|
            @max(base +| card.leading_advance_rows, band.top)
        else
            band.top;
        // The card keeps its blank row above the activity row. A band with no
        // row left for the card below that gap paints none, and the card shows
        // once the transcript writes it, as adoption does for a deferred
        // prompt ("a pending card keeps the blank row above the thinking row").
        const gap_rows: u16 = @intFromBool(activity_visible);
        if (row +| gap_rows > band.bottom) return null;
        const bottom = band.bottom - gap_rows;
        const max_rows = @min(card.paint_row_count, bottom - row + 1);
        if (max_rows == 0) return null;
        var lines = std.mem.splitScalar(u8, card.bytes, '\n');
        for (0..card.paint_row_count - max_rows) |_| _ = lines.next();
        return .{ .bytes = lines.rest(), .row = row, .max_rows = max_rows };
    }

    fn paint(
        raw: *anyopaque,
        surface: *render_engine.frame_surface.FrameSurface,
    ) anyerror!void {
        const self: *PendingCardPaintContext = @ptrCast(@alignCast(raw));
        _ = try surface.writeAnsiBandNoWrap(
            self.row,
            self.max_rows,
            self.bytes,
            .transcript,
            .same_owner,
        );
    }
};

// A mid-line flow endpoint always takes the canonical user-turn separator,
// even at the content bottom: the frame scrolls to reserve the card rows, so
// the preview starts on a fresh row instead of overwriting the endpoint.
fn pendingCardLeadingAdvanceRows(cursor_col: u16) u16 {
    if (cursor_col == 1) return 0;
    return render_engine.transcript_blocks.blockSeparatorNewlineCount(
        .unknown_raw,
        .user_turn,
    );
}

fn pendingPromptAwaitingPresentation(comptime App: type, app: *const App) bool {
    if (comptime !agents.hasAgentField(App, "submission")) return false;
    const pending = agents.screenAgentOf(app).submission.pending orelse return false;
    return switch (pending.phase) {
        .awaiting_frame, .awaiting_adoption => true,
        .adopted, .awaiting_auth, .awaiting_hook_check, .queued => false,
    };
}

fn buildPendingCardProjection(
    comptime App: type,
    app: *App,
    presentation_shell: *const transcript_runtime.TranscriptRuntime,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !?PendingCardProjection {
    if (!pendingPromptAwaitingPresentation(App, app)) return null;
    const pending = agents.screenAgentOf(app).submission.pending.?;

    const spans = pending.draft.skill_display_spans;
    const skill_tokens: []registered_entities.SkillTokenSpan = if (spans.len == 0)
        &.{}
    else
        try app.alloc.alloc(registered_entities.SkillTokenSpan, spans.len);
    defer if (skill_tokens.len > 0) app.alloc.free(skill_tokens);
    for (spans, 0..) |span, index| {
        skill_tokens[index] = .{
            .raw_start = span.raw_start,
            .raw_end = span.raw_end,
            .name = span.name,
            .path = span.path,
            .display_source = span.display_source,
            .owns_trailing_separator = span.owns_trailing_separator,
        };
    }

    const leading_advance_rows = pendingCardLeadingAdvanceRows(presentation_shell.cursor_col);
    // The frame scrolls the transcript up to make room, so the card keeps as
    // many rows as the transcript will write for it, up to the content area.
    const available_rows = presentation_shell.layout.content_bottom -| leading_advance_rows;
    const card = try user_message_card.buildUserPromptCardTailForTerminalPresentationInterruptible(
        app.alloc,
        pending.draft.prompt,
        pending.draft.images,
        presentation_shell.layout.cols,
        skill_tokens,
        @max(available_rows, 1),
        checkpoint,
    );
    defer app.alloc.free(card);
    if (card.len == 0) return null;
    const bytes = try pendingCardTerminalWireBytes(app.alloc, card);
    const rendered_line_count: u16 = @intCast(@min(
        std.mem.count(u8, card, "\n"),
        @as(usize, std.math.maxInt(u16)),
    ));
    const paint_row_count = rendered_line_count;
    const row_count = rendered_line_count +| leading_advance_rows;
    if (row_count == 0) {
        app.alloc.free(bytes);
        return error.EmptyPendingPromptCard;
    }
    return .{
        .bytes = bytes,
        .row_count = row_count,
        .paint_row_count = paint_row_count,
        .leading_advance_rows = leading_advance_rows,
    };
}

/// The footer's hook working line: a running `/hook` command, or else a running `/trust` step.
/// The status note to show, unless a newer MCP message took its place in the status line, so the newest message
/// shows there whichever kind it is.
fn orphanDiscardHintShown(app: anytype) bool {
    const App = @TypeOf(app.*);
    if (comptime !@hasField(App, "terminal_input_runtime")) return false;
    return app.terminal_input_runtime.orphanDiscardHintActive();
}

fn statusNoteText(app: anytype) []const u8 {
    if (orphanDiscardHintShown(app)) return app.terminal_input_runtime.orphanDiscardHintText();
    const App = @TypeOf(app.*);
    if (comptime !@hasField(App, "status_note")) return "";
    const mcp_said_ms: i64 = if (comptime @hasField(App, "mcp")) app.mcp.hostStatusSaidMs() else 0;
    return app.status_note.textBefore(io_mod.milliTimestamp(), mcp_said_ms);
}

fn hookStatusText(app: anytype) []const u8 {
    const App = @TypeOf(app.*);
    if (comptime @hasField(App, "hook_job")) {
        const text = app.hook_job.statusText();
        if (text.len > 0) return text;
    }
    if (comptime @hasField(App, "folder_trust")) return app.folder_trust.statusText();
    return "";
}

fn buildPendingSteeringCardProjection(
    alloc: std.mem.Allocator,
    shell: *const transcript_runtime.TranscriptRuntime,
    steering: SteeringProjection,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !?PendingCardProjection {
    const queued_count = if (steering.waits_for_boundary) 0 else steering.messages.len;
    var index = steering.pending_feedback.len + queued_count;
    if (index == 0) return null;

    var card_bytes: std.ArrayList(u8) = .empty;
    defer card_bytes.deinit(alloc);
    var row_count: u16 = 0;
    const row_limit = @max(shell.layout.content_bottom, 1);
    while (index > 0 and row_count < row_limit) {
        index -= 1;
        const message = if (index < steering.pending_feedback.len)
            steering.pending_feedback[index]
        else
            steering.messages[index - steering.pending_feedback.len];
        const gap: u16 = @intFromBool(card_bytes.items.len > 0);
        const remaining_rows = row_limit - row_count -| gap;
        if (remaining_rows == 0) break;
        const card = try user_message_card.buildUserPromptCardTailForTerminalPresentationInterruptible(
            alloc,
            message,
            &.{},
            shell.layout.cols,
            &.{},
            remaining_rows,
            checkpoint,
        );
        defer alloc.free(card);
        if (card.len == 0) continue;
        if (gap > 0) try card_bytes.insert(alloc, 0, '\n');
        try card_bytes.insertSlice(alloc, 0, card);
        row_count += @as(u16, @intCast(std.mem.count(u8, card, "\n"))) + gap;
    }
    if (row_count == 0) return null;
    const leading_rows = pendingCardLeadingAdvanceRows(shell.cursor_col);
    return .{
        .bytes = try pendingCardTerminalWireBytes(alloc, card_bytes.items),
        .row_count = row_count +| leading_rows,
        .paint_row_count = row_count,
        .leading_advance_rows = leading_rows,
    };
}

fn pendingCardTerminalWireBytes(
    alloc: std.mem.Allocator,
    logical: []const u8,
) ![]u8 {
    var logical_end = logical.len;
    if (logical_end > 0 and logical[logical_end - 1] == '\n') logical_end -= 1;
    if (logical_end > 0 and logical[logical_end - 1] == '\r') logical_end -= 1;
    const source = logical[0..logical_end];
    var missing_carriage_returns: usize = 0;
    for (source, 0..) |byte, index| {
        if (byte == '\n' and (index == 0 or source[index - 1] != '\r')) {
            missing_carriage_returns += 1;
        }
    }
    const wire_len = try std.math.add(
        usize,
        source.len,
        missing_carriage_returns,
    );
    const wire = try alloc.alloc(u8, wire_len);
    var written: usize = 0;
    for (source, 0..) |byte, index| {
        if (byte == '\n' and (index == 0 or source[index - 1] != '\r')) {
            wire[written] = '\r';
            written += 1;
        }
        wire[written] = byte;
        written += 1;
    }
    std.debug.assert(written == wire.len);
    return wire;
}

fn pendingTailReservedRows(
    preview: render_engine.frame_layout.TranscriptFlowPreview,
    card: PendingCardProjection,
    pending_submission_card: bool,
    activity_visible: bool,
) u16 {
    // A queued card on a fresh row still paints after the user-turn separator
    // when a transcript ends above it, since the frame prepares that transcript
    // to end mid-row (`pendingCardLeadingAdvanceRows`). Reserve that separator
    // whatever block ends the transcript, not only one with a footer gap.
    const separator_rows: u16 = if (preview.tail_kind != null)
        render_engine.transcript_blocks.blockGapRowsBetween(.unknown_raw, .user_turn)
    else
        0;
    const trailing_gap: u16 = if (!pending_submission_card and card.leading_advance_rows == 0)
        @max(@max(preview.trailing_boundary_blank_rows, preview.footer_boundary_gap_rows), separator_rows)
    else
        0;
    // The card keeps a blank row above the activity row. A card that starts
    // with the user-turn separator already counts that row as its last
    // advance row; one that starts on a fresh row adds it here.
    const activity_gap: u16 = @intFromBool(activity_visible and card.leading_advance_rows == 0);
    return card.row_count +| trailing_gap +| activity_gap;
}

fn previewWithPendingCard(
    preview: render_engine.frame_layout.TranscriptFlowPreview,
    pending: ?PendingCardProjection,
    reserved_rows: u16,
) render_engine.frame_layout.TranscriptFlowPreview {
    if (pending == null) return preview;
    var next = preview;
    next.natural_visual_rows +|= reserved_rows;
    next.tail_kind = .user_turn;
    next.trailing_boundary_blank_rows = 0;
    next.footer_boundary_gap_rows = 0;
    return next;
}

// Every steering slice in the result is owned for one render frame.
fn buildSteeringProjection(comptime App: type, app: *App) !SteeringProjection {
    var projection: SteeringProjection = .{};
    errdefer projection.deinit(app.alloc);
    if (comptime @hasDecl(@TypeOf(agents.screenAgentOf(app).worker), "snapshotSteeringPresentation")) {
        var snapshot = try agents.screenAgentOf(app).worker.snapshotSteeringPresentation(app.alloc);
        defer snapshot.deinit(app.alloc);
        if (comptime agents.hasAgentField(App, "submission")) {
            try agents.screenAgentOf(app).submission.addHeldToSteering(app.alloc, &snapshot);
        }
        projection.waits_for_boundary = snapshot.waits_for_boundary;
        projection.messages = snapshot.messages;
        snapshot.messages = &.{};
        projection.pending_feedback = snapshot.pending_feedback;
        snapshot.pending_feedback = &.{};
    }
    return projection;
}

noinline fn approvalScreenNeedsClear(
    screen_active: bool,
    request: permission_request.PermissionRequest,
    layout: types.Layout,
    commit: ?interaction_state.ApprovalScreenCommit,
) bool {
    if (!screen_active) return true;
    const prior = commit orelse return true;
    return prior.request_id != request.id or
        prior.rows != layout.rows or
        prior.cols != layout.cols;
}

/// What the person reads when the approval screen fails and fx denies the
/// request instead.
const approval_screen_failure_notice = "The approval screen could not open, so fx denied this request.";

/// `FX_TEST_APPROVAL_SCREEN_FAIL` makes the next approval screen fail, so a
/// test can prove the deny reaches the request's owner
/// (`tests/e2e/tui-host-switch.test.ts`). Like every test switch, only an on
/// value such as `1` turns it on, so `0` opens the screen as usual.
const approval_screen_fail_env = "FX_TEST_APPROVAL_SCREEN_FAIL";
var approval_screen_fail_used = false;

fn approvalScreenFailureForced(raw: ?[]const u8) bool {
    if (approval_screen_fail_used) return false;
    if (!env_settings.testSwitchOn(raw)) return false;
    approval_screen_fail_used = true;
    return true;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        pub fn resetVisualEpoch(
            app: *App,
            trigger: VisualEpochResetTrigger,
        ) !bool {
            return resetVisualEpochBefore(app, trigger, null);
        }

        pub fn resetVisualEpochBefore(
            app: *App,
            trigger: VisualEpochResetTrigger,
            hide_before_entry_id: ?u32,
        ) !bool {
            const welcome = try ui_render.welcomeMessage(app.alloc);
            defer app.alloc.free(welcome);

            const dropped_save_failure = app.pacer.takeDeferredSaveFailure();
            errdefer if (dropped_save_failure) |failure| {
                debug_trace.logf(
                    "session",
                    "save failure notice dropped kind=semantic_notice size=1 reason=visual_epoch_reset_failed save_err={t}",
                    .{failure},
                );
            };
            // The reset hides every inline entry, an unpainted notice too, so
            // it is written again after the reset.
            const unpainted_save_failure = app_session_runtime.Runtime(App).takeUnpaintedSaveFailure(app);
            errdefer if (unpainted_save_failure) |failure| {
                debug_trace.logf(
                    "session",
                    "save failure notice dropped kind=semantic_notice size=1 reason=visual_epoch_reset_failed save_err={t}",
                    .{failure},
                );
            };
            const keep_live_stream_pacer = trigger == .native_clear_probe and
                hide_before_entry_id != null and
                (if (comptime agents.hasAgentField(App, "stream")) agents.screenAgentOf(app).stream.active else false);
            if (!keep_live_stream_pacer) {
                app.pacer.discardDeferredPresentationForVisualEpoch(app.alloc);
            }

            if (hide_before_entry_id) |floor_id| {
                try app.shell.resetVisualEpochBefore(app.alloc, welcome, floor_id);
            } else {
                try app.shell.resetVisualEpoch(app.alloc, welcome);
            }
            if (unpainted_save_failure) |failure| {
                app_session_runtime.Runtime(App).writeDroppedSaveFailureNotice(app, failure, "visual_epoch");
            }
            if (dropped_save_failure) |failure| {
                app_session_runtime.Runtime(App).writeDroppedSaveFailureNotice(app, failure, "visual_epoch");
            }
            try app.shell.requestTerminalReset(&app.metrics);
            switch (trigger) {
                .native_clear_probe => debug_trace.logf(
                    "native_clear",
                    "native_clear_recovery_requested",
                    .{},
                ),
                .ctrl_l => debug_trace.logf(
                    "render",
                    "visual_epoch_reset_requested trigger=ctrl_l",
                    .{},
                ),
            }
            return true;
        }

        pub fn applyThemeUpdateWithOrigin(
            app: *App,
            light: bool,
            rgb: ?ui_render.TerminalRgb,
            from_launch_probe: bool,
        ) !void {
            const needs_update = ui_render.themeNeedsUpdate(light, rgb);
            ui_render.noteTerminalMode(light);
            if (!needs_update) return;
            _ = try redrawInThemeFromWithOrigin(app, light, rgb, shared_theme.currentSource(), false, from_launch_probe);
        }

        /// Applies a `theme` setting value now, as `/theme` does: `light` or
        /// `dark` pins fx's own theme, `off` pins the terminal's own colors,
        /// a name loads that theme for the terminal's mode, and `fx` or null
        /// follows the terminal. Returns whether a named theme took effect;
        /// false for a name means it does not fit the terminal's mode, so fx
        /// shows its own theme, as it would at startup.
        pub fn applyThemeSetting(app: *App, value: ?[]const u8) !bool {
            const rgb = ui_render.activeTerminalBackground();
            const was_pinned = shared_theme.variantPinned();
            // A switch whose redraw fails keeps the theme on screen, so the
            // recorded source goes back with it.
            const prior_source = shared_theme.currentSource();
            switch (if (value) |text| themes.parseValue(text) orelse .fx else .fx) {
                inline .light, .dark => |_, tag| {
                    shared_theme.setSource(null, if (tag == .light) .light else .dark);
                    _ = try redrawInThemeFrom(app, tag == .light, rgb, prior_source, true);
                    return false;
                },
                .off => {
                    shared_theme.setSource(null, .off);
                    _ = try redrawInThemeFrom(app, terminalLight(), rgb, prior_source, true);
                    return false;
                },
                .named => |name| {
                    shared_theme.setSource(name, .none);
                    return redrawLeavingPin(app, if (was_pinned) watchTerminalMode(app) else null, rgb, prior_source);
                },
                .fx => {
                    shared_theme.setSource(null, .none);
                    _ = try redrawLeavingPin(app, if (was_pinned) watchTerminalMode(app) else null, rgb, prior_source);
                    return false;
                },
            }
        }

        /// The terminal's mode for resolving a theme: the last detected one,
        /// or the applied theme's when fx never detected it (it started
        /// pinned); `watchTerminalMode` then corrects it from the terminal.
        fn terminalLight() bool {
            return ui_render.themeModeLight();
        }

        /// Leaving a pin (light, dark, or off), learns the terminal's mode as
        /// startup does when the theme is not pinned, without its probe that
        /// waits: the switch draws in the applied theme's mode, and the
        /// terminal's background (OSC 11) and its color-scheme report redraw
        /// the theme when they differ (`applyThemeUpdateWithOrigin`). The background
        /// query goes out now, before the switch's frame can give the
        /// terminal a theme's own background, so the terminal answers with
        /// its own (`tests/tla/theme/TerminalColors.tla` ReadOnSwitch). When
        /// fx never learned the mode and the terminal answers neither,
        /// `COLORFGBG` settles it, as startup takes it when its probe gets no
        /// answer (`ui_render.environmentTerminalMode`). It waits for that
        /// answer, so a stale `COLORFGBG`, as a tmux or ssh session started
        /// from a terminal of the other mode keeps, draws no theme the
        /// terminal's reply then changes. With nothing to read, returns the
        /// mode to apply at once, which the caller notes once its redraw
        /// holds. During a paste or the native clear probe it writes no
        /// theme byte, and the loop sends what it held once they end.
        fn watchTerminalMode(app: *App) ?bool {
            const unanswered = if (shared_theme.terminalLight() == null) ui_render.environmentTerminalMode() else null;
            if (comptime !@hasField(App, "terminal") or !@hasField(App, "terminal_input_runtime")) return unanswered;
            const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
            const now_ms = io_mod.milliTimestamp();
            const may_ask = !themeWritesHeld(app);
            // A frame since the loop last looked can hold fx's background,
            // and a query after it would read fx's color.
            if (comptime @hasDecl(App, "noteOwnBackground")) app.noteOwnBackground();
            switch (monitor.startBackgroundRead(unanswered, may_ask, now_ms)) {
                // Nothing reads the terminal's replies, so fx asks it nothing,
                // as the loop never rearms such a monitor.
                .not_started => return unanswered,
                .waiting => {},
                .write_query => {
                    debug_trace.logf("theme", "theme_query_requested kind=background reason=pin_exit", .{});
                    if (app.terminal.requestThemeBackground()) |_| {
                        monitor.noteDa1SentWithProbes(app.terminal_input_runtime.terminal_cursor_probe.probes_started);
                    } else |err| {
                        debug_trace.logf("theme", "theme_query_failed kind=background err={t}", .{err});
                        monitor.noteDa1WriteUncertain();
                        monitor.failQuery(now_ms);
                    }
                },
            }
            if (!may_ask) {
                // A reply would go into the paste or the probe (RULES D9), so fx
                // writes no theme byte now. Once they end, the loop turns the
                // notifications on and asks for the color scheme, and then
                // writes the read's query (`main.zig` `collectThemeFacts`).
                debug_trace.logf("theme", "theme_writes_held reason=input_hold", .{});
                monitor.holdSchemeRequest();
                return null;
            }
            // A request a switch held during an earlier hold goes out now,
            // so the loop does not send it again, as it would once a pin
            // that came back in the hold ends.
            _ = monitor.takeHeldSchemeRequest();
            app.terminal.enableThemeNotifications() catch |err| {
                debug_trace.logf("theme", "theme_notification_enable_failed err={t}", .{err});
            };
            app.terminal.requestThemeColorScheme() catch |err| {
                debug_trace.logf("theme", "theme_color_scheme_query_failed err={t}", .{err});
            };
            return null;
        }

        /// Whether fx writes no theme byte now: a paste or the native clear
        /// probe holds its input, and a reply would go into the held bytes
        /// (RULES D9), as would tmux's color-scheme report, which follows the
        /// background a frame sets. The loop asks nothing then either
        /// (`main.zig` `collectThemeFacts`).
        pub fn themeWritesHeld(app: *const App) bool {
            if (comptime @hasField(App, "input_runtime")) {
                if (app.input_runtime.paste.active()) return true;
            }
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (comptime @hasField(@TypeOf(app.terminal_input_runtime), "native_clear_probe")) {
                    const probe = &app.terminal_input_runtime.native_clear_probe;
                    if (probe.active() or probe.awaitingLateResponse()) return true;
                }
            }
            return false;
        }

        /// Whether the next frame keeps the terminal's background: a read of
        /// the terminal's own waits to ask, and a frame that gave it fx's
        /// first would make the read find fx's color, so fx would settle on
        /// a guess (`theme_monitor.Monitor.keepsTerminalBackground`); or a
        /// hold keeps theme writes (`themeWritesHeld`). Once neither does, a
        /// frame gives the terminal the theme's (`flushRequestedFrame`).
        /// Every frame asks it, also the `/new` scrollback handoff's
        /// (`App.keepsTerminalBackground`).
        pub fn keepsTerminalBackground(app: *App) bool {
            if (comptime !@hasField(App, "terminal_input_runtime")) return false;
            const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
            // A frame since the loop last looked can have given the terminal
            // its own background back, which owes a read, as when one loop
            // pass draws a give-back and then a replayed switch.
            if (comptime @hasDecl(App, "noteOwnBackground")) app.noteOwnBackground();
            if (!monitor.keepsTerminalBackground() and !themeWritesHeld(app)) return false;
            monitor.noteBackgroundKept();
            return true;
        }

        /// Redraws after a switch out of a pin in `settled`, the mode that
        /// settled at once, or the one fx has, and notes `settled` as the
        /// terminal's only once the redraw holds, since a failed one puts the
        /// pin back with the theme it leaves on screen.
        fn redrawLeavingPin(app: *App, settled: ?bool, rgb: ?ui_render.TerminalRgb, prior_source: shared_theme.Source) !bool {
            const shown = try redrawInThemeFrom(app, settled orelse terminalLight(), rgb, prior_source, true);
            if (settled) |light| {
                if (!shared_theme.variantPinned()) ui_render.noteTerminalMode(light);
            }
            return shown;
        }

        /// Frees the themes the session kept. The theme on screen can point
        /// into them, a named theme or one a failed switch put back, and the
        /// resume line printed after shutdown reads its dim style, so fx's
        /// own theme for the same mode, whose text is static, takes its
        /// place first. A handed-off finalize that the exit left running
        /// past its handover still reads the theme, so the themes stay for
        /// the ending process (`tests/tla/session_picker/SessionOpen.tla`
        /// ReleaseThemes).
        pub fn releaseAppliedThemes(app: *App) void {
            if (comptime !@hasField(App, "applied_themes")) return;
            if (session_persistence.handedOffHoldsTheme()) {
                debug_trace.logf("theme", "event=applied_themes_left reason=handed_off_finalize", .{});
                return;
            }
            if (app.applied_themes.holds(shared_theme.current())) {
                ui_render.initTheme(ui_render.is_light, ui_render.activeTerminalBackground());
                shared_theme.noteSourceShown(false);
            }
            app.applied_themes.deinit();
        }

        /// Resolves the configured theme for a `light` or dark terminal and
        /// redraws the transcript in it after a switch from `prior_source`,
        /// which a failed redraw puts back with the prior theme. A `switching`
        /// redraw, as `/theme` and the `theme` setting make, finds the theme's
        /// source again, so a file added, fixed, or removed since the last
        /// switch applies, and a switch away from a named theme lets its source
        /// go. The new source replaces the app's only once the redraw holds, so
        /// a failed switch keeps the prior theme's files. The terminal's light
        /// and dark flips keep the source.
        fn redrawInThemeFrom(app: *App, light: bool, rgb: ?ui_render.TerminalRgb, prior_source: shared_theme.Source, switching: bool) !bool {
            return redrawInThemeFromWithOrigin(app, light, rgb, prior_source, switching, false);
        }

        fn redrawInThemeFromWithOrigin(
            app: *App,
            light: bool,
            rgb: ?ui_render.TerminalRgb,
            prior_source: shared_theme.Source,
            switching: bool,
            from_launch_probe: bool,
        ) !bool {
            const has_source = comptime @hasField(App, "theme_source");
            var picked: if (has_source) @FieldType(App, "theme_source") else void = if (has_source) .{} else {};
            var picked_taken = false;
            // An app without a source has nothing to pick into.
            _ = &picked;
            _ = &picked_taken;
            defer if (has_source and !picked_taken) picked.deinit(app.alloc);
            // Resolve the target first so the retint rewrites the old theme's
            // escapes into the new theme's, custom pairs included.
            const prior_theme = shared_theme.current();
            var resolved_target: ?shared_theme.Theme = null;
            // The recorded source is the choice: startup records FX_THEME's,
            // and `/theme` replaces it, so `/theme fx` shows fx's own theme
            // even when FX_THEME names one.
            if (shared_theme.sourceName()) |name| {
                // Custom themes re-resolve on live flips: sibling swap or
                // builtin fallback, same rule as startup, keeping the source
                // recorded at startup.
                // The theme resolves into a scratch arena, and the session
                // keeps one copy of each theme it applies. An app without
                // that store keeps the theme in its own allocator.
                const keeps_themes = comptime @hasField(App, "applied_themes");
                var scratch = std.heap.ArenaAllocator.init(app.alloc);
                defer scratch.deinit();
                const theme_alloc = if (keeps_themes) scratch.allocator() else app.alloc;
                const options: shared_theme.ParseOptions = .{ .truecolor = ui_render.truecolorIsEnabled() };
                const resolved = (if (has_source)
                    (if (switching) &picked else &app.theme_source).resolve(app.alloc, theme_alloc, name, light, options)
                else
                    themes.resolveNamed(theme_alloc, name, light, options)) catch |err| blk: {
                    debug_trace.logf("theme", "live_theme_resolve_failed name={s} err={t}", .{ name, err });
                    break :blk null;
                };
                if (if (resolved) |result| result.loaded() else null) |theme| {
                    resolved_target = if (keeps_themes) app.applied_themes.keep(app.alloc, theme) catch |err| {
                        // Nothing is applied yet: the prior theme stays, and
                        // so does its source.
                        shared_theme.restoreSource(prior_source);
                        return err;
                    } else theme;
                }
            }
            const target = resolved_target orelse if (shared_theme.sourcePin() == .off)
                shared_theme.off(light)
            else
                shared_theme.builtin(light);
            const prior_rgb = ui_render.activeTerminalBackground();

            // Sent messages draw from the active styles, so the new theme goes
            // in before the retint rebuilds the transcript from its entries.
            ui_render.applyTheme(target, rgb);
            app.shell.setCommandOutputRenderPolicy(shellStyles());
            app.shell.retintEntriesForTheme(app.alloc, prior_theme, target) catch |err| {
                debug_trace.logf("theme", "theme_transcript_retint_failed err={t} kept=old_colors", .{err});
                // The source first: applying a theme reads whether one is named.
                shared_theme.restoreSource(prior_source);
                ui_render.applyTheme(prior_theme, prior_rgb);
                app.shell.setCommandOutputRenderPolicy(shellStyles());
                return false;
            };
            // `/theme` marks a named theme current only while it shows.
            shared_theme.noteSourceShown(resolved_target != null);
            if (has_source and switching) {
                app.theme_source.deinit(app.alloc);
                app.theme_source = picked;
                picked_taken = true;
                // The file watch starts from the files this switch read, so
                // an edit made before its next check still applies.
                if (comptime @hasField(App, "theme_sync")) app.theme_sync.noteShownFiles(&app.theme_source);
            }
            app.pacer.retintForTheme(app.alloc, prior_theme, target) catch |err| {
                debug_trace.logf("theme", "theme_pending_retint_failed err={t} kept=old_colors", .{err});
            };
            // Each hidden agent keeps its own transcript and paced text.
            if (comptime @hasField(App, "child_agents") and @hasField(App, "main_screen")) {
                @import("app_agents_runtime.zig").Runtime(App).retintHiddenScreens(app, prior_theme, target);
            }
            if (from_launch_probe and !switching and comptime @hasDecl(@TypeOf(app.shell), "repaintInlineInActiveStyles")) {
                // A late launch background probe reply must never emit
                // `ESC[2J ESC[3J` and wipe pre-fx shell scrollback: repaint
                // the visible viewport inline in the new styles instead.
                app.shell.redrawEntriesInActiveStyles(app.alloc) catch |err| {
                    debug_trace.logf("theme", "styles_redraw_failed err={t} kept=old_rows reason=launch_theme_probe", .{err});
                };
                if (comptime @hasField(App, "child_agents") and @hasField(App, "main_screen")) {
                    @import("app_agents_runtime.zig").Runtime(App).redrawHiddenTranscripts(app);
                }
                app.shell.repaintInlineInActiveStyles();
                return resolved_target != null;
            }
            try redrawTranscriptsInNewStyles(app, "transcript_redrawn_in_new_theme");
            return resolved_target != null;
        }

        /// Draws every transcript again after a change to how its entries
        /// draw, such as a new theme, a new terminal background, or the
        /// `message_background` setting. A change that keeps the transcript's
        /// content leaves its drawn rows and cached renders current, so each
        /// transcript is drawn again from its entries, hidden agents' too,
        /// and the terminal is redrawn with its scrollback.
        pub fn redrawTranscriptsInNewStyles(app: *App, reason: []const u8) !void {
            app.shell.redrawEntriesInActiveStyles(app.alloc) catch |err| {
                debug_trace.logf("theme", "styles_redraw_failed err={t} kept=old_rows reason={s}", .{ err, reason });
            };
            app.shell.markTranscriptContentDirty();
            if (comptime @hasField(App, "child_agents") and @hasField(App, "main_screen")) {
                @import("app_agents_runtime.zig").Runtime(App).redrawHiddenTranscripts(app);
            }
            debug_trace.logf("theme", "event=theme_change_redraw dropped=terminal_screen_and_scrollback reason={s}", .{reason});
            try app.shell.requestTerminalReset(&app.metrics);
            app.shell.render_requests.request(.transcript);
        }

        pub fn shellStyles() transcript_runtime.Styles {
            return .{
                .system_notice_label_style = ui_render.system_notice_label_style,
                .system_notice_text_style = ui_render.system_notice_text_style,
                .reset_style = ui_render.reset_style,
                .dim_style = ui_render.dim_style,
                .notice_information_style = ui_render.system_notice_label_style,
                .notice_success_style = ui_render.green_style,
                .notice_warning_style = ui_render.warning_style,
                .notice_error_style = ui_render.red_style,
                .notice_cancelled_style = ui_render.dim_style,
                .code_highlight_theme = if (ui_render.is_light) .light else .dark,
            };
        }

        var model_completions_buf: [32][]const u8 = undefined;
        // The frame's columns: the footer borrows their labels until the next frame.
        var effort_picker_column: input_completion_runtime.CompletionRuntime(App).EffortColumn = .{};
        var effort_picker_labels_buf: [types.ReasoningEffort.max_options + 1][]const u8 = undefined;
        var speed_picker_column: input_completion_runtime.CompletionRuntime(App).SpeedColumn = .{};
        var provider_picker_column: provider_picker_runtime.ColumnBuffer = .{};
        /// The clock of `agent`'s waiting row while no turn of its own shows:
        /// its waiting prompt's from Enter, or, with no prompt, the clock of a
        /// provider or team switch the person started (`PromptRow.clockOr`).
        /// The footer and the event loop's beat both read it.
        pub fn waitingRowClock(app: *App, agent: *AppAgent) ?turn_clock.Marks {
            return agents.waitingRowOf(agent).clockOr(app_auth_runtime.Runtime(App).switchPreparationStartedMs(app));
        }

        noinline fn footerContext(
            app: *App,
            agent: *AppAgent,
            upgrade_status_buf: *[64]u8,
            waiting_note_buf: *[128]u8,
            shimmer_pos: i16,
            steering: *const SteeringProjection,
        ) render_input.RenderContext {
            const copy_query = app.input_runtime.picker.activeCopyPickerQuery(&app.input_runtime.edit_state);
            const model_query = input_completion_runtime.CompletionRuntime(App).modelPickerQuery(app);
            // A switch ends a wait for the person's answer, so its pickers show during the turn.
            const provider_picker_during_turn = app_auth_runtime.Runtime(App).requestWaitsForAnswer(app, agent);
            // `/effort ` lists the current model's levels.
            const effort_command = if (model_query) |query| query.command == .effort else false;
            // The model the open `/model` column picked in the text, which the
            // footer previews; none once the column is hidden or gone.
            const pending_model: ?[]const u8 = if (model_query) |query|
                (if (query.command == .model and query.stage != .model) query.model else null)
            else
                null;
            // Read once for the whole frame: the model the footer shows, which is the pending pick's when one is open.
            const visible_model = pending_model orelse provider_runtime.modelOf(app, agent);
            const visible_capabilities = if (pending_model != null)
                model_query.?.capabilities
            else
                model_capabilities.resolveForApp(App, app, visible_model);
            // The level the `/effort ` column highlights, which the status line
            // shows until the column applies or closes.
            var effort_command_preview: ?types.ReasoningEffort = null;
            // A model with no levels, or none loaded yet, shows no `/effort `
            // column, as `/model` skips its effort column; Enter runs the
            // command, which says why.
            var effort_command_without_levels = false;
            var model_picker_stage: picker_state.ModelPickerStage = .model;
            var picker_items: []const []const u8 = &.{};
            var picker_index: usize = 0;
            var picker_window_start: usize = 0;
            var picker_anchor: usize = 0;

            if (model_query) |picker_query| {
                model_picker_stage = picker_query.stage;
                picker_anchor = picker_query.token_start;
                const columns = input_completion_runtime.CompletionRuntime(App);
                switch (picker_query.stage) {
                    .model => {
                        const column = columns.modelColumn(app, picker_query.query, &model_completions_buf);
                        picker_items = column.rows;
                        picker_index = column.index;
                        picker_window_start = column.window_start;
                    },
                    .effort => {
                        var levels: [effort_menu.max_options]types.ReasoningEffort = undefined;
                        const level_count = columns.effortColumnLevels(picker_query.command, visible_capabilities, &levels);
                        effort_command_without_levels = effort_command and level_count == 0;
                        effort_picker_column = columns.effortColumnFrom(app, picker_query, visible_capabilities);
                        for (effort_picker_column.values[0..effort_picker_column.count], 0..) |*level, i| {
                            effort_picker_labels_buf[i] = level.displayLabel();
                        }
                        picker_items = effort_picker_labels_buf[0..effort_picker_column.count];
                        picker_index = effort_picker_column.index;
                        picker_window_start = effort_picker_column.window_start;
                        if (effort_command) {
                            effort_command_preview = columns.selectedEffortCompletionFrom(app, picker_query, visible_capabilities);
                        }
                    },
                    .fast => {
                        speed_picker_column = columns.speedColumn(app, picker_query, visible_capabilities);
                        picker_items = speed_picker_column.rows();
                        picker_index = speed_picker_column.index;
                        picker_window_start = speed_picker_column.window_start;
                    },
                }
            }

            var copy_picker_failed = false;
            if (copy_query) |query| {
                picker_items = input_completion_runtime.CompletionRuntime(App).copyPickerCompletions(app, agent) catch |err| blk: {
                    debug_trace.logf("input", "copy picker failed err={t}", .{err});
                    copy_picker_failed = true;
                    break :blk &.{};
                };
                picker_index = input_completion_runtime.CompletionRuntime(App).copyPickerIndex(app, picker_items);
                picker_window_start = input_completion_runtime.CompletionRuntime(App).copyPickerWindowStart(app, picker_items.len, picker_index);
                picker_anchor = query.token_start;
            }

            const provider_query = if (model_query == null and copy_query == null)
                provider_picker_runtime.Runtime(App).columnQuery(app)
            else
                null;
            var provider_stage: picker_state.ProviderPickerStage = .provider;
            var provider_picker_items: []const []const u8 = &.{};
            var provider_picker_annotations: []const []const u8 = &.{};
            var provider_picker_detail_lines: []const []const u8 = &.{};
            var provider_picker_index: usize = 0;
            var provider_picker_window_start: usize = 0;
            var provider_picker_anchor: usize = 0;
            if (provider_query) |picker_query| {
                provider_stage = picker_query.stage;
                provider_picker_anchor = picker_query.token_start;
                const count = provider_picker_runtime.Runtime(App).columnOptions(app, picker_query, &provider_picker_column);
                provider_picker_items = provider_picker_column.labels[0..count];
                provider_picker_annotations = provider_picker_column.annotations[0..count];
                switch (picker_query.stage) {
                    .provider => {
                        provider_picker_index = app.input_runtime.picker.draft.provider_column_index;
                        provider_picker_window_start = app.input_runtime.picker.draft.provider_column_window_start;
                    },
                    .method => {
                        provider_picker_index = app.input_runtime.picker.draft.method_column_index;
                        provider_picker_window_start = app.input_runtime.picker.draft.method_column_window_start;
                    },
                    .team => {
                        provider_picker_index = app.input_runtime.picker.draft.team_column_index;
                        provider_picker_window_start = app.input_runtime.picker.draft.team_column_window_start;
                    },
                    .key_source => {
                        provider_picker_index = app.input_runtime.picker.draft.key_source_column_index;
                        provider_picker_window_start = app.input_runtime.picker.draft.key_source_column_window_start;
                    },
                    .api_key => {},
                }
                provider_picker_detail_lines = provider_picker_runtime.Runtime(App).selectedDetailLines(
                    app,
                    picker_query,
                    &provider_picker_column,
                    provider_picker_index,
                );
            }

            const completion_rt = input_completion_runtime.CompletionRuntime(App);
            const file_query = if (copy_query == null and model_query == null and provider_query == null and completion_rt.hasFileQuery(app))
                app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state)
            else
                null;
            const file_view = completion_rt.filePickerView(app);
            const file_anchor = if (file_query) |fq| fq.at_offset else 0;
            const file_selection = if (file_view.receipt) |receipt| receipt.selected else null;
            const file_status: ?[]const u8 = switch (file_view.status) {
                .unavailable => app.input_runtime.picker.draft.file_completion.unavailableNotice(),
                .stale => "Selection unavailable. navigate to choose; tab to retry.",
                .loading, .ready, .empty => null,
            };
            const inline_completion =
                input_completion_runtime.CompletionRuntime(App).visibleInlineCompletion(app, agent);

            const active_capabilities_pending = pending_model == null and visible_capabilities.catalog_loading and !visible_capabilities.catalog_listed;
            const model_supports_fast = visible_capabilities.supports_fast_mode;
            const model_supports_effort = visible_capabilities.reasoning_efforts.len > 0 or
                (active_capabilities_pending and !agent.effort.isDefault());
            const visible_effort = if (effort_command_preview) |effort|
                effort
            else if (pending_model != null and model_supports_effort)
                pickerEffortPreview(app, model_query.?, visible_capabilities) orelse model_capabilities.effectiveEffort(visible_capabilities, agent.effort)
            else if (active_capabilities_pending)
                agent.effort
            else
                model_capabilities.effectiveEffort(visible_capabilities, agent.effort);
            const active_fast_mode_model_bound = if (comptime @hasDecl(App, "fastModeModelBound"))
                app.fastModeModelBound(agent)
            else
                true;
            const fast_indicator_active = if (pending_model != null)
                visible_capabilities.intrinsic_fast or
                    (model_supports_fast and pickerSpeedPreview(app, model_query.?, visible_capabilities).fast_mode)
            else
                model_capabilities.fastMarkShown(
                    visible_capabilities,
                    provider_runtime.providerOf(app, agent),
                    session_commands.Commands(App).fastModeOf(app, agent),
                    active_fast_mode_model_bound,
                );

            const upgrade_label = app.upgrader.statusLabel(upgrade_status_buf);
            const yolo_warning_active =
                if (comptime @hasField(App, "permission_state") and
                @hasField(App, "permission_engine"))
                    app_permission_runtime.Runtime(App).yoloWarningActive(app)
                else
                    false;
            // The settings menu reads the screen model's capabilities, which are the visible ones unless a picker shows another model.
            const settings_capabilities = if (std.mem.eql(u8, visible_model, provider_runtime.model(app))) visible_capabilities else null;
            const settings_snapshot = app_commands.settingsCatalogSnapshotFrom(app, settings_capabilities);
            const now_ms = io_mod.milliTimestamp();
            var visible_stream = agent.stream;
            if (visible_stream.active) {
                const cancel_requested = if (comptime agents.hasAgentField(App, "worker"))
                    if (comptime @hasDecl(@TypeOf(agent.worker), "isCancelRequested"))
                        agent.worker.isCancelRequested()
                    else
                        false
                else
                    false;
                if (cancel_requested) {
                    const stops_turn = if (comptime @hasDecl(
                        @TypeOf(agent.worker),
                        "cancellationStopsTurn",
                    ))
                        agent.worker.cancellationStopsTurn()
                    else
                        true;
                    if (stops_turn) visible_stream.active = false;
                }
            }
            if (visible_stream.active and steering.pending_feedback.len > 0) visible_stream.phase = .working;
            if (!visible_stream.active and app.pacer.hasCompletedAssistantPresentationTail()) {
                if (app.pacer.completedAssistantPresentationTokenProgress()) |progress| {
                    visible_stream.token_progress = progress;
                }
                if (app.pacer.completedAssistantPresentationStartedMs()) |started_ms| {
                    visible_stream.turn_started_ms = started_ms;
                }
            }

            var statusline = buildStatuslineItems(app, agent, visible_capabilities);
            if (comptime agents.hasAgentField(App, "routed_model")) {
                if (pending_model == null) {
                    const shown_provider = provider_runtime.providerOf(app, agent);
                    statusline.routed_model = agent.routed_model.routedFor(shown_provider.label(), visible_model);
                }
            }
            statusline.ultrafast_indicator_active = if (pending_model != null)
                visible_capabilities.supports_ultrafast_mode and pickerSpeedPreview(app, model_query.?, visible_capabilities).ultrafast_mode
            else if (comptime @hasDecl(@TypeOf(agent.worker), "ultrafastMode"))
                agent.worker.ultrafastMode()
            else
                false;

            const waiting_note: []const u8 = if (comptime @hasDecl(App, "hiddenAgentWaitingNote"))
                app.hiddenAgentWaitingNote(waiting_note_buf)
            else
                "";
            const idle_wait: activity_status.IdleWait = if (comptime @hasDecl(App, "subagentWaitAt"))
                app.subagentWaitAt(now_ms)
            else
                .{};
            // A waiting note takes the subagents' count's place, and the
            // monitors stay beside it.
            const background: render_input.BackgroundWork = .{
                .working_subagents = if (comptime @hasDecl(App, "hiddenSubagentsWorking"))
                    (if (waiting_note.len == 0) app.hiddenSubagentsWorking() else 0)
                else
                    0,
                .monitors = idle_wait.monitors,
                .reminders = idle_wait.reminders,
            };
            return .{
                .slash_registry = app.slashRegistry(),
                .stream = visible_stream,
                .compaction = if (comptime @hasDecl(@TypeOf(agent.worker), "compactionActivitySnapshot")) agent.worker.compactionActivitySnapshot() else .{},
                .waiting_clock = waitingRowClock(app, agent),
                .completed_assistant_presentation_tail = app.pacer.hasCompletedAssistantPresentationTail(),
                .writing_response = app.pacer.hasPending(),
                // A launch credential still loading must not flash "run /login".
                .has_api_key = app.auth.credentialSource() != null or
                    (if (comptime @hasDecl(@TypeOf(app.auth), "startupCredentialPending")) app.auth.startupCredentialPending() else false),
                .model = visible_model,
                .pending_images = agent.pending_images.items,
                // The agent on screen's own mode.
                .permission_mode = app_permission_runtime.Runtime(App).currentMode(app),
                .steering_messages = steering.messages,
                .steering_waits_for_boundary = steering.waits_for_boundary,
                .fast_indicator_active = fast_indicator_active,
                .effort = visible_effort,
                .model_supports_effort = model_supports_effort,
                .ctrl_c_pending = app.input_runtime.gestures.ctrlCExitArmed(),
                .shimmer_pos = shimmer_pos,
                .now_ms = now_ms,
                .model_query_active = copy_query != null or (model_query != null and !effort_command_without_levels),
                .copy_query_active = copy_query != null,
                .model_picker_stage = model_picker_stage,
                .model_completions_loading = if (model_query != null and model_picker_stage == .model) app.isModelCacheLoading() else false,
                .model_completions_failed = copy_picker_failed or (copy_query != null and app.input_runtime.picker.draft.copy_snapshot_stale) or (if (model_query != null and model_picker_stage == .model) app.isModelCacheFailed() else false),
                .model_completions = picker_items,
                .model_completion_index = picker_index,
                .model_completion_window_start = picker_window_start,
                .model_completion_anchor = picker_anchor,
                .provider_query_active = provider_query != null,
                .provider_picker_stage = provider_stage,
                .provider_picker_completions = provider_picker_items,
                .provider_picker_annotations = provider_picker_annotations,
                .provider_picker_detail_lines = provider_picker_detail_lines,
                .provider_picker_completion_index = provider_picker_index,
                .provider_picker_completion_window_start = provider_picker_window_start,
                .provider_picker_completion_anchor = provider_picker_anchor,
                .file_query_active = file_query != null,
                .file_completions = file_view.items,
                .file_completion_index = file_selection orelse 0,
                .file_completion_has_selection = file_selection != null,
                .file_completion_status = file_status,
                .file_completion_window_start = app.input_runtime.picker.draft.file_completion_window_start,
                .file_completion_anchor = file_anchor,
                .file_completions_loading = file_view.status == .loading,
                .file_completions_failed = file_view.status == .unavailable,
                .inline_completion_suffix = if (inline_completion) |completion|
                    completion.suffix()
                else
                    "",
                .auth_picker = app.auth.pickerView(),
                .auth_picker_during_turn = app_auth_runtime.Runtime(App).signInPickerShowsDuringTurn(app, agent),
                .provider_picker_during_turn = provider_picker_during_turn,
                .skills_menu = if (comptime @hasField(App, "skills"))
                    render_input.skillsMenuProjection(&app.skills, app.input_runtime.edit_state.input.items)
                else
                    .{},
                .mcp_host_menu = if (comptime @hasField(App, "mcp")) .{
                    .state = app.mcp.host_menu,
                    .rows = app.mcp.host_menu_rows,
                    .filter = app.input_runtime.edit_state.input.items,
                    .tools = app.mcp.host_menu_tools,
                    .notes = app.mcp.host_menu_notes,
                    .sign_in_url = app.mcp.hostMenuSignInUrl(),
                    .marker_phase = shimmer_pos,
                    .reloading = app.mcp.reloading(),
                } else .{},
                .monitor_menu = if (comptime monitor_supported and @hasField(App, "monitor_menu")) .{
                    .state = app.monitor_menu,
                    .filter = app.input_runtime.edit_state.input.items,
                } else .{},
                .help_menu = render_input.helpMenuProjection(
                    &app.input_runtime.help_menu,
                    app.slashRegistry(),
                    app.input_runtime.edit_state.input.items,
                ),
                .settings_menu = if (comptime @hasField(App, "model_cache"))
                    render_input.settingsMenuWithModels(
                        &app.input_runtime.settings_menu,
                        settings_snapshot,
                        &app.model_cache,
                        app.input_runtime.edit_state.input.items,
                    )
                else
                    render_input.settingsMenuProjection(
                        &app.input_runtime.settings_menu,
                        settings_snapshot,
                        app.input_runtime.edit_state.input.items,
                    ),
                .model_menu = if (comptime @hasField(App, "model_cache"))
                    render_input.modelMenuProjection(&app.model_cache, app.input_runtime.edit_state.input.items)
                else
                    .{},
                .session_menu = if (comptime agents.hasAgentField(App, "session_persistence")) .{
                    .active = agent.session_persistence.session_picker.active,
                    .load_state = agent.session_persistence.session_picker.load_state,
                    .summaries = agent.session_persistence.session_picker.summaries.items,
                    .has_more = agent.session_persistence.session_picker.has_more,
                    .loading_more = agent.session_persistence.session_picker.loading_more,
                    .scope = agent.session_persistence.session_picker.scope,
                    .selected_index = agent.session_persistence.session_picker.selected,
                    .window_start = agent.session_persistence.session_picker.window_start,
                    .query = app.input_runtime.edit_state.input.items,
                    .now_ms = now_ms,
                    .selection_failure = agent.session_persistence.session_picker.selection_failure,
                    .opening_id = agent.session_persistence.session_picker_open.openingId(),
                    .folder_question = if (agent.session_persistence.session_picker_open.question) |question| .{
                        .folder = question.folder,
                        .session_id = question.request.session_id,
                        .refused = question.refused,
                    } else null,
                    .rest_loading = agent.session_persistence.pickerListingRest(),
                    .enter_while_loading = agent.session_persistence.session_picker.enter_while_loading,
                    .marker_phase = shimmer_pos,
                } else .{},
                .fork_menu = if (comptime agents.hasAgentField(App, "session_persistence"))
                    app_session_runtime.forkMenuProjection(&agent.session_persistence.fork_menu)
                else
                    .{},
                .effort_menu = render_input.effortMenuProjection(&app.input_runtime.effort_menu),
                .agents_menu = if (comptime @hasDecl(App, "agentsMenuProjection")) app.agentsMenuProjection() else .{},
                .statusline_menu = render_input.statuslineMenuProjection(
                    &app.input_runtime.statusline_menu,
                    settings_snapshot,
                ),
                .info_panel = render_input.infoPanelProjection(
                    &app.input_runtime.info_panel,
                    app.shell.layout.cols,
                    app.shell.layout.rows,
                ),
                .usage_menu = render_input.usageMenuProjection(
                    &app.input_runtime.usage_menu,
                    if (app.input_runtime.usage_menu.active) app.input_runtime.edit_state.input.items else "",
                ),
                .workspace_menu = if (comptime @hasDecl(App, "workspaceAccess"))
                    render_input.workspaceMenuProjection(
                        &app.input_runtime.workspace_menu,
                        app.workspace_root,
                        app.workspaceAccess(),
                    )
                else
                    .{},
                .upgrade_status = upgrade_label,
                .agent_label = if (comptime @hasDecl(App, "footerAgentLabel")) app.footerAgentLabel() else "",
                .waiting_note = waiting_note,
                .background = background,
                .idle_wait = idle_wait,
                .mcp_status = if (comptime @hasField(App, "mcp")) app.mcp.hostStatusText() else "",
                .hook_status = hookStatusText(app),
                .trace_status = if (comptime @hasField(App, "trace_job")) app.trace_job.statusText() else "",
                .status_note = statusNoteText(app),
                .status_note_warns = if (orphanDiscardHintShown(app))
                    false
                else if (comptime @hasField(App, "status_note"))
                    app.status_note.warns()
                else
                    false,
                .status_note_replaces_hint = orphanDiscardHintShown(app),
                .gate_status = if (comptime @hasField(App, "hook_gate")) app.hook_gate.statusText() else "",
                .danger_status = if (yolo_warning_active)
                    app_permission_runtime.yolo_warning_text
                else
                    "",
                .danger_status_compact = if (yolo_warning_active)
                    app_permission_runtime.yolo_warning_compact_text
                else
                    "",
                .esc_clear_armed = app.input_runtime.gestures.escapeClearArmed(),
                .esc_interrupt_armed = app.input_runtime.gestures.escapeInterruptArmed(),
                .question = shownQuestion(app, agent),
                .statusline = statusline,
                .activity = app.shell.worker_status_state().projection() orelse .none,
                .input = &app.input_runtime,
            };
        }

        /// The level the open `/model` column previews: the one the text
        /// picked, or the one Enter would pick in the effort column.
        fn pickerEffortPreview(app: *App, query: picker_state.ModelPickerQuery, capabilities: model_capabilities.Capabilities) ?types.ReasoningEffort {
            if (query.stage == .fast) return query.effort;
            return input_completion_runtime.CompletionRuntime(App).selectedEffortCompletionFrom(app, query, capabilities);
        }

        fn buildStatuslineItems(
            app: *App,
            agent: *AppAgent,
            visible_capabilities: model_capabilities.Capabilities,
        ) ui_render.StatuslineItems {
            var items: ui_render.StatuslineItems = .{};
            if (comptime @hasField(App, "workspace_identity") and
                @hasField(App, "workspace_root"))
            {
                const identity = app.workspace_identity.refresh(
                    app.alloc,
                    app.workspace_root,
                ) catch app.workspace_identity.snapshot();
                items.workspace_label = identity.workspace_label;
                items.git_branch = identity.git_branch;
            }
            if (app.statusline_context) {
                items.context_used = agents.loadTotal(&agent.total_input_tokens);
                items.context_total = visible_capabilities.context_window;
            }
            if (comptime @hasField(App, "statusline_session")) {
                if (app.statusline_session) {
                    items.session_title = app_session_runtime.Runtime(App).cachedSessionTitle(agent);
                }
            }
            return items;
        }

        /// The speed the open `/model` column previews: the one Enter would
        /// pick in the speed column, else the speed in use.
        fn pickerSpeedPreview(
            app: *App,
            query: picker_state.ModelPickerQuery,
            capabilities: model_capabilities.Capabilities,
        ) input_completion_runtime.CompletionRuntime(App).SpeedSelection {
            const columns = input_completion_runtime.CompletionRuntime(App);
            if (query.stage == .fast) {
                if (columns.selectedSpeedCompletion(app, query, capabilities)) |speed| return speed;
            }
            return columns.speedSelection(columns.speedInUse(app)).?;
        }

        const max_exit_transcript_replay_frames: usize = 64;
        const max_exit_transcript_replay_ms: i64 = 1_000;

        /// Resolves any assistant text still held by the response-language gate
        /// when the process exits (`/exit`, `/quit`, `SIGTERM`, `SIGHUP`, etc.):
        /// accepted or undecidable text commits once through the live markdown
        /// renderer (preserving control escaping) so the exit replay loop below
        /// prints it before the resume hint; rejected wrong-language text is
        /// dropped cleanly.
        fn releaseHeldLanguageTextForExit(app: *App) bool {
            if (comptime !@hasDecl(App, "screenAgent") or !@hasDecl(App, "pacerEmit")) return false;
            const agent = app.screenAgent();
            if (comptime !@hasDecl(@TypeOf(agent.worker), "takeHeldLanguageText")) return false;
            const held = agent.worker.takeHeldLanguageText(app.alloc) orelse return false;
            defer app.alloc.free(held.text);
            if (held.text.len == 0) return false;
            const actual = response_language.evidence(held.text).script;
            if (held.expected != null and actual != null and actual.? != held.expected.?) return false;
            app_session_runtime.Runtime(App).writeAssistantHistoryMarkdown(app, held.text) catch return false;
            return true;
        }

        /// Writes any transcript rows still owed to the primary screen or
        /// scrollback before process exit takes owed notices, hands the
        /// terminal back, and prints the resume hint (UI-7.1, RULES A4). Leaves
        /// `Ctrl+O` through the same `closeFullTranscript` + `flow_unwritten` /
        /// `historyCatchupPending` replay that interactive close uses, routed
        /// through the single `flush_frame` coordinator and bounded in frames
        /// and time so exit stays instant on busy terminals (RULES P2).
        pub fn flushOwedTranscriptForExit(
            app: *App,
            flush_frame: *const fn (*App) anyerror!void,
        ) void {
            flushOwedTranscriptForExitWithClock(app, flush_frame, io_mod.awakeMilliTimestamp);
        }

        fn flushOwedTranscriptForExitWithClock(
            app: *App,
            flush_frame: *const fn (*App) anyerror!void,
            now_ms_fn: *const fn () i64,
        ) void {
            if (comptime !@hasField(App, "terminal")) return;
            if (!app.shell.has_committed_frame and
                !app.shell.footer_viewport.has_frame and
                app.terminal.alternate_screen_owner == .none)
            {
                return;
            }
            if (app.shell.terminal_dimensions_invalid or
                app.shell.layout.rows == 0 or
                app.shell.layout.cols == 0)
            {
                return;
            }
            const replay_deadline_ms = now_ms_fn() + max_exit_transcript_replay_ms;
            if (!app.shell.drainOwedBytesUntilWithClock(&app.metrics, replay_deadline_ms, now_ms_fn)) {
                debug_trace.logf(
                    "shutdown",
                    "exit_transcript_flush frames=0 flow_unwritten={} catchup={} owed_bytes={d}",
                    .{ app.shell.flow_unwritten, app.shell.historyCatchupPending(), app.shell.totalOwedBytes() },
                );
                return;
            }
            if (shell_runtime.resizeBlocksFrameCommit(&app.shell)) return;
            if (app.shell.sessionScrollbackHandoffPending()) return;
            var froze_held_block = false;
            if (app.shell.hasHeldBlock()) {
                app.shell.freezeAssistantTail(app.alloc, "exit") catch {};
                froze_held_block = true;
            }

            if (app.terminal.fullTranscriptScreenActive() or app.shell.fullTranscriptActive()) {
                // Composable exit release for response-language-held assistant text:
                // run before the owed-rows guard so Ctrl+O closes and replays if
                // held prose or a frozen held block is the only owed primary work.
                const released_held_language = releaseHeldLanguageTextForExit(app);
                const flushed_pending_summary = app.shell.flushPendingTurnSummary(app.alloc) catch false;
                if (!froze_held_block and !released_held_language and !flushed_pending_summary and !app.shell.fullTranscriptOwesPrimaryRows()) return;
                // Best effort: if closing the alternate screen fails on exit,
                // `shutdownInteractiveShellForProcessExit` still restores modes.
                app_lifecycle.closeFullTranscript(
                    app.alloc,
                    &app.terminal,
                    &app.shell,
                    &app.metrics,
                ) catch return;
            } else if (app.terminal.alternate_screen_owner != .none) {
                return;
            } else {
                // Composable exit release for response-language-held assistant text:
                // decides held text using the same rule as cancel (accepted/undecidable
                // renders and commits once, escaped, before the exit frame replay;
                // rejected wrong-language text is dropped).
                const released_held_language = releaseHeldLanguageTextForExit(app);
                if (app.shell.terminal_reset_pending) return;
                const flushed_pending_summary = app.shell.flushPendingTurnSummary(app.alloc) catch false;
                if (!froze_held_block and
                    !released_held_language and
                    !flushed_pending_summary and
                    !app.shell.flow_unwritten and
                    !app.shell.historyCatchupPending() and
                    app.shell.tail_block_previews.pausedBlock() == null)
                {
                    return;
                }
            }

            const prev_suppress_idle_wait = app.shell.suppress_idle_wait;
            app.shell.suppress_idle_wait = true;
            defer app.shell.suppress_idle_wait = prev_suppress_idle_wait;
            app.shell.releaseHistoryFillHold();

            // Process exit ends all live streaming; freeze any already-shown
            // provisional tail and release finality-held rows into scrollback
            // before handing the terminal back (UI-7.1, RULES A4).
            if (!froze_held_block) {
                app.shell.freezeAssistantTail(app.alloc, "exit") catch {};
            }
            app.shell.notebook.transcript_release.policy = .append_only;
            app.shell.notebook.transcript_release.assistant_tail_writable = false;
            app.shell.render_requests.input_awaits_frame = false;
            if (!app.shell.render_requests.hasPending()) {
                app.shell.render_requests.request(.transcript);
            }
            var frames: usize = 0;
            while (frames < max_exit_transcript_replay_frames) : (frames += 1) {
                if (now_ms_fn() >= replay_deadline_ms) break;
                if (!app.shell.drainOwedBytesUntilWithClock(&app.metrics, replay_deadline_ms, now_ms_fn)) break;
                if (app.terminal.alternate_screen_owner != .none) break;

                const before_diag = app.shell.transcriptCommitDiagnostic();
                const before_unwritten = app.shell.flow_unwritten;
                const before_dirty = app.shell.transcript_band_dirty;
                const before_catchup = app.shell.historyCatchupPending();

                if (!before_unwritten and
                    !before_dirty and
                    !before_catchup and
                    !app.shell.render_requests.hasPending())
                {
                    break;
                }

                // Best effort: a write failure or hangup during exit stops the
                // flush immediately so terminal restore still runs (RULES P2).
                flush_frame(app) catch break;

                if (!app.shell.drainOwedBytesUntilWithClock(&app.metrics, replay_deadline_ms, now_ms_fn)) break;
                const after_diag = app.shell.transcriptCommitDiagnostic();
                if (!app.shell.flow_unwritten and
                    !app.shell.transcript_band_dirty and
                    !app.shell.historyCatchupPending())
                {
                    break;
                }

                const progressed = before_unwritten != app.shell.flow_unwritten or
                    before_dirty != app.shell.transcript_band_dirty or
                    before_catchup != app.shell.historyCatchupPending() or
                    before_diag.state != after_diag.state or
                    before_diag.history_visual_offset != after_diag.history_visual_offset or
                    before_diag.visual_offset != after_diag.visual_offset;
                if (!progressed) break;

                if (!app.shell.render_requests.hasPending()) {
                    app.shell.render_requests.request(.transcript);
                }
            }
            debug_trace.logf(
                "shutdown",
                "exit_transcript_flush frames={d} flow_unwritten={} catchup={} owed_bytes={d}",
                .{ frames, app.shell.flow_unwritten, app.shell.historyCatchupPending(), app.shell.totalOwedBytes() },
            );
        }

        pub fn flushRequestedFrame(app: *App, agent: *AppAgent) !void {
            // Apply any launch background probe reply that arrived during the
            // first pass's input read before painting frame 1.
            if (comptime @hasField(@TypeOf(app.shell), "has_committed_frame")) {
                if (!app.shell.has_committed_frame) {
                    if (comptime @hasField(App, "terminal_input_runtime")) {
                        if (!ui_render.themeInputLocked()) {
                            if (app.terminal_input_runtime.terminal_theme_monitor.takeSettledUpdate()) |update| {
                                debug_trace.logf("theme", "theme_update_settled light={s} rgb={s}", .{
                                    if (update.light) "true" else "false",
                                    if (update.rgb == null) "fallback" else "terminal",
                                });
                                try applyThemeUpdateWithOrigin(app, update.light, update.rgb, update.from_launch_probe);
                            }
                        }
                    }
                }
            }
            // A frame kept the terminal's background for a read or a hold
            // that no longer needs it, so the theme's goes out now, also when
            // the read's answer changes nothing.
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (!themeWritesHeld(app) and app.terminal_input_runtime.terminal_theme_monitor.takeBackgroundRelease()) {
                    debug_trace.logf("theme", "theme_background_released", .{});
                    app.shell.render_requests.request(.footer);
                }
            }
            // Owed bytes go out as soon as the terminal takes bytes, before
            // and without any frame. At most one frame is in flight: while a
            // frame's tail is still owed, or a busy terminal still cannot take
            // bytes, plan no new frame; the requests stay, the loop keeps
            // reading keys, and changes coalesce into the next frame
            // (`transcript_io.frameMayGoOut`, which fx ask follows too).
            if (comptime @hasDecl(@TypeOf(app.shell), "frameMayGoOut")) {
                if (!try app.shell.frameMayGoOut(&app.metrics)) return;
            }
            if (comptime @hasDecl(@TypeOf(app.shell), "sessionScrollbackHandoffPending")) {
                if (app.shell.sessionScrollbackHandoffPending()) return;
            }
            if (app.shell.terminal_dimensions_invalid or app.shell.layout.rows == 0 or app.shell.layout.cols == 0) return;
            const has_resize_lifecycle =
                @hasField(@TypeOf(app.shell), "pending_resize_observation");
            if (comptime has_resize_lifecycle) {
                if (shell_runtime.resizeBlocksFrameCommit(&app.shell)) return;
            }
            // The `/theme` list's preview damages the screen before the
            // frame reads its requests.
            if (comptime @hasField(App, "theme_preview")) app_theme_preview_runtime.Runtime(App).sync(app, agent);
            const render_requests = activeRenderRequests(app);
            var attempt = (try render_requests.beginAttempt()) orelse return;
            const snapshot = attempt.snapshot;
            var reason_buf: [128]u8 = undefined;
            const reason_names = renderReasonNames(snapshot.reasons, &reason_buf);
            debug_trace.logf(
                "frame_schedule",
                "attempt_begin reasons={s} reason_count={d} invalidations={d} resize_blocked={s} animation_phase={d} animation_generation={d} animation_deadline_ms={d}",
                .{
                    reason_names,
                    snapshot.reasons.count(),
                    snapshot.invalidations.len,
                    if (render_requests.blocksFrameCommit()) "true" else "false",
                    render_requests.visibleAnimationPhase(),
                    if (snapshot.animation_candidate) |candidate| candidate.generation else 0,
                    render_requests.animation_next_deadline_ms,
                },
            );
            defer attempt.deinit();

            const resize_commit = if (comptime has_resize_lifecycle)
                shell_runtime.pendingResizeFrameCommit(
                    &app.shell,
                    snapshot.reasons.contains(.resize),
                )
            else
                shell_runtime.ResizeFrameCommit.none;
            const attempted = attemptRequestedFrame(app, agent, snapshot) catch |err| {
                noteApprovalOnTerminal(app, null);
                noteQuestionOnTerminal(app, 0);
                attempt.restore();
                if (comptime @hasField(App, "terminal")) {
                    // Best-effort cleanup while recovering from the failed frame attempt; the original error is returned.
                    _ = app_lifecycle.closeFullTranscriptIfActive(
                        app.alloc,
                        &app.terminal,
                        &app.shell,
                        &app.metrics,
                    ) catch {};
                }
                debug_trace.logf(
                    "frame_schedule",
                    "attempt_restore outcome=error err={t} reasons={s} reason_count={d} invalidations={d} pending_reason_count={d} animation_phase={d} animation_deadline_ms={d}",
                    .{
                        err,
                        reason_names,
                        snapshot.reasons.count(),
                        snapshot.invalidations.len,
                        render_requests.pendingReasonCount(),
                        render_requests.visibleAnimationPhase(),
                        render_requests.animation_next_deadline_ms,
                    },
                );
                diagnostics.recordRenderEvent(
                    .commit,
                    "frame_error err={s} reasons={s} pending_reasons={d}",
                    .{ @errorName(err), reason_names, render_requests.pendingReasonCount() },
                );
                return err;
            };
            const result = attempted orelse {
                attempt.restore();
                render_requests.noteInputPendingAbort();
                debug_trace.logf(
                    "frame_schedule",
                    "attempt_restore outcome=input_pending reasons={s} reason_count={d} invalidations={d} consecutive_aborts={d}",
                    .{
                        reason_names,
                        snapshot.reasons.count(),
                        snapshot.invalidations.len,
                        render_requests.consecutive_input_pending_aborts,
                    },
                );
                return;
            };

            if (!result.is_committed()) {
                noteApprovalOnTerminal(app, null);
                noteQuestionOnTerminal(app, 0);
                input_completion_runtime.CompletionRuntime(App).distrustFilePicker(app);
                render_requests.resetInputPendingAbortStreak();
                attempt.restore();
                debug_trace.logf(
                    "frame_schedule",
                    "attempt_restore outcome={s} reasons={s} reason_count={d} invalidations={d} pending_reason_count={d} animation_phase={d} animation_deadline_ms={d}",
                    .{
                        @tagName(result.shadow_state),
                        reason_names,
                        snapshot.reasons.count(),
                        snapshot.invalidations.len,
                        render_requests.pendingReasonCount(),
                        render_requests.visibleAnimationPhase(),
                        render_requests.animation_next_deadline_ms,
                    },
                );
                return;
            }

            if (result.file_picker_receipt) |receipt| {
                input_completion_runtime.CompletionRuntime(App).acknowledgeFilePicker(app, agent, receipt);
            } else {
                input_completion_runtime.CompletionRuntime(App).distrustFilePicker(app);
            }
            const committed_at_ms = io_mod.milliTimestamp();
            attempt.commit(
                committed_at_ms,
                render_request.animation_interval_ms,
                result.animation_visible,
            );
            if (comptime @hasDecl(App, "startPromptCredentialPrewarm")) {
                if (snapshot.reasons.contains(.first_frame)) {
                    App.startPromptCredentialPrewarm(app);
                }
            }
            if (comptime @hasDecl(App, "noteFirstFrameForModelCache")) {
                if (snapshot.reasons.contains(.first_frame)) App.noteFirstFrameForModelCache(app);
            }
            if (comptime @hasDecl(App, "noteFirstFrameForMcp")) {
                if (snapshot.reasons.contains(.first_frame)) App.noteFirstFrameForMcp(app);
            }
            noteApprovalOnTerminal(app, result.approval_receipt);
            noteQuestionOnTerminal(app, result.question_stamp);
            if (comptime @hasDecl(App, "notePendingFrameCommitted")) {
                if (result.pending_prompt_presented) {
                    App.notePendingFrameCommitted(app, agent);
                }
            }
            if (comptime @hasField(App, "permission_state") and
                @hasField(App, "permission_engine"))
            {
                app_permission_runtime.Runtime(App).noteFrameCommitted(
                    app,
                    app_permission_runtime.monotonicMillis(),
                    result.yolo_warning_visible,
                );
            }
            if (comptime has_resize_lifecycle) {
                shell_runtime.acknowledgeResizeFrameCommit(&app.shell, resize_commit);
            }
            if (comptime @hasDecl(App, "flushNotifications")) {
                if (snapshot.reasons.contains(.notification)) {
                    app.flushNotifications();
                }
            }
            if (comptime @hasField(@TypeOf(app.shell), "resize_history_row_delta")) {
                if (snapshot.reasons.contains(.resize) and
                    !app.shell.render_requests.hasReason(.resize))
                {
                    app.shell.resize_history_row_delta = null;
                }
            }
            loop_trace.noteFrame();
            debug_trace.logf(
                "frame_schedule",
                "attempt_end outcome=committed reasons={s} reason_count={d} invalidations={d} pending_reason_count={d} animation_phase={d} animation_deadline_ms={d}",
                .{
                    reason_names,
                    snapshot.reasons.count(),
                    snapshot.invalidations.len,
                    render_requests.pendingReasonCount(),
                    render_requests.visibleAnimationPhase(),
                    render_requests.animation_next_deadline_ms,
                },
            );
        }

        /// Records what the terminal now shows of an approval: what a frame
        /// that reached it showed, or nothing after a frame that drew none,
        /// such as the agent list over it, or a write that may have reached
        /// it in part. Only a yes's check reads it
        /// (`approval_readiness.screenCommitSupportsAffirmative`). A frame
        /// stopped for input before it wrote leaves the terminal, and this,
        /// as it was.
        fn noteApprovalOnTerminal(app: *App, receipt: ?interaction_state.ApprovalScreenCommit) void {
            if (comptime !@hasField(App, "approval_screen")) return;
            if (receipt) |shown| {
                app.approval_screen.recordScreenCommit(shown.request_id, shown);
            } else {
                app.approval_screen.invalidateScreenCommit();
            }
        }

        fn noteQuestionOnTerminal(app: *App, stamp: u64) void {
            if (comptime @hasField(App, "question_committed_stamp")) app.question_committed_stamp = stamp;
        }

        fn attemptRequestedFrame(
            app: *App,
            agent: *AppAgent,
            snapshot: render_request.AttemptSnapshot,
        ) !?FrameAttemptResult {
            const result = (if (comptime @hasDecl(App, "renderFrameAttemptForTest"))
                App.renderFrameAttemptForTest(app, snapshot)
            else
                renderFrameAttempt(app, agent, snapshot)) catch |err| {
                if (err == error.InputPending) return null;
                return err;
            };
            return result;
        }

        fn transcriptInputPending(context: *anyopaque) bool {
            const app: *App = @ptrCast(@alignCast(context));
            if (app.terminal_input_runtime.hasPendingTerminalInput()) return true;
            const state = app.terminal.peekInput() catch |err| {
                debug_trace.logf(
                    "frame_schedule",
                    "input_poll_failed err={t}",
                    .{err},
                );
                return true;
            };
            return state.readable or state.closed();
        }

        fn transcriptBuildCheckpoint(app: *App) ?build_checkpoint.BuildCheckpoint {
            if (comptime !@hasField(App, "terminal")) return null;
            if (comptime @hasField(App, "should_exit")) {
                if (app.should_exit) return null;
            }
            if (comptime @hasField(App, "shell")) {
                if (comptime @hasField(@TypeOf(app.shell), "suppress_input_pending_abort")) {
                    if (app.shell.suppress_input_pending_abort) return null;
                }
                const render_requests = activeRenderRequests(app);
                if (!render_requests.permitsInputPendingAbort()) {
                    debug_trace.logf(
                        "frame_schedule",
                        "input_cancellation_suppressed consecutive_aborts={d} bound={d}",
                        .{
                            render_requests.consecutive_input_pending_aborts,
                            render_request.max_consecutive_input_pending_aborts,
                        },
                    );
                    return null;
                }
            }
            return .init(app, transcriptInputPending);
        }

        fn reconcileBeforeFrameRender(app: *App, agent: *AppAgent, queued_rows: usize) !RenderReconciliation {
            if (comptime !@hasField(App, "terminal")) return .{ .inline_render = .{} };

            if (try app_lifecycle.recoverFullTranscriptDriftBeforeRender(
                app.alloc,
                &app.terminal,
                &app.shell,
                &app.metrics,
            )) {
                try requestNormalViewportRecovery(app);
            }

            const question_active = shownQuestion(app, agent) != null;
            if (question_active) {
                if (try app_lifecycle.closeFullTranscriptIfActive(
                    app.alloc,
                    &app.terminal,
                    &app.shell,
                    &app.metrics,
                )) {
                    try requestNormalViewportRecovery(app);
                }
                if (app.terminal.catalogMenuScreenActive()) {
                    try app_lifecycle.leaveCatalogMenuScreen(&app.terminal, &app.shell, &app.metrics);
                    try requestNormalViewportRecovery(app);
                }
            }

            const approval = shownApproval(app, agent);
            if (approval) |projection| {
                const approval_screen_active = try approval_screen.needsScreen(
                    app.alloc,
                    projection.request,
                    app.shell.layout,
                    queued_rows,
                );
                if (app.terminal.catalogMenuScreenActive()) {
                    try app_lifecycle.leaveCatalogMenuScreen(&app.terminal, &app.shell, &app.metrics);
                    if (!approval_screen_active) try requestNormalViewportRecovery(app);
                }
                switch (try app_lifecycle.transitionFullTranscriptForApproval(
                    app.alloc,
                    &app.terminal,
                    &app.shell,
                    &app.metrics,
                    approval_screen_active,
                )) {
                    .inactive, .handed_off => {},
                    .closed => {
                        try requestNormalViewportRecovery(app);
                    },
                }
                if (approval_screen_active) return .file_approval_screen;
            }

            const terminal_transition = app_lifecycle.approvalInlineRestoreTransition(
                &app.terminal,
            );
            switch (terminal_transition) {
                .none => {},
                .restore_normal_screen => {
                    if (!question_active and approval == null and footerMenuTakesFrame(app, agent)) {
                        app.shell.render_requests.request(.footer);
                    }
                    return .{ .inline_render = .{
                        .terminal_transition = terminal_transition,
                    } };
                },
            }

            if (!question_active and approval == null and footerMenuTakesFrame(app, agent)) {
                if (try app_lifecycle.closeFullTranscriptIfActive(
                    app.alloc,
                    &app.terminal,
                    &app.shell,
                    &app.metrics,
                )) {
                    try requestNormalViewportRecovery(app);
                }
            }

            if (app.terminal.catalogMenuScreenActive()) {
                try app_lifecycle.leaveCatalogMenuScreen(&app.terminal, &app.shell, &app.metrics);
                try requestNormalViewportRecovery(app);
            }

            return .{ .inline_render = .{
                .alternate_screen_owns_rendering = app.terminal.alternate_screen_owner != .none,
            } };
        }

        fn renderFrameAttempt(app: *App, agent: *AppAgent, snapshot: render_request.AttemptSnapshot) !FrameAttemptResult {
            var checkpoint_storage = transcriptBuildCheckpoint(app);
            const checkpoint = if (checkpoint_storage) |*value| value else null;
            app.shell.frame_checkpoint = checkpoint;
            defer app.shell.frame_checkpoint = null;
            // Frame-fresh producer fact for the finality floor: the trailing
            // assistant entry stays non-final while the stream is open or
            // the pacer still holds undelivered output, unless process exit
            // is flushing the final transcript rows.
            const exiting = if (comptime @hasField(App, "should_exit")) app.should_exit else false;
            set_transcript_assistant_tail_writable(
                &app.shell,
                !exiting and (agent.stream.active or app.pacer.hasPending()),
            );
            // A terminal reset clears the screen and replays the transcript,
            // so the entries the transcript window kept only because a row of
            // theirs was on screen go before the replay, unless the replay is
            // a resumed transcript's first paint (`transcriptWindowScreenCleared`).
            if (comptime @hasDecl(@TypeOf(app.shell), "transcriptWindowScreenCleared")) {
                if (app.shell.terminal_reset_pending) try app.shell.transcriptWindowScreenCleared(app.alloc);
            }
            const presentation_shell: *transcript_runtime.TranscriptRuntime = &app.shell;
            const render_requests = activeRenderRequests(app);
            var upgrade_status_buf: [64]u8 = undefined;
            var waiting_note_buf: [128]u8 = undefined;
            var pending_summary_buf: [256]u8 = undefined;
            var steering = try buildSteeringProjection(App, app);
            defer steering.deinit(app.alloc);
            const shimmer_pos = if (snapshot.animation_candidate) |candidate|
                candidate.phase
            else
                render_requests.visibleAnimationPhase();
            const main_footer_ctx = footerContext(
                app,
                agent,
                &upgrade_status_buf,
                &waiting_note_buf,
                shimmer_pos,
                &steering,
            );
            const file_picker_receipt = input_completion_runtime.CompletionRuntime(App).filePickerView(app).receipt;
            var footer_ctx = main_footer_ctx;
            const render_reconciliation = switch (try reconcileBeforeFrameRender(app, agent, render_input.steeringBannerRows(footer_ctx, app.shell.layout.cols))) {
                .inline_render => |inline_render| inline_render,
                .file_approval_screen => return renderApprovalScreen(app, agent),
            };
            const presentation_commits_transcript = !render_reconciliation.alternate_screen_owns_rendering;
            const active_committed_layout = if (render_reconciliation.alternate_screen_owns_rendering)
                app.terminal.alternate_frame_layout
            else
                app.shell.committed_frame_layout;
            const pending_prompt_awaiting_frame = presentation_commits_transcript and
                pendingPromptAwaitingPresentation(App, app);
            var pending_card = if (pending_prompt_awaiting_frame)
                try buildPendingCardProjection(App, app, presentation_shell, checkpoint)
            else
                null;
            const pending_submission_card = pending_card != null;
            if (pending_card == null and !pending_prompt_awaiting_frame and presentation_commits_transcript) {
                pending_card = try buildPendingSteeringCardProjection(app.alloc, presentation_shell, steering, checkpoint);
            }
            defer if (pending_card) |*card| card.deinit(app.alloc);

            var attempt_invalidations = snapshot.invalidations;
            if (render_reconciliation.terminal_transition == .restore_normal_screen and
                !presentation_shell.footer_viewport.has_frame and
                presentation_shell.layout.rows > 0)
            {
                const reanchor_top = @min(@max(presentation_shell.owned_top_row, 1), presentation_shell.layout.rows);
                // Best effort: the set is bounded, and if full already carries
                // an invalidation that forces a repaint.
                attempt_invalidations.append(.{
                    .reason = .viewport_reanchor,
                    .top = reanchor_top,
                    .bottom = presentation_shell.layout.rows,
                }) catch {};
            }
            presentation_shell.normalizeFrameInvalidations(&attempt_invalidations);
            var frame_redraw = snapshot.reasons.count() > 0 or !attempt_invalidations.isEmpty();

            const body_rows: usize = if (presentation_shell.fullTranscriptActive())
                presentation_shell.fullTranscriptPageBottom()
            else
                presentation_shell.layout.content_bottom;

            var prepared_transcript: ?transcript_painter.PreparedTranscriptSurfacePaint = null;
            defer if (prepared_transcript) |*prepared| prepared.deinit(app.alloc);
            var owned_transcript_source: ?transcript_runtime.TranscriptPreparationSource = null;
            defer if (owned_transcript_source) |*source| source.deinit(app.alloc);
            var transcript_source: ?*transcript_runtime.TranscriptPreparationSource = null;
            var full_transcript_projection: ?*full_transcript_screen.Projection = null;
            var full_transcript_capability: ?*session_child_store.SessionChildCapability = if (comptime @hasDecl(
                App,
                "fullTranscriptSidecarCapability",
            ))
                app.fullTranscriptSidecarCapability(agent)
            else
                null;
            var transcript_transition: ?transcript_runtime.TranscriptTransition = null;
            defer if (transcript_transition) |*transition| transition.deinit(app.alloc);
            var footer_measurement: ?surface_frame.SurfaceFooterMeasurement = null;
            defer if (footer_measurement) |*measurement| measurement.deinit(app.alloc);
            const extra_input_rows_before_footer_prepare = presentation_shell.extra_input_rows;
            const footer_reserved_base_rows_before_footer_prepare = presentation_shell.footer_reserved_base_rows;
            var restore_footer_prepare_state = true;
            defer {
                if (restore_footer_prepare_state) {
                    presentation_shell.extra_input_rows = extra_input_rows_before_footer_prepare;
                    presentation_shell.footer_reserved_base_rows = footer_reserved_base_rows_before_footer_prepare;
                }
            }
            const visible_approval = shownApproval(app, agent);
            {
                footer_ctx.transcript_depth = presentation_shell.transcriptPresentationDepth();
                const live_session_pending = if (comptime agents.hasAgentField(App, "session_persistence"))
                    agent.session_persistence.pending_live_session_policy != null
                else
                    false;
                footer_ctx.suppress_idle_wait = !presentation_commits_transcript or pending_card != null or live_session_pending or presentation_shell.suppress_idle_wait;
                if (presentation_shell.suppress_idle_wait) footer_ctx.idle_wait = .{};
                if (footer_ctx.idle_wait.active() and !footer_ctx.suppress_idle_wait) {
                    if (presentation_shell.pending_turn_summary) |pending| {
                        footer_ctx.pending_summary = pending.format(&pending_summary_buf);
                    }
                }
                if (presentation_shell.fullTranscriptActive()) {
                    const full_diff_resolver: ?full_transcript_screen.FullDiffResolver =
                        if (comptime @hasDecl(App, "fullTranscriptDiffResolver"))
                            app.fullTranscriptDiffResolver()
                        else
                            null;
                    full_transcript_projection = try presentation_shell.preparedFullTranscriptPageProjectionInterruptible(
                        full_diff_resolver,
                        full_transcript_capability,
                        checkpoint,
                    );
                    if (presentation_shell.preparedFullTranscriptPageCapability()) |capability| {
                        full_transcript_capability = capability;
                    }
                }
                footer_measurement = try surface_frame.measureSurfaceFooter(
                    app.alloc,
                    presentation_shell,
                    visible_approval,
                    footer_ctx,
                );
                if (!presentation_shell.fullTranscriptActive()) {
                    const prepare = loop_trace.span(.prepare);
                    defer prepare.end();
                    const prev_tail_max = presentation_shell.tail_preview_max_rows;
                    defer presentation_shell.tail_preview_max_rows = prev_tail_max;
                    if (footer_measurement) |*measurement| {
                        presentation_shell.tail_preview_max_rows = render_engine.frame_layout.replyAreaCapacity(
                            presentation_shell.layout,
                            measurement.frameLayoutMeasurement(),
                            liveBandFromMeasurement(presentation_shell, measurement),
                        );
                    }
                    owned_transcript_source = try presentation_shell.cachedTranscriptSourceInterruptible(
                        app.alloc,
                        checkpoint,
                    );
                    if (transcript_source == null) {
                        transcript_source = &owned_transcript_source.?;
                    }
                }
            }
            const footer_reservation_changed = if (footer_measurement) |*measurement|
                measurement.changesFooterReservation(presentation_shell)
            else
                false;
            const replay_displaced_footer_history = if (footer_measurement) |*measurement|
                measurement.replaysDisplacedTranscriptHistory(presentation_shell)
            else
                false;

            var footer_frame: surface_frame.SurfaceFooterFrame = undefined;
            var footer_frame_initialized = false;
            defer if (footer_frame_initialized) footer_frame.deinit(app.alloc);
            var solved_layout: ?render_engine.frame_layout.FrameLayout = null;
            var resolved_transcript_target: ?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget = null;
            const frame_owned_top: u16 = if (render_reconciliation.alternate_screen_owns_rendering)
                1
            else
                presentation_shell.owned_top_row;
            var scroll_plan = render_engine.frame_scroll_plan.FrameScrollPlan.none(
                presentation_shell.layout.rows,
                frame_owned_top,
            );
            var planned_scroll_next_start_line: usize = 0;
            {
                const canonical_transcript_preview = if (transcript_source) |source|
                    source.preview
                else
                    render_engine.frame_layout.TranscriptFlowPreview{
                        .natural_visual_rows = @intCast(@min(body_rows, @as(usize, std.math.maxInt(u16)))),
                    };
                const neutral_footer = if (footer_measurement) |*measurement|
                    measurement.frameLayoutMeasurement()
                else
                    footerMeasurementFromRows(footer_frame.paint.footer);
                var frame_activity = if (footer_measurement) |*measurement|
                    liveBandFromMeasurement(presentation_shell, measurement)
                else
                    footer_frame.paint.activity;
                if (pending_card != null) if (frame_activity) |*band| {
                    // The pending tail already includes the transcript cursor's blank row.
                    band.gap_above = render_engine.transcript_blocks.blockGapRowsBetween(
                        .user_turn,
                        .assistant_turn,
                    ) -| 1;
                };
                const pending_tail_reserved_rows: u16 = if (pending_card) |card|
                    pendingTailReservedRows(
                        canonical_transcript_preview,
                        card,
                        pending_submission_card,
                        frame_activity != null,
                    )
                else
                    0;
                const transcript_preview = previewWithPendingCard(
                    canonical_transcript_preview,
                    pending_card,
                    pending_tail_reserved_rows,
                );
                const prompt_turn_reservation = promptTurnReservation(
                    app,
                    presentation_shell,
                    canonical_transcript_preview,
                    pending_card,
                    if (footer_measurement) |*measurement| measurement else null,
                    frame_activity,
                );
                var fixed_point_ctx = FixedPointTranscriptContext(App){
                    .app = app,
                    .presentation_shell = presentation_shell,
                    .prepare_transcript = !presentation_shell.fullTranscriptActive(),
                    .source = transcript_source,
                    .prepared_transcript = &prepared_transcript,
                    .resolved_target = &resolved_transcript_target,
                    .footer_reservation_changed = footer_reservation_changed,
                    .replay_displaced_footer_history = replay_displaced_footer_history,
                    .footer_measurement = if (footer_measurement) |*measurement| measurement else null,
                    .fallback_footer_rows = if (footer_measurement == null)
                        footer_frame.paint.footer
                    else
                        null,
                    .frame_activity = frame_activity,
                    .base_invalidation = if (footer_measurement != null)
                        render_engine.paint_plan.FrameInvalidationSet.empty()
                    else
                        footer_frame.paint.invalidation,
                    .attempt_invalidations = attempt_invalidations,
                    .pending_tail_rows = pending_tail_reserved_rows,
                    .pending_tail_paint_rows = if (pending_card) |card| card.paint_row_count else 0,
                    .pending_submission_card = pending_submission_card,
                    .pending_submission_leading_rows = if (pending_card) |card| card.leading_advance_rows else 0,
                };
                const fixed_point = try presentation_shell.solveFrameWithFooterCloseReset(
                    &app.metrics,
                    FixedPointTranscriptContext(App),
                    &fixed_point_ctx,
                    .{
                        .terminal = presentation_shell.layout,
                        .owned_top = frame_owned_top,
                        .footer = neutral_footer,
                        .transcript = transcript_preview,
                        .activity = frame_activity,
                        .prompt_turn = prompt_turn_reservation,
                        .body_mode = .transcript,
                        .prior = active_committed_layout,
                    },
                    FixedPointTranscriptContext(App).prepareCandidate,
                    FixedPointTranscriptContext(App).resolveCandidate,
                    skillsMenuRefreshPending(app),
                    &prepared_transcript,
                );
                const solved = fixed_point.layout;
                solved_layout = solved;
                scroll_plan = fixed_point.scroll_plan;
                debug_trace.logf(
                    "frame_layout",
                    "layout_id={x} solved_frame_height={d} footer_height={d} footer_top={d} owned_top={d} owned_bottom={d} prompt_turn_transcript_rows={d} prompt_turn_active={s} scroll_rows={d}",
                    .{
                        solved.layout_id,
                        solved.solved_frame_height,
                        solved.footer_area.height(),
                        solved.footer_area.top,
                        solved.owned_top,
                        solved.owned_band.bottom,
                        prompt_turn_reservation.transcript_rows,
                        if (prompt_turn_reservation.active()) "true" else "false",
                        scroll_plan.terminal_scroll_rows,
                    },
                );
                const solved_footer_rows = if (footer_measurement) |*measurement|
                    measurement.frameLayoutRows(presentation_shell.layout.rows, solved.footer_area.top)
                else
                    footer_frame.paint.footer;
                const solved_viewport = if (resolved_transcript_target) |target|
                    target.selection()
                else if (prepared_transcript) |*prepared|
                    prepared.selection
                else if (footer_measurement != null)
                    surface_frame.currentSurfaceFooterTranscriptState(presentation_shell).selection
                else
                    footer_frame.paint.viewport;
                const solved_activity = solved.placeActivity(frame_activity);
                const solved_cursor_visible = if (footer_measurement) |*measurement|
                    measurement.input_visible
                else
                    solved_activity == null;
                const solved_cursor_target = if (resolved_transcript_target) |target|
                    render_engine.paint_plan.FrameCursorTarget{
                        .row = target.cursorRow(),
                        .col = target.cursorCol(),
                        .visible = solved_cursor_visible,
                    }
                else if (prepared_transcript) |*prepared|
                    render_engine.paint_plan.FrameCursorTarget{
                        .row = prepared.cursor.cursor_row,
                        .col = prepared.cursor.cursor_col,
                        .visible = solved_cursor_visible,
                    }
                else if (footer_measurement != null)
                    render_engine.paint_plan.FrameCursorTarget{
                        .row = solved_footer_rows.input_base,
                        .col = 1,
                        .visible = solved_cursor_visible,
                    }
                else
                    footer_frame.paint.cursor_target;
                const solved_plan = solved.toPaintPlan(.{
                    .footer_rows = solved_footer_rows,
                    .viewport = solved_viewport,
                    .activity = solved_activity,
                    .invalidation = if (footer_measurement != null)
                        render_engine.paint_plan.FrameInvalidationSet.empty()
                    else
                        footer_frame.paint.invalidation,
                    .synchronized_update = app.shell.sync_updates_enabled,
                    .cursor_target = solved_cursor_target,
                    .reset_terminal = shouldResetPhysicalTerminal(
                        render_reconciliation.alternate_screen_owns_rendering,
                        app.shell.terminal_reset_pending,
                    ),
                });
                const live_row_shows_wait = !solved_plan.activity_band.isEmpty() and
                    footer_measurement != null and
                    footer_measurement.?.live_row != null and
                    footer_measurement.?.live_row.?.kind == .waiting_on;
                if (live_row_shows_wait) {
                    footer_ctx.background.working_subagents -|= footer_ctx.idle_wait.subagents;
                    footer_ctx.background.monitors -|= footer_ctx.idle_wait.monitors;
                }
                if (footer_measurement) |*measurement| {
                    footer_frame = try surface_frame.prepareMeasuredSurfaceFooterFrameForPlan(
                        app.alloc,
                        presentation_shell,
                        &frame_redraw,
                        visible_approval,
                        footer_ctx,
                        measurement,
                        solved_plan,
                        attempt_invalidations,
                    );
                    footer_frame_initialized = true;
                } else {
                    surface_frame.retargetSurfaceFooterFrame(&footer_frame, solved_plan);
                }
                if (!framePlanBandsEqual(footer_frame.paint, solved_plan)) {
                    debug_trace.logf(
                        "frame_layout",
                        "migration_mismatch old_transcript={d}..{d} old_activity={d}..{d} old_footer={d}..{d} solved_transcript={d}..{d} solved_activity={d}..{d} solved_footer={d}..{d}",
                        .{
                            footer_frame.paint.transcript_band.top,
                            footer_frame.paint.transcript_band.bottom,
                            footer_frame.paint.activity_band.top,
                            footer_frame.paint.activity_band.bottom,
                            footer_frame.paint.footer_band.top,
                            footer_frame.paint.footer_band.bottom,
                            solved_plan.transcript_band.top,
                            solved_plan.transcript_band.bottom,
                            solved_plan.activity_band.top,
                            solved_plan.activity_band.bottom,
                            solved_plan.footer_band.top,
                            solved_plan.footer_band.bottom,
                        },
                    );
                }
                try footer_frame.paint.validate();
                if (prepared_transcript) |*prepared| {
                    try validatePreparedTranscriptFitsPlan(prepared, footer_frame.paint);
                    planned_scroll_next_start_line = if (resolved_transcript_target) |target|
                        target.selection().start_line
                    else
                        prepared.selection.start_line;
                }
                if (full_transcript_projection) |projection| {
                    const area = footer_frame.paint.transcript_band;
                    if (!area.isEmpty()) {
                        const staged = try presentation_shell.prepareFullTranscriptSurfacePaintInterruptible(
                            app.alloc,
                            &app.metrics,
                            projection,
                            full_transcript_capability,
                            .{ .top = area.top, .bottom = area.bottom },
                            checkpoint,
                        );
                        if (staged.owned_source) |source| {
                            owned_transcript_source = source;
                            transcript_source = &owned_transcript_source.?;
                        } else {
                            transcript_source = staged.borrowed_source.?;
                        }
                        prepared_transcript = staged.prepared;
                        footer_frame.paint.viewport = prepared_transcript.?.selection;
                        try validatePreparedTranscriptFitsPlan(&prepared_transcript.?, footer_frame.paint);
                    }
                }
            }
            if (presentation_commits_transcript) {
                if (transcript_source) |source| {
                    if (prepared_transcript) |*prepared| {
                        if (presentation_shell.fullTranscriptActive()) {
                            return error.InvalidFullTranscriptRoute;
                        } else {
                            const target = resolved_transcript_target orelse
                                return error.MissingResolvedTranscriptTarget;
                            transcript_transition = try presentation_shell.sealTranscriptTransition(
                                app.alloc,
                                source,
                                prepared,
                                &footer_frame.paint,
                                target,
                            );
                        }
                    }
                }
            }
            const committed_layout = solved_layout orelse return error.MissingSolvedFrameLayout;
            const commit_diagnostic = presentation_shell.transcriptCommitDiagnostic();
            debug_trace.logf(
                "scroll",
                "frame_builder_scroll terminal_scroll_rows={d} source_state={s} previous_committed_start_line={d} next_start_line={d}",
                .{
                    scroll_plan.terminal_scroll_rows,
                    @tagName(commit_diagnostic.state),
                    commit_diagnostic.stable_start_line orelse 0,
                    planned_scroll_next_start_line,
                },
            );

            var frame_ctx = FramePaintContext(App){
                .app = app,
                .presentation_shell = presentation_shell,
                .body = .transcript,
                .prepared_transcript = if (prepared_transcript) |*prepared| prepared else null,
                .footer_frame = &footer_frame,
                .activity_result = .{ .painted = false },
            };
            const document_append = if (transcript_transition) |*transition|
                transition.document_append
            else
                render_engine.frame_scroll_plan.FrameDocumentAppend{};
            var transcript_body: render_engine.frame_builder.TranscriptBodyDisposition =
                if (transcript_transition) |*transition| switch (transition.body_disposition) {
                    .paint => .paint,
                    .retain_committed => |retained| .{ .retain = retained },
                } else .paint;
            const pending_preview_overlaps_flow = pending_submission_card and if (prepared_transcript) |prepared|
                pending_card.?.overlaps_flow_endpoint(prepared.cursor.cursor_col)
            else
                false;
            // A queued-message card took its separator from the shell's
            // cursor, which a terminal reset puts back at 1,1 while this frame
            // reprints a transcript that can end mid-row, as when a switch
            // shows another agent. It starts below this frame's endpoint
            // instead, so it never paints over the endpoint's row.
            if (!pending_submission_card) if (pending_card) |*card| if (prepared_transcript) |*prepared| {
                card.leading_advance_rows = pendingCardLeadingAdvanceRows(prepared.cursor.cursor_col);
            };
            var pending_paint_ctx = if (pending_preview_overlaps_flow) null else if (pending_card) |card|
                PendingCardPaintContext.init(
                    card,
                    footer_frame.paint.transcript_band,
                    if (prepared_transcript) |*prepared| prepared.cursor.cursor_row else null,
                    !footer_frame.paint.activity_band.isEmpty(),
                )
            else
                null;
            if (pending_paint_ctx) |paint_ctx| switch (transcript_body) {
                .paint => {},
                .retain => |retained_source| {
                    const first_changed_row = paint_ctx.row;
                    if (first_changed_row <= retained_source.source_area.top) {
                        transcript_body = .paint;
                    } else if (first_changed_row <= retained_source.source_area.bottom) {
                        var narrowed = retained_source;
                        narrowed.source_area.bottom = first_changed_row - 1;
                        narrowed.occupied_last_row = @min(
                            narrowed.occupied_last_row,
                            narrowed.source_area.bottom,
                        );
                        transcript_body = .{ .retain = narrowed };
                    }
                },
            };
            if (pending_paint_ctx) |paint_ctx| {
                debug_trace.logf(
                    "frame_plan",
                    "pending_prompt_tail start={d} paint_rows={d} layout_rows={d} bytes={d} transcript={d}..{d} body={s}",
                    .{
                        paint_ctx.row,
                        paint_ctx.max_rows,
                        pending_card.?.row_count,
                        paint_ctx.bytes.len,
                        footer_frame.paint.transcript_band.top,
                        footer_frame.paint.transcript_band.bottom,
                        @tagName(transcript_body),
                    },
                );
            }
            const observation_rows = if (transcript_transition) |*transition|
                switch (transition.body_disposition) {
                    .paint => transition.row_provenance,
                    .retain_committed => presentation_shell.committedRowProvenance(),
                }
            else
                presentation_shell.committedRowProvenance();
            const frame_diff_trace = debug_trace.isScopeEnabled("frame_diff");
            var counters: render_engine.frame_builder.TraceCounters = .{};
            try build_checkpoint.poll(checkpoint);
            const paste_events_enabled = if (comptime @hasField(App, "terminal_input_runtime"))
                app.terminal_input_runtime.pasteEventsActiveOnTerminal()
            else
                true;
            const paste_events_transition = if (comptime @hasField(App, "terminal_input_runtime"))
                app.terminal_input_runtime.pendingPasteEventsTransition(io_mod.getenv("TMUX"))
            else
                .none;
            const screen_theme = if (comptime @hasField(App, "theme_preview"))
                (if (render_reconciliation.alternate_screen_owns_rendering) null else app_theme_preview_runtime.Runtime(App).screenTheme(app))
            else
                null;
            var frame_shell = SurfaceFrameShell.init(
                &app.shell,
                presentation_shell,
                active_committed_layout,
                paste_events_enabled,
            );
            const keep_terminal_background = keepsTerminalBackground(app);
            if (comptime @hasDecl(App, "maybeProbeNativeClearBeforeFrame")) {
                app.maybeProbeNativeClearBeforeFrame(
                    render_reconciliation.alternate_screen_owns_rendering,
                    footer_frame.paint.reset_terminal,
                    footer_ctx.stream.active,
                );
            }
            const result = try render_engine.frame_builder.buildAndFlushFrame(
                app.alloc,
                &frame_shell,
                &app.metrics,
                .{
                    .plan = footer_frame.paint,
                    .committed_layout = active_committed_layout,
                    .body = frame_ctx.body,
                    .transcript_body = transcript_body,
                    .scroll_plan = scroll_plan,
                    .document_append = document_append,
                    .terminal_transition = render_reconciliation.terminal_transition,
                    .paste_events_transition = paste_events_transition,
                    .proven_clear_floor = if (transcript_transition) |*transition| transition.clear_floor else 0,
                    .body_painter = .{ .ctx = &frame_ctx, .paint = FramePaintContext(App).paintBody },
                    .transcript_tail_painter = if (pending_paint_ctx) |*paint_ctx| .{
                        .ctx = paint_ctx,
                        .paint = PendingCardPaintContext.paint,
                    } else null,
                    .footer_painter = .{ .ctx = &frame_ctx, .paint = FramePaintContext(App).paintFooter },
                    .activity_painter = .{ .ctx = &frame_ctx, .paint = FramePaintContext(App).paintActivity },
                    .screen_theme = screen_theme,
                    .keep_terminal_background = keep_terminal_background,
                    .trace_counters = if (frame_diff_trace) &counters else null,
                    // Only a frame that writes history into scrollback is
                    // long enough to stop for a key before its write.
                    .checkpoint = if (document_append.bytes.len > 0) checkpoint else null,
                    .observation = .{
                        .observer = &presentation_shell.ui_observer,
                        .row_provenance = observation_rows,
                        .activity = if (footer_frame.live_row) |row| .{ .turn_thinking = .{ .label = footer_frame.label(), .tone = row.tone } } else .none,
                        .stream_active = footer_ctx.stream.active,
                        .completed_assistant_presentation_tail = footer_ctx.completed_assistant_presentation_tail,
                    },
                },
            );
            const scroll_commit = result.scrollCommit(scroll_plan);
            if (comptime @hasField(App, "theme_preview")) {
                if (screen_theme != null and scroll_commit.physical_terminal_scroll_rows > 0) {
                    app_theme_preview_runtime.Runtime(App).noteScrolledIntoHistory(app);
                }
            }
            if (frame_diff_trace) {
                debug_trace.logf(
                    "frame_diff",
                    "attempt_result transcript_body={s} body_paints={d} retained_changed_cells={d} document_append_bytes={d} planned_scroll_rows={d} committed_scroll_rows={d} accepted_scroll_rows={d} unplanned_scroll_rows={d} changed_cells={d} shadow_state={s}",
                    .{
                        @tagName(transcript_body),
                        counters.body_paints,
                        counters.retained_transcript_changed_cells,
                        document_append.bytes.len,
                        scroll_commit.planned_terminal_scroll_rows,
                        scroll_commit.physical_terminal_scroll_rows,
                        scroll_commit.accepted_terminal_scroll_rows,
                        scroll_commit.unplanned_terminal_scroll_rows,
                        result.changed_cells,
                        @tagName(result.state()),
                    },
                );
            }

            if (presentation_commits_transcript) {
                const transition_ptr: ?*transcript_runtime.TranscriptTransition =
                    if (transcript_transition) |*transition| transition else null;
                presentation_shell.consumeFrameScrollCommit(
                    app.alloc,
                    scroll_plan,
                    result,
                    transition_ptr,
                );
            }
            if (result.is_committed() and render_reconciliation.alternate_screen_owns_rendering) {
                app.terminal.alternate_frame_layout =
                    render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(committed_layout);
                // The full transcript commits here, not in `commitSurfaceFooterFrame`.
                if (footer_measurement) |*measurement| surface_frame.noteShownSurface(presentation_shell, measurement.shown_surface);
                if (comptime @hasField(App, "terminal_input_runtime")) {
                    if (comptime @hasField(@TypeOf(app.terminal_input_runtime), "native_clear_probe")) {
                        app.terminal_input_runtime.native_clear_probe.noteFrameCommitted(io_mod.milliTimestamp());
                    }
                }
            }
            if (result.is_committed()) {
                if (comptime @hasField(App, "terminal_input_runtime")) {
                    app.terminal_input_runtime.commitPasteEventsTransition(paste_events_transition);
                }
                switch (render_reconciliation.terminal_transition) {
                    .none => {},
                    .restore_normal_screen => app_lifecycle.commitApprovalInlineRestore(
                        &app.terminal,
                        &app.shell,
                    ),
                }
            } else if ((paste_events_transition == .disable or paste_events_transition == .fence_only) and result.bytes_written > 0) {
                if (comptime @hasField(App, "terminal_input_runtime")) {
                    app.terminal_input_runtime.terminal_theme_monitor.noteDa1WriteUncertain();
                }
            }
            if (result.is_committed() and presentation_commits_transcript) {
                restore_footer_prepare_state = false;
                presentation_shell.has_committed_frame = true;
                if (comptime @hasField(App, "terminal_input_runtime")) {
                    if (comptime @hasField(@TypeOf(app.terminal_input_runtime), "native_clear_probe")) {
                        app.terminal_input_runtime.native_clear_probe.noteFrameCommitted(io_mod.milliTimestamp());
                    }
                }
                app_session_runtime.Runtime(App).notePaintedSaveFailure(app, agent);
                // The transcript this frame committed, the screen agent's, holds every notice written to it before.
                if (comptime @hasField(App, "owed_notices")) app.owed_notices.painted(agents.screenAgentOf(app).screen_id);
                presentation_shell.terminal_reset_pending = false;
                if (footer_frame.paint.reset_terminal) {
                    app.shell.terminal_reset_pending = false;
                    // A paint keeps the terminal's status records; only a full reset (RIS) removes them.
                    if (app.shell.history_reset_uses_ris) {
                        if (comptime @hasDecl(App, "noteStatusRecordsReset")) app.noteStatusRecordsReset();
                    }
                }
                if (transcript_transition == null) {
                    presentation_shell.committed_frame_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(committed_layout);
                    presentation_shell.invalidateTranscriptAnchor("empty_transcript_commit");
                }
                surface_frame.commitSurfaceFooterFrame(
                    app.alloc,
                    presentation_shell,
                    &footer_frame,
                    if (footer_measurement) |*measurement| measurement else null,
                );
                presentation_shell.recordCommittedPrimaryCleanupOffset();
                presentation_shell.shimmer_active = frame_ctx.activity_result.painted;
                presentation_shell.live_row_beat_clock = if (frame_ctx.activity_result.painted and footer_frame.live_row != null and footer_frame.live_row.?.kind == .waiting_on)
                    footer_frame.live_row.?.beat_clock
                else
                    null;
                presentation_shell.loading_marker_active = footer_frame.composed.loading_marker_visible;
                if (scroll_plan.remaining_inline_advance_rows > 0) {
                    presentation_shell.markTranscriptDirty();
                } else if (!render_requests.hasReason(.transcript)) {
                    presentation_shell.transcript_band_dirty = false;
                }
                if (!render_requests.hasReason(.external_damage)) {
                    presentation_shell.footer_viewport.clearExternalInvalidation();
                }
            }
            return .{
                .shadow_state = result.state(),
                // A waiting row changes only on its beat, which the event loop wakes for (`requestWaitRowDue`).
                .animation_visible = (frame_ctx.activity_result.painted and if (footer_frame.live_row) |row| row.kind != .wait_setup and row.kind != .waiting_on else true) or
                    footer_frame.composed.loading_marker_visible,
                .yolo_warning_visible = !render_reconciliation.alternate_screen_owns_rendering and
                    footer_frame.composed.danger_status_visible,
                // Any committed inline frame permits adoption while a prompt
                // awaits presentation, even when its preview cannot be painted
                // (mid-line endpoint, short or empty transcript band, or width
                // under 3 columns where the card rail and text do not fit).
                // Adoption stores the canonical turn and wider frames render it.
                .pending_prompt_presented = pending_prompt_awaiting_frame,
                .approval_receipt = if (result.is_committed())
                    inlineApprovalReceipt(
                        visible_approval,
                        app.shell.layout,
                        presentation_commits_transcript and !presentation_shell.fullTranscriptActive(),
                        footer_frame.paint.footer_band,
                        if (footer_measurement) |*measurement| measurement.frameLayoutMeasurement().natural_rows else null,
                    )
                else
                    null,
                .question_stamp = if (result.is_committed() and
                    presentation_commits_transcript and !presentation_shell.fullTranscriptActive() and
                    !render_reconciliation.alternate_screen_owns_rendering and
                    footer_ctx.question != null)
                    (if (comptime @hasField(@TypeOf(agent.question_prompt), "stamp")) agent.question_prompt.stamp else 0)
                else
                    0,
                .file_picker_receipt = if (result.is_committed() and presentation_commits_transcript and
                    footer_measurement != null and footer_measurement.?.show_picker and
                    footer_measurement.?.picker_kind == .file and footer_measurement.?.picker_rows > 0)
                    paintedFilePickerReceipt(file_picker_receipt, footer_measurement.?.picker_rows, footer_ctx.file_completion_status != null)
                else
                    null,
            };
        }

        fn omittedPendingApprovalEntryId(
            shell: *const transcript_runtime.TranscriptRuntime,
            alloc: std.mem.Allocator,
            request: permission_request.PermissionRequest,
        ) ?u32 {
            if (request.origin != .active_session) return null;
            const file_request = request.file orelse return null;
            const tool_name: []const u8 = switch (file_request.kind) {
                .write => "write_file",
                .edit => "edit_file",
            };
            return shell.pendingFileToolEntryId(alloc, tool_name, file_request.preview.path);
        }

        fn renderApprovalScreen(app: *App, agent: *AppAgent) !FrameAttemptResult {
            const approval = agent.approval_prompt.projection() orelse return error.MissingApprovalRequest;
            const request = approval.request;
            if (approvalScreenFailureForced(io_mod.getenv(approval_screen_fail_env))) {
                return failApprovalScreen(app, agent, request.id, error.ForcedApprovalScreenFailure);
            }
            const clear_display = approvalScreenNeedsClear(
                app.terminal.fileApprovalScreenActive(),
                request,
                app.shell.layout,
                app.approval_screen.screen_commit,
            );
            app_lifecycle.enterApprovalScreen(
                &app.terminal,
                &app.shell,
                &app.metrics,
            ) catch |err| return failApprovalScreen(app, agent, request.id, err);
            if (app.shell.shadow_vt) |grid| {
                if (grid.cols != app.shell.layout.cols or
                    grid.rows != app.shell.layout.rows)
                {
                    grid.resize(
                        app.shell.layout.cols,
                        app.shell.layout.rows,
                    ) catch |err| return failApprovalScreen(app, agent, request.id, err);
                }
            }

            var transcript_source: ?transcript_runtime.TranscriptPreparationSource = null;
            defer if (transcript_source) |*source| source.deinit(app.alloc);
            const transcript_document: approval_screen.TranscriptDocument = switch (approval_screen.transcriptDocumentPlan(
                approval,
                &app.approval_screen,
                app.shell.notebook.entries.items,
                app.shell.layout,
            ) catch |err| return failApprovalScreen(app, agent, request.id, err)) {
                .none => .none,
                .progressive => |present| .{ .progressive = present },
                .projected => blk: {
                    const omitted_entry_id = omittedPendingApprovalEntryId(&app.shell, app.alloc, approval.request);
                    transcript_source = (if (omitted_entry_id) |entry_id|
                        app.shell.cachedTranscriptSourceOmittingEntry(app.alloc, entry_id)
                    else
                        app.shell.cachedTranscriptSource(app.alloc)) catch |err|
                        return failApprovalScreen(app, agent, request.id, err);
                    break :blk .{ .projected = transcript_source.?.bytes };
                },
            };

            var screen = approval_screen.paint(
                app.alloc,
                approval,
                &app.approval_screen,
                transcript_document,
                app.shell.layout,
                clear_display,
            ) catch |err| return failApprovalScreen(app, agent, request.id, err);
            defer screen.deinit(app.alloc);

            app_lifecycle.setApprovalScreenMouseTracking(
                &app.terminal,
                &app.shell,
                &app.metrics,
                request.file != null or screen.document_scrollable,
            ) catch |err| return failApprovalScreen(app, agent, request.id, err);

            const paste_events_transition = if (comptime @hasField(App, "terminal_input_runtime"))
                app.terminal_input_runtime.pendingPasteEventsTransition(io_mod.getenv("TMUX"))
            else
                .none;
            const orphan_hint = if (orphanDiscardHintShown(app))
                app.terminal_input_runtime.orphanDiscardHintText()
            else
                "";

            var wrapped_bytes: std.ArrayList(u8) = .empty;
            defer wrapped_bytes.deinit(app.alloc);
            const ui_terminal = @import("../../ui/terminal/terminal.zig");
            const fence_prefix_len: usize = switch (paste_events_transition) {
                .disable => ui_terminal.paste_events_disable_with_fence_sequence.len,
                .fence_only => ui_terminal.theme_response_fence_query.len,
                .none, .enable => 0,
            };
            const attaches_fence = fence_prefix_len > 0;
            const screen_bytes: []const u8 = if (attaches_fence or
                (orphan_hint.len > 0 and app.shell.layout.rows > 0))
            blk: {
                if (paste_events_transition == .disable) {
                    wrapped_bytes.appendSlice(app.alloc, ui_terminal.paste_events_disable_with_fence_sequence) catch |err|
                        return failApprovalScreen(app, agent, request.id, err);
                } else if (paste_events_transition == .fence_only) {
                    wrapped_bytes.appendSlice(app.alloc, ui_terminal.theme_response_fence_query) catch |err|
                        return failApprovalScreen(app, agent, request.id, err);
                }
                wrapped_bytes.appendSlice(app.alloc, screen.bytes) catch |err|
                    return failApprovalScreen(app, agent, request.id, err);
                if (orphan_hint.len > 0 and app.shell.layout.rows > 0) {
                    var row_buf: [256]u8 = undefined;
                    const suffix = std.mem.print(
                        &row_buf,
                        "\x1b[{d};1H{s}  {s}{s}\x1b[K",
                        .{ app.shell.layout.rows, ui_render.dim_style, orphan_hint, ui_render.reset_style },
                    ) catch "";
                    wrapped_bytes.appendSlice(app.alloc, suffix) catch |err|
                        return failApprovalScreen(app, agent, request.id, err);
                }
                break :blk wrapped_bytes.items;
            } else screen.bytes;

            // The paint is a frame: a busy terminal that takes only part of
            // it is owed its cleanup, and the rows it did not take go out
            // once it takes bytes again (`writeScreenFrame`), so a screen
            // larger than one write still reaches it whole. The request
            // stays open: a busy terminal never decides it (RULES D9).
            const painted = app.shell.writeScreenFrame(app.alloc, &app.metrics, screen_bytes) catch |err| {
                if (attaches_fence) {
                    if (comptime @hasField(App, "terminal_input_runtime")) {
                        app.terminal_input_runtime.terminal_theme_monitor.noteDa1WriteUncertain();
                    }
                }
                return failApprovalScreen(app, agent, request.id, err);
            };
            if (painted == .cut) {
                // Wire-accurate DA1 accounting on WouldBlock (`RULES.md` S1):
                // - If the entire fence prefix crossed the PTY before the cut
                //   (`last_screen_write_accepted_bytes >= fence_prefix_len`),
                //   commit it now so the ledger stays exact and later resumed
                //   or resized paints do not send a duplicate DA1.
                // - If fewer than `fence_prefix_len` bytes crossed (including
                //   0 bytes on a full PTY, or a split before the final `'c'`),
                //   no DA1 reached the terminal: keep the transition pending so
                //   the next complete paint re-sends it cleanly.
                if (attaches_fence and app.shell.last_screen_write_accepted_bytes >= fence_prefix_len) {
                    if (comptime @hasField(App, "terminal_input_runtime")) {
                        app.terminal_input_runtime.commitPasteEventsTransition(paste_events_transition);
                    }
                }
                return .{
                    .shadow_state = .terminal_partial_write,
                    .animation_visible = false,
                };
            }
            if (comptime @hasField(App, "terminal_input_runtime")) {
                app.terminal_input_runtime.commitPasteEventsTransition(paste_events_transition);
            }
            app_lifecycle.feedLifecycleShadow(&app.shell, screen_bytes);
            surface_frame.noteShownSurface(&app.shell, surface_frame.approvalSurface(request));

            app.shell.ui_observer.observeAlternateScreen(app.alloc, .{
                .request_id = request.id,
                .rows = app.shell.layout.rows,
                .cols = app.shell.layout.cols,
                .file_identity_visible = screen.file_identity_visible,
                .all_decision_controls_visible = screen.all_decision_controls_visible,
                .changed_or_notice_visible = screen.changed_or_notice_visible,
                .document_scrollable = screen.document_scrollable,
            });
            if (screen.needs_full_file_projection) {
                app.shell.render_requests.request(.modal);
            }
            return .{
                .shadow_state = .committed,
                .animation_visible = false,
                .approval_receipt = .{
                    .request_id = request.id,
                    .rows = app.shell.layout.rows,
                    .cols = app.shell.layout.cols,
                    .identity_visible = screen.file_identity_visible or screen.command_identity_visible,
                    .all_decision_controls_visible = screen.all_decision_controls_visible,
                    .changed_or_notice_visible = screen.changed_or_notice_visible,
                    .document_scrollable = screen.document_scrollable,
                    .choice_index = approval.choice_index,
                    .choice_labels_whole = screen.choice_labels_whole,
                },
            };
        }

        fn failApprovalScreen(
            app: *App,
            agent: *AppAgent,
            request_id: u64,
            err: anyerror,
        ) !FrameAttemptResult {
            debug_trace.logf(
                "permission",
                "approval_screen_failed request_id={d} err={t}",
                .{ request_id, err },
            );
            _ = app_lifecycle.leaveApprovalScreen(
                &app.terminal,
                &app.shell,
                &app.metrics,
            ) catch |leave_err| {
                debug_trace.logf(
                    "permission",
                    "approval_screen_leave_failed reason=screen_failure err={t}",
                    .{leave_err},
                );
            };
            // The screen can show a request a subagent lent it, and that
            // request waits on the subagent's worker, so the deny goes to the
            // worker that owns it (RULES A4, `tests/tla/subagent/TuiParentApproval.tla`
            // NoAnswerToNonOwner).
            const worker = if (comptime @hasDecl(App, "approvalWorker"))
                app.approvalWorker(agent)
            else
                &agent.worker;
            const reason: ?[]u8 = app.alloc.dupe(u8, subagent_execution.unshown_approval_feedback) catch blk: {
                // The deny still lands without its reason, so a copy that
                // fails here is traced instead of ending the frame.
                debug_trace.logf(
                    "permission",
                    "approval_screen_deny_reason_lost request_id={d}",
                    .{request_id},
                );
                break :blk null;
            };
            const result = worker.submitPermissionResponse(
                request_id,
                permission_request.OwnedPermissionResponse.init(app.alloc, .deny, reason),
            );
            debug_trace.logf(
                "permission",
                "approval_screen_denied result={s} request_id={d}",
                .{ @tagName(result), request_id },
            );
            switch (result) {
                .accepted => {
                    agent.approval_prompt.clearWithReason(app.alloc, "screen_failure");
                    app.approval_screen.clear();
                    // The answered request's registry binding goes with it, as
                    // the key path's does (RULES A4), so main's later answer reads
                    // that it no longer waits instead of answering a binding
                    // whose worker is gone (`tests/tla/subagent/TuiParentApproval.tla`
                    // AnswerOnce).
                    if (comptime @hasDecl(App, "withdrawAnsweredApproval")) {
                        app.withdrawAnsweredApproval(agent, request_id);
                    }
                    // An accepted answer clears the prompt, so no frame retries
                    // this screen and the notice shows once.
                    if (comptime @hasDecl(App, "writeDomainNotice")) {
                        app.writeDomainNotice(.{
                            .topic = "permissions",
                            .tone = .warning,
                            .body = approval_screen_failure_notice,
                        }, true) catch |notice_err| {
                            debug_trace.logf(
                                "permission",
                                "approval_screen_failure_notice_failed request_id={d} err={t}",
                                .{ request_id, notice_err },
                            );
                        };
                    }
                },
                .stale, .no_pending => {},
            }
            app.shell.render_requests.request(.modal);
            return .{
                .shadow_state = .committed,
                .animation_visible = false,
            };
        }

        noinline fn requestNormalViewportRecovery(app: *App) !void {
            if (comptime @hasField(App, "terminal")) {
                if (app.terminal.alternate_screen_owner != .none) return;
                try shell_runtime.requestRedraw(&app.shell, &app.metrics, .replay_viewport);
            }
        }

        fn skillsMenuActive(app: *const App) bool {
            if (comptime @hasField(App, "skills")) return app.skills.menuVisible(app.input_runtime.edit_state.input.items);
            return false;
        }

        /// `/skills` and `/skills <name>` open the skills menu when the catalog
        /// refresh they queued lands, so the frame before that shows the plain composer.
        fn skillsMenuRefreshPending(app: *const App) bool {
            if (comptime !@hasField(App, "skills")) return false;
            const pending = app.skills.pending_refresh_action orelse return false;
            return switch (pending.action) {
                .list, .show => true,
                .notice, .startup_notice => false,
            };
        }

        fn agentsMenuActive(app: *const App) bool {
            if (comptime !@hasField(App, "instances")) return false;
            return app.instances.agents_menu.open;
        }

        // The open agent list takes the footer from the shown agent's
        // approval or question, so the list stays visible while it previews
        // an agent that is waiting. The prompt itself is untouched and returns
        // when the list closes.
        fn shownApproval(app: *const App, agent: *AppAgent) ?approval_prompt.Projection {
            if (agentsMenuActive(app)) return null;
            return agent.approval_prompt.projection();
        }

        fn shownQuestion(app: *const App, agent: *AppAgent) ?question_prompt.Projection {
            if (agentsMenuActive(app)) return null;
            if (comptime @hasField(App, "terminal") and @hasField(@FieldType(App, "terminal"), "alternate_screen_owner")) {
                if (agent.question_prompt.isWait() and app.terminal.alternate_screen_owner != .none) return null;
            }
            return agent.question_prompt.projection();
        }

        fn forkMenuActive(_: *const App, agent: *const AppAgent) bool {
            if (comptime agents.hasAgentField(App, "session_persistence")) return agent.session_persistence.fork_menu.active();
            return false;
        }

        /// Whether the footer shows a menu that a frame redraws after an
        /// approval's screen and that closes the full transcript: any menu
        /// that holds the composer, a `$` skill list on screen, or the fork
        /// menu.
        pub fn footerMenuTakesFrame(app: *const App, agent: *const AppAgent) bool {
            if (composer_menu.Menus(App).active(app, agent) != null) return true;
            return skillsMenuActive(app) or forkMenuActive(app, agent);
        }

        /// Whether a menu, panel, or picker is open, so an auto-restart waits:
        /// any menu that holds the composer, the panels a typed command
        /// opens, a `$` skill list on screen, the fork menu, or the sign-in
        /// picker.
        pub fn anyMenuOrPickerActive(app: *const App, agent: *const AppAgent) bool {
            if (composer_menu.Menus(App).active(app, agent) != null) return true;
            if (panelActive(app) or skillsMenuActive(app) or forkMenuActive(app, agent)) return true;
            if (comptime @hasField(App, "auth")) {
                if (comptime @hasDecl(@FieldType(App, "auth"), "pickerView")) {
                    if (app.auth.pickerView().active) return true;
                }
            }
            return false;
        }

        fn panelActive(app: *const App) bool {
            if (comptime !@hasField(App, "input_runtime")) return false;
            const input = &app.input_runtime;
            const Input = @TypeOf(app.input_runtime);
            if (comptime @hasField(Input, "statusline_menu")) {
                if (input.statusline_menu.active) return true;
            }
            if (comptime @hasField(Input, "info_panel")) {
                if (input.info_panel.active) return true;
            }
            if (comptime @hasField(Input, "workspace_menu")) {
                if (input.workspace_menu.active) return true;
            }
            return false;
        }

        fn activeRenderRequests(app: *App) *render_request.RenderRequestState {
            return &app.shell.render_requests;
        }

        pub fn requestActiveSurfaceFrame(
            app: *App,
            reason: render_request.Reason,
        ) void {
            activeRenderRequests(app).request(reason);
        }

        /// Handles one byte of terminal input and notes it, so the frame
        /// that shows it does no catch-up work (`input_awaits_frame`).
        fn loopHandleInputByte(ctx: *anyopaque, byte: u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            activeRenderRequests(app).noteInputRead();
            return App.loopHandleByte(ctx, byte);
        }

        /// Handles a raw terminal read chunk once per read so OSC 5522 payloads
        /// do not repeat admission, clock, and abandoned-control-string checks
        /// on every wire byte.
        fn loopHandleInputBytes(ctx: *anyopaque, bytes: []const u8, should_exit: *const bool) !usize {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (bytes.len > 0) activeRenderRequests(app).noteInputRead();
            return App.loopHandleBytes(ctx, bytes, should_exit);
        }

        pub fn eventLoopCallbacks(app: *App) event_loop.EventLoopCallbacks {
            return .{
                .ctx = @ptrCast(app),
                .collect_facts = App.loopCollectFacts,
                .next_collected_byte = App.loopNextCollectedByte,
                .handle_byte = loopHandleInputByte,
                .handle_bytes = loopHandleInputBytes,
                .settle_delivery_epoch = App.loopSettleInputDeliveryEpoch,
                .commit_frame = App.loopCommitFrame,
                .poll_timeout_ms = if (comptime @hasDecl(App, "loopPollTimeoutMs")) App.loopPollTimeoutMs else null,
                .owed_output_handle = if (comptime @hasDecl(App, "loopOwedOutputHandle")) App.loopOwedOutputHandle else null,
                .collected_delivery_ended = if (comptime @hasDecl(App, "loopCollectedDeliveryEnded")) App.loopCollectedDeliveryEnded else null,
                .close_signal_pending = if (comptime @hasDecl(App, "loopCloseSignalPending")) App.loopCloseSignalPending else null,
            };
        }
    };
}

fn renderReasonNames(
    reasons: render_request.ReasonSet,
    buf: *[128]u8,
) []const u8 {
    var len: usize = 0;
    for (std.meta.tags(render_request.Reason)) |reason| {
        if (!reasons.contains(reason)) continue;
        if (len > 0) {
            if (len == buf.len) break;
            buf[len] = ',';
            len += 1;
        }
        const name = @tagName(reason);
        const copy_len = @min(name.len, buf.len - len);
        @memcpy(buf[len..][0..copy_len], name[0..copy_len]);
        len += copy_len;
        if (copy_len < name.len) break;
    }
    if (len == 0) return "none";
    return buf[0..len];
}

fn FixedPointTranscriptContext(comptime App: type) type {
    return struct {
        app: *App,
        presentation_shell: *transcript_runtime.TranscriptRuntime,
        prepare_transcript: bool,
        source: ?*const transcript_runtime.TranscriptPreparationSource,
        prepared_transcript: *?transcript_painter.PreparedTranscriptSurfacePaint,
        resolved_target: *?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget,
        footer_reservation_changed: bool,
        replay_displaced_footer_history: bool,
        footer_measurement: ?*const surface_frame.SurfaceFooterMeasurement,
        fallback_footer_rows: ?render_engine.footer_layout.FooterRows,
        frame_activity: ?render_engine.paint_plan.LiveBand,
        base_invalidation: render_engine.paint_plan.FrameInvalidationSet,
        attempt_invalidations: render_engine.paint_plan.FrameInvalidationSet,
        pending_tail_rows: u16 = 0,
        pending_tail_paint_rows: u16 = 0,
        pending_submission_card: bool = false,
        pending_submission_leading_rows: u16 = 0,
        scroll_facts: ?transcript_runtime.TranscriptScrollFacts = null,

        fn prepareCandidate(
            self: *@This(),
            candidate: render_engine.frame_layout.FrameLayout,
        ) !render_engine.frame_fixed_point.CandidatePreparation {
            if (self.prepared_transcript.*) |*prepared| {
                prepared.deinit(self.app.alloc);
                self.prepared_transcript.* = null;
            }
            self.resolved_target.* = null;
            self.scroll_facts = null;
            if (!self.prepare_transcript or candidate.transcript_area.isEmpty()) return .{
                .inline_advance_rows = 0,
                .occupied_transcript_rows = candidate.transcript_area.height(),
            };
            const source = self.source orelse return error.MissingTranscriptPreparationSource;
            const canonical_area = transcriptAreaBeforePendingTail(
                candidate.transcript_area,
                self.pending_tail_rows,
            );

            const prepare = loop_trace.span(.prepare);
            self.prepared_transcript.* = try self.presentation_shell.prepareTranscriptSurfacePaintFromSourceForFrame(
                self.app.alloc,
                &self.app.metrics,
                source,
                canonical_area,
                self.footer_reservation_changed,
            );
            const prepared = &self.prepared_transcript.*.?;
            const scroll_facts = try self.presentation_shell.prepareTranscriptScrollFactsForFrame(
                self.app.alloc,
                prepared,
                self.footer_reservation_changed,
                self.replay_displaced_footer_history,
            );
            prepare.end();
            self.scroll_facts = scroll_facts;
            const occupied_rows = occupiedTranscriptRowsWithPendingTail(
                canonical_area.top,
                prepared.selection.last_visible_row,
                prepared.cursor.cursor_row,
                prepared.cursor.cursor_col,
                self.pending_tail_rows,
                self.pending_tail_paint_rows,
                self.pending_submission_card,
                self.pending_submission_leading_rows,
                self.frame_activity != null,
            );
            return .{
                .inline_advance_rows = scroll_facts.planned_rows,
                .occupied_transcript_rows = @min(
                    occupied_rows,
                    candidate.transcript_area.height(),
                ),
            };
        }

        fn resolveCandidate(
            self: *@This(),
            candidate: render_engine.frame_layout.FrameLayout,
            scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        ) !render_engine.frame_fixed_point.CandidateResolution {
            const candidate_rows = candidate.transcript_area.height();
            if (!self.prepare_transcript or candidate.transcript_area.isEmpty()) {
                return .{ .occupied_transcript_rows = candidate_rows };
            }
            const source = self.source orelse return error.MissingTranscriptPreparationSource;
            const prepared = if (self.prepared_transcript.*) |*value| value else return error.MissingTranscriptPaint;
            const scroll_facts = self.scroll_facts orelse return error.MissingTranscriptScrollFacts;
            const footer_rows = if (self.footer_measurement) |measurement|
                measurement.frameLayoutRows(
                    self.presentation_shell.layout.rows,
                    candidate.footer_area.top,
                )
            else
                self.fallback_footer_rows orelse return error.MissingFooterRows;
            var candidate_plan = candidate.toPaintPlan(.{
                .footer_rows = footer_rows,
                .viewport = prepared.selection,
                .activity = self.frame_activity,
                .invalidation = self.base_invalidation,
                .cursor_target = .{
                    .row = prepared.cursor.cursor_row,
                    .col = prepared.cursor.cursor_col,
                    .visible = true,
                },
            });
            candidate_plan.invalidation = try surface_invalidation.resolveCandidateFrameInvalidations(
                self.presentation_shell,
                candidate_plan,
                if (self.footer_measurement) |measurement|
                    measurement.frameInvalidationUpdate()
                else
                    null,
                self.attempt_invalidations,
            );
            const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
                self.presentation_shell.committed_frame_layout.transcript_area,
                candidate_plan.invalidation,
            );
            const target = try self.presentation_shell.resolveTranscriptTransitionTargetForFrameInArea(
                self.app.alloc,
                source,
                prepared,
                render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(candidate),
                transcriptAreaBeforePendingTail(
                    candidate.transcript_area,
                    self.pending_tail_rows,
                ),
                scroll_plan,
                scroll_facts,
                destructive_invalidation,
            );
            self.resolved_target.* = target;
            const occupied_rows = occupiedTranscriptRowsWithPendingTail(
                target.target_layout.transcript_area.top,
                target.target.selection.last_visible_row,
                target.target.cursor_row,
                target.target.cursor_col,
                self.pending_tail_rows,
                self.pending_tail_paint_rows,
                self.pending_submission_card,
                self.pending_submission_leading_rows,
                candidate_plan.activity != null,
            );
            return .{ .occupied_transcript_rows = @min(
                occupied_rows,
                candidate.transcript_area.height(),
            ) };
        }
    };
}

fn occupiedTranscriptRowsWithPendingTail(
    area_top: u16,
    last_visible_row: u16,
    cursor_row: u16,
    cursor_col: u16,
    pending_tail_rows: u16,
    pending_tail_paint_rows: u16,
    pending_submission_card: bool,
    pending_submission_leading_rows: u16,
    activity_visible: bool,
) u16 {
    const canonical_occupied_rows = if (last_visible_row >= area_top)
        last_visible_row - area_top + 1
    else
        0;
    if (pending_tail_paint_rows == 0) return canonical_occupied_rows;
    const leading = if (pending_submission_card)
        pending_submission_leading_rows
    else
        pendingCardLeadingAdvanceRows(cursor_col);
    const start_row = @max(cursor_row +| leading, area_top);
    // The row under the card stays blank above the activity row, so the
    // card's own rows end one row higher than the band (`PendingCardPaintContext`).
    const tail_end_row = start_row +| pending_tail_paint_rows -| 1 +| @intFromBool(activity_visible);
    const total_end_row = @max(last_visible_row, tail_end_row);
    const tail_occupied_rows = if (total_end_row >= area_top) total_end_row - area_top + 1 else 0;
    return @max(canonical_occupied_rows +| pending_tail_rows, tail_occupied_rows);
}

fn transcriptAreaBeforePendingTail(
    area: render_engine.frame_layout.FrameRect,
    tail_rows: u16,
) render_engine.frame_layout.FrameRect {
    if (area.isEmpty() or tail_rows == 0) return area;
    // A tail taller than the band still leaves the flow endpoint row. Without
    // it the frame seals no transcript transition, and adoption would rebase
    // onto rows that never reached scrollback.
    const canonical_rows = @max(area.height() -| tail_rows, 1);
    return .{ .top = area.top, .bottom = area.top + canonical_rows - 1 };
}

fn FramePaintContext(comptime App: type) type {
    return struct {
        app: *App,
        presentation_shell: *transcript_runtime.TranscriptRuntime,
        body: render_engine.frame_builder.FrameBody,
        prepared_transcript: ?*const transcript_painter.PreparedTranscriptSurfacePaint,
        footer_frame: *const surface_frame.SurfaceFooterFrame,
        activity_result: render_engine.paint_plan.ActivityPaintResult,

        fn paintBody(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (self.body) {
                .transcript => {
                    if (surface.plan.transcript_band.isEmpty()) return;
                    if (self.prepared_transcript) |prepared| {
                        try self.presentation_shell.paintPreparedTranscriptIntoSurface(self.app.alloc, surface, prepared);
                    }
                },
                .none => {},
            }
        }

        fn paintFooter(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try footer_viewport.paintFooterIntoSurface(surface, &self.footer_frame.composed);
        }

        fn paintActivity(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const row = self.footer_frame.live_row orelse return;
            self.activity_result = try shimmer_runtime.paintLiveRow(surface, .{ .label = self.footer_frame.label(), .shimmer_pos = self.footer_frame.shimmer_pos, .tone = row.tone, .max_rows = row.max_rows, .dim_from = row.dim_from, .blink = row.blink, .clip_ellipsis = row.kind == .waiting_on });
        }
    };
}

fn validatePreparedTranscriptFitsPlan(
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    plan: render_engine.paint_plan.PaintPlan,
) !void {
    const selection = prepared.selection;
    const has_prepared_rows = prepared.total_lines > 0 or selection.last_visible_row > 0;
    if (!has_prepared_rows) return;

    if (plan.transcript_band.isEmpty() or
        selection.top_row < plan.transcript_band.top or
        selection.bottom_row > plan.transcript_band.bottom or
        selection.last_visible_row > plan.transcript_band.bottom)
    {
        debug_trace.logf(
            "frame_plan",
            "prepared_transcript_outside_band selection={d}..{d} last_visible={d} transcript_band={d}..{d} total_lines={d}",
            .{
                selection.top_row,
                selection.bottom_row,
                selection.last_visible_row,
                plan.transcript_band.top,
                plan.transcript_band.bottom,
                prepared.total_lines,
            },
        );
        return error.InvalidPaintPlan;
    }
}

fn promptTurnReservation(
    app: anytype,
    shell: *const transcript_runtime.TranscriptRuntime,
    canonical_preview: render_engine.frame_layout.TranscriptFlowPreview,
    pending_card: ?PendingCardProjection,
    footer_measurement: ?*const surface_frame.SurfaceFooterMeasurement,
    frame_activity: ?render_engine.paint_plan.LiveBand,
) render_engine.frame_layout.PromptTurnReservation {
    if (frame_activity != null) return .{};
    const measurement = footer_measurement orelse return .{};
    if (!measurement.input_visible or
        measurement.show_picker or
        measurement.picker_rows > 0 or
        measurement.banner_active or
        measurement.footer_gap_active or
        agents.screenAgentOf(app).stream.active or
        shell.fullTranscriptActive()) return .{};
    if (comptime @hasField(@TypeOf(app.*), "skills")) {
        if (comptime @hasDecl(@TypeOf(app.skills), "menuVisible")) {
            if (app.skills.menuVisible(app.input_runtime.edit_state.input.items)) return .{};
        }
    }

    const future_activity = render_engine.frame_layout.liveBandAfterUserTurn();
    const pending_submission_active = if (comptime agents.hasAgentField(@TypeOf(app.*), "submission"))
        agents.screenAgentOf(app).submission.pending != null
    else
        false;
    if (pending_card != null or pending_submission_active) {
        const canonical_rows = if (pending_card) |card|
            canonical_preview.natural_visual_rows +| (card.row_count -| 1)
        else
            canonical_preview.natural_visual_rows;
        return .{ .transcript_rows = canonical_rows, .activity = future_activity };
    }
    return .{};
}

/// Records how many file rows the frame painted, so keyboard navigation
/// scrolls the same window the user sees.
fn paintedFilePickerReceipt(receipt: ?input_completion_runtime.FilePickerReceipt, picker_rows: u16, has_status: bool) ?input_completion_runtime.FilePickerReceipt {
    var painted = receipt orelse return null;
    painted.visible_rows = picker_presentation.filePickerItemRows(picker_rows, has_status);
    return painted;
}

fn footerMeasurementFromRows(rows: render_engine.footer_layout.FooterRows) render_engine.frame_layout.FooterMeasurement {
    return .{
        .natural_rows = rows.total_rows,
        .min_rows = 1,
        .max_rows = rows.total_rows,
        .picker_rows = if (rows.picker_start <= rows.bottom_divider and rows.bottom_divider > rows.picker_divider)
            rows.bottom_divider - rows.picker_divider - 1
        else
            0,
        .banner_rows = rows.banner_rows,
    };
}

noinline fn liveBandFromMeasurement(
    shell: *const transcript_runtime.TranscriptRuntime,
    measurement: *const surface_frame.SurfaceFooterMeasurement,
) ?render_engine.paint_plan.LiveBand {
    const row = measurement.live_row orelse return null;
    return .{
        .gap_above = shell.transientAssistantGapRows(),
        .row_count = row.rowCount(shell.layout.cols),
        .gap_below = render_engine.transcript_blocks.footerBoundaryGapRowsForTail(.turn_summary),
    };
}

fn framePlanBandsEqual(
    old: render_engine.paint_plan.PaintPlan,
    solved: render_engine.paint_plan.PaintPlan,
) bool {
    return frameBandsEqual(old.transcript_band, solved.transcript_band) and
        frameBandsEqual(old.blank_band, solved.blank_band) and
        frameBandsEqual(old.activity_band, solved.activity_band) and
        frameBandsEqual(old.footer_gap_band, solved.footer_gap_band) and
        frameBandsEqual(old.footer_band, solved.footer_band);
}

noinline fn frameBandsEqual(
    a: render_engine.paint_plan.FrameBand,
    b: render_engine.paint_plan.FrameBand,
) bool {
    return a.top == b.top and a.bottom == b.bottom and a.owner == b.owner;
}

const FixedPointTestContext = struct {
    inline_advance_rows: u16 = 0,
    prepared_occupied_rows: ?u16 = null,

    fn prepareCandidate(
        self: *FixedPointTestContext,
        layout: render_engine.frame_layout.FrameLayout,
    ) !render_engine.frame_fixed_point.CandidatePreparation {
        return .{
            .inline_advance_rows = self.inline_advance_rows,
            .occupied_transcript_rows = layout.transcript_area.height(),
        };
    }

    fn resolveCandidate(
        self: *FixedPointTestContext,
        layout: render_engine.frame_layout.FrameLayout,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
    ) !render_engine.frame_fixed_point.CandidateResolution {
        _ = scroll_plan;
        return .{
            .occupied_transcript_rows = self.prepared_occupied_rows orelse layout.transcript_area.height(),
        };
    }
};

fn fixedPointTestInput(
    terminal_rows: u16,
    owned_top: u16,
    transcript_rows: u16,
    footer_rows: u16,
    body_mode: render_engine.frame_layout.BodyMode,
) render_engine.frame_layout.SolveInput {
    return .{
        .terminal = .{
            .rows = terminal_rows,
            .cols = 80,
            .content_bottom = terminal_rows -| 4,
            .divider_top_row = terminal_rows -| 3,
            .input_row = terminal_rows -| 2,
        },
        .owned_top = owned_top,
        .footer = .{
            .natural_rows = footer_rows,
            .min_rows = footer_rows,
            .max_rows = footer_rows,
        },
        .transcript = .{ .natural_visual_rows = transcript_rows },
        .body_mode = body_mode,
    };
}

fn solveFixedPointForTest(
    ctx: *FixedPointTestContext,
    input: render_engine.frame_layout.SolveInput,
) !render_engine.frame_fixed_point.FramePlan {
    return render_engine.frame_fixed_point.solve(
        FixedPointTestContext,
        ctx,
        input,
        FixedPointTestContext.prepareCandidate,
        FixedPointTestContext.resolveCandidate,
    );
}

test "freeing the kept themes leaves the theme globals on fx's own static theme" {
    const alloc = std.testing.allocator;
    const FakeApp = struct {
        alloc: std.mem.Allocator,
        applied_themes: shared_theme.AppliedThemes = .{},
    };
    var app: FakeApp = .{ .alloc = alloc };
    defer app.applied_themes.deinit();
    defer shared_theme.setSource(null, .none);
    defer ui_render.initTheme(false, null);

    var theme = shared_theme.builtin(false);
    theme.dim_style = "\x1b[38;5;66m";
    const kept = try app.applied_themes.keep(alloc, theme);
    shared_theme.setSource("geist", .none);
    ui_render.applyTheme(kept, null);
    try std.testing.expect(ui_render.dim_style.ptr == kept.dim_style.ptr);

    Runtime(FakeApp).releaseAppliedThemes(&app);
    // Pointers only: the kept copy is freed, so its bytes are never read.
    const static = shared_theme.builtin(false);
    try std.testing.expect(ui_render.dim_style.ptr == static.dim_style.ptr);
    try std.testing.expect(shared_theme.current().dim_style.ptr == static.dim_style.ptr);
    try std.testing.expect(shared_theme.current().hint_style.ptr == static.hint_style.ptr);
}

/// An app whose transcript retint runs out of memory, so every theme switch
/// fails and puts the prior theme back.
const RetintFailsApp = struct {
    alloc: std.mem.Allocator,
    shell: Shell = .{},
    pacer: Pacer = .{},
    metrics: u8 = 0,

    const Shell = struct {
        render_requests: Requests = .{},

        const Requests = struct {
            pub fn request(_: *Requests, _: anytype) void {}
        };

        pub fn setCommandOutputRenderPolicy(_: *Shell, _: anytype) void {}
        pub fn retintEntriesForTheme(_: *Shell, _: std.mem.Allocator, _: shared_theme.Theme, _: shared_theme.Theme) !void {
            return error.OutOfMemory;
        }
        pub fn redrawEntriesInActiveStyles(_: *Shell, _: std.mem.Allocator) !void {}
        pub fn markTranscriptContentDirty(_: *Shell) void {}
        pub fn requestTerminalReset(_: *Shell, _: anytype) !void {}
    };

    const Pacer = struct {
        pub fn retintForTheme(_: *Pacer, _: std.mem.Allocator, _: shared_theme.Theme, _: shared_theme.Theme) !void {}
    };
};

/// An app whose theme store cannot keep a theme, so a switch to a named
/// theme fails before it applies anything.
const KeepFailsApp = struct {
    alloc: std.mem.Allocator,
    shell: RetintFailsApp.Shell = .{},
    pacer: RetintFailsApp.Pacer = .{},
    metrics: u8 = 0,
    applied_themes: Store = .{},

    const Store = struct {
        pub fn keep(_: *Store, _: std.mem.Allocator, _: shared_theme.Theme) !shared_theme.Theme {
            return error.OutOfMemory;
        }
    };
};

test "a switch whose theme cannot be kept leaves the prior theme and its source" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer shared_theme.setSource(null, .none);
    defer ui_render.initTheme(false, null);

    // The terminal's own colors pinned; then `/theme geist`.
    var app: KeepFailsApp = .{ .alloc = alloc };
    const terminal_colors = shared_theme.off(false);
    ui_render.applyTheme(terminal_colors, null);
    shared_theme.setSource(null, .off);
    try std.testing.expectError(error.OutOfMemory, Runtime(KeepFailsApp).applyThemeSetting(&app, "geist"));
    try std.testing.expect(ui_render.dim_style.ptr == terminal_colors.dim_style.ptr);
    try std.testing.expect(shared_theme.sourceName() == null);
    try std.testing.expectEqual(shared_theme.Pin.off, shared_theme.sourcePin());
}

/// A transcript whose retint holds.
const HoldsShell = struct {
    render_requests: RetintFailsApp.Shell.Requests = .{},

    pub fn setCommandOutputRenderPolicy(_: *HoldsShell, _: anytype) void {}
    pub fn retintEntriesForTheme(_: *HoldsShell, _: std.mem.Allocator, _: shared_theme.Theme, _: shared_theme.Theme) !void {}
    pub fn redrawEntriesInActiveStyles(_: *HoldsShell, _: std.mem.Allocator) !void {}
    pub fn markTranscriptContentDirty(_: *HoldsShell) void {}
    pub fn requestTerminalReset(_: *HoldsShell, _: anytype) !void {}
};

/// An app that keeps its themes, their source, and the file watch as the
/// terminal app does, in `std.testing.allocator`, so a source a switch does
/// not free shows as a leak. With `retint_fails`, every switch's transcript
/// retint runs out of memory.
fn SourceTestApp(comptime retint_fails: bool) type {
    return struct {
        const Self = @This();

        alloc: std.mem.Allocator = std.testing.allocator,
        shell: if (retint_fails) RetintFailsApp.Shell else HoldsShell = .{},
        pacer: RetintFailsApp.Pacer = .{},
        metrics: u8 = 0,
        applied_themes: shared_theme.AppliedThemes = .{},
        theme_source: themes.Source = .{},
        theme_sync: @import("app_theme_runtime.zig").State = .{},

        /// Shows `name` from its file and watches its files, as startup does.
        fn show(self: *Self, name: []const u8) !void {
            var scratch = std.heap.ArenaAllocator.init(self.alloc);
            defer scratch.deinit();
            const resolved = try self.theme_source.resolve(self.alloc, scratch.allocator(), name, false, .{});
            ui_render.applyTheme(try self.applied_themes.keep(self.alloc, resolved.loaded().?), null);
            shared_theme.setSource(name, .none);
            shared_theme.noteSourceShown(true);
            self.theme_sync.noteShownFiles(&self.theme_source);
        }

        fn deinit(self: *Self) void {
            Runtime(Self).releaseAppliedThemes(self);
            self.theme_source.deinit(self.alloc);
            shared_theme.setSource(null, .none);
        }
    };
}

/// A home, set as HOME, whose `~/.fx/themes` holds the person's `mytheme`
/// and `other`.
const ThemeTestHome = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    env: std.process.Environ.Map,

    fn setUp(self: *ThemeTestHome) !void {
        const alloc = std.testing.allocator;
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(io, ".fx/themes");
        try self.tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/mytheme.json", .data = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#00FF00\"}}" });
        try self.tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/other.json", .data = "{\"type\":\"dark\",\"colors\":{\"hint\":\"#0000FF\"}}" });
        self.path = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.path);
        self.env = std.process.Environ.Map.init(alloc);
        errdefer self.env.deinit();
        try self.env.put("HOME", self.path);
        io_mod.setEnvironMap(&self.env);
    }

    fn tearDown(self: *ThemeTestHome) void {
        io_mod.resetEnvironForTest();
        self.env.deinit();
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

test "a failed pick of another named theme keeps the prior theme's files watched" {
    var home: ThemeTestHome = undefined;
    try home.setUp();
    defer home.tearDown();
    defer ui_render.initTheme(false, null);
    const App = SourceTestApp(true);
    var app: App = .{};
    defer app.deinit();
    try app.show("mytheme");
    const stamp = app.theme_source.filesStamp("mytheme");
    try std.testing.expect(stamp != null);

    // `/theme other`, another file, whose transcript retint runs out of
    // memory: the source the pick found is freed, and mytheme's stays.
    try std.testing.expect(!try Runtime(App).applyThemeSetting(&app, "other"));
    try std.testing.expectEqualStrings("mytheme", shared_theme.sourceName().?);
    try std.testing.expectEqual(stamp, app.theme_source.filesStamp("mytheme"));
}

test "a pick whose theme cannot be kept frees the source it found and keeps the prior one" {
    var home: ThemeTestHome = undefined;
    try home.setUp();
    defer home.tearDown();
    defer shared_theme.setSource(null, .none);
    defer ui_render.initTheme(false, null);
    const App = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        shell: HoldsShell = .{},
        pacer: RetintFailsApp.Pacer = .{},
        metrics: u8 = 0,
        applied_themes: KeepFailsApp.Store = .{},
        theme_source: themes.Source = .{},
    };
    var app: App = .{};
    defer app.theme_source.deinit(app.alloc);
    // This store keeps nothing, so mytheme's colors live in an arena.
    var colors = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer colors.deinit();
    const resolved = try app.theme_source.resolve(app.alloc, colors.allocator(), "mytheme", false, .{});
    ui_render.applyTheme(resolved.loaded().?, null);
    shared_theme.setSource("mytheme", .none);
    const stamp = app.theme_source.filesStamp("mytheme");

    try std.testing.expectError(error.OutOfMemory, Runtime(App).applyThemeSetting(&app, "other"));
    try std.testing.expectEqualStrings("mytheme", shared_theme.sourceName().?);
    try std.testing.expectEqual(stamp, app.theme_source.filesStamp("mytheme"));
}

test "a pick of another named theme watches its files once it shows" {
    var home: ThemeTestHome = undefined;
    try home.setUp();
    defer home.tearDown();
    defer ui_render.initTheme(false, null);
    const App = SourceTestApp(false);
    var app: App = .{};
    defer app.deinit();
    try app.show("mytheme");

    // `/theme other`: mytheme's source is freed, and an edit to other.json
    // now applies live, even one made before the watch's next check.
    try std.testing.expect(try Runtime(App).applyThemeSetting(&app, "other"));
    try std.testing.expectEqualStrings("other", shared_theme.sourceName().?);
    const stamp = app.theme_source.filesStamp("other");
    try std.testing.expect(stamp != null);
    try std.testing.expect(app.theme_source.filesStamp("mytheme") == null);
    try std.testing.expectEqualStrings("other", app.theme_sync.files_for_buf[0..app.theme_sync.files_for_len]);
    try std.testing.expectEqual(stamp, app.theme_sync.files_stamp);
}

test "a switch from a theme file to colors fx draws lets its source go" {
    var home: ThemeTestHome = undefined;
    try home.setUp();
    defer home.tearDown();
    defer ui_render.initTheme(false, null);
    const App = SourceTestApp(false);
    const name = "mytheme";
    for ([_][]const u8{ "fx", "off", "light", "dark" }) |value| {
        var app: App = .{};
        defer app.deinit();
        try app.show(name);
        try std.testing.expect(app.theme_source.filesStamp(name) != null);
        try std.testing.expectEqualStrings(name, app.theme_sync.files_for_buf[0..app.theme_sync.files_for_len]);
        try std.testing.expectEqual(app.theme_source.filesStamp(name), app.theme_sync.files_stamp);

        // The switch stops watching the file it left.
        _ = try Runtime(App).applyThemeSetting(&app, value);
        try std.testing.expect(app.theme_source.filesStamp(name) == null);
        try std.testing.expectEqual(@as(usize, 0), app.theme_sync.files_for_len);
        try std.testing.expect(app.theme_sync.files_stamp == null);
    }
}

test "a failed switch from a theme file to fx's own keeps its source" {
    var home: ThemeTestHome = undefined;
    try home.setUp();
    defer home.tearDown();
    defer ui_render.initTheme(false, null);
    const App = SourceTestApp(true);
    var app: App = .{};
    defer app.deinit();
    try app.show("mytheme");
    const stamp = app.theme_source.filesStamp("mytheme");

    _ = try Runtime(App).applyThemeSetting(&app, "fx");
    try std.testing.expectEqualStrings("mytheme", shared_theme.sourceName().?);
    try std.testing.expectEqual(stamp, app.theme_source.filesStamp("mytheme"));
}

test "a theme switch whose redraw fails puts the theme and its source back" {
    var app: RetintFailsApp = .{ .alloc = std.testing.allocator };
    defer shared_theme.setSource(null, .none);
    defer ui_render.initTheme(false, null);

    // geist on screen, as `/theme geist` leaves it; then `/theme fx`.
    var named = shared_theme.builtin(false);
    named.dim_style = "\x1b[38;5;66m";
    ui_render.applyTheme(named, null);
    shared_theme.setSource("geist", .none);
    shared_theme.noteSourceShown(true);
    try std.testing.expect(!try Runtime(RetintFailsApp).applyThemeSetting(&app, "fx"));
    try std.testing.expect(ui_render.dim_style.ptr == named.dim_style.ptr);
    try std.testing.expectEqualStrings("geist", shared_theme.sourceName().?);
    try std.testing.expect(shared_theme.sourceShown());
    try std.testing.expectEqualStrings("geist", themes.activeValue());

    // The terminal's own colors pinned; then `/theme dark`.
    const terminal_colors = shared_theme.off(false);
    ui_render.applyTheme(terminal_colors, null);
    shared_theme.setSource(null, .off);
    try std.testing.expect(!try Runtime(RetintFailsApp).applyThemeSetting(&app, "dark"));
    try std.testing.expect(ui_render.dim_style.ptr == terminal_colors.dim_style.ptr);
    try std.testing.expectEqual(shared_theme.Pin.off, shared_theme.sourcePin());
    try std.testing.expectEqualStrings("off", themes.activeValue());
}

test "freeing the kept themes records that the named theme no longer shows" {
    const alloc = std.testing.allocator;
    const FakeApp = struct {
        alloc: std.mem.Allocator,
        applied_themes: shared_theme.AppliedThemes = .{},
    };
    var app: FakeApp = .{ .alloc = alloc };
    defer app.applied_themes.deinit();
    defer shared_theme.setSource(null, .none);
    defer ui_render.initTheme(false, null);

    var theme = shared_theme.builtin(false);
    theme.dim_style = "\x1b[38;5;66m";
    const kept = try app.applied_themes.keep(alloc, theme);
    shared_theme.setSource("geist", .none);
    ui_render.applyTheme(kept, null);
    shared_theme.noteSourceShown(true);

    Runtime(FakeApp).releaseAppliedThemes(&app);
    try std.testing.expect(!shared_theme.sourceShown());
}

test "the kept themes stay while a handed-off finalize still reads them, and go once it ended" {
    const alloc = std.testing.allocator;
    const FakeApp = struct {
        alloc: std.mem.Allocator,
        applied_themes: shared_theme.AppliedThemes = .{},
    };
    var app: FakeApp = .{ .alloc = alloc };
    defer app.applied_themes.deinit();
    defer shared_theme.setSource(null, .none);
    defer ui_render.initTheme(false, null);

    var theme = shared_theme.builtin(false);
    theme.dim_style = "\x1b[38;5;66m";
    const kept = try app.applied_themes.keep(alloc, theme);
    shared_theme.setSource("geist", .none);
    ui_render.applyTheme(kept, null);

    var hold: session_persistence.ThemeHoldForTest = .{};
    hold.begin();
    defer hold.end();
    Runtime(FakeApp).releaseAppliedThemes(&app);
    try std.testing.expect(app.applied_themes.holds(shared_theme.current()));
    try std.testing.expect(shared_theme.current().dim_style.ptr == kept.dim_style.ptr);

    hold.end();
    Runtime(FakeApp).releaseAppliedThemes(&app);
    try std.testing.expect(!app.applied_themes.holds(shared_theme.current()));
    try std.testing.expect(shared_theme.current().dim_style.ptr == shared_theme.builtin(false).dim_style.ptr);
}

test "freeing the kept themes after a failed switch put one back leaves fx's own static theme" {
    const alloc = std.testing.allocator;
    const FakeApp = struct {
        alloc: std.mem.Allocator,
        applied_themes: shared_theme.AppliedThemes = .{},
    };
    var app: FakeApp = .{ .alloc = alloc };
    defer app.applied_themes.deinit();
    defer shared_theme.setSource(null, .none);
    defer ui_render.initTheme(false, null);

    var theme = shared_theme.builtin(false);
    theme.dim_style = "\x1b[38;5;66m";
    const kept = try app.applied_themes.keep(alloc, theme);
    // A switch from a named theme to fx's own records no name before it
    // redraws; when the redraw fails, the kept theme goes back on screen.
    shared_theme.setSource(null, .none);
    ui_render.applyTheme(kept, null);

    Runtime(FakeApp).releaseAppliedThemes(&app);
    // Pointers only: the kept copy is freed, so its bytes are never read.
    const static = shared_theme.builtin(false);
    try std.testing.expect(ui_render.dim_style.ptr == static.dim_style.ptr);
    try std.testing.expect(shared_theme.current().dim_style.ptr == static.dim_style.ptr);
}

test "freeing the kept themes leaves a static theme on screen as it is" {
    const alloc = std.testing.allocator;
    const FakeApp = struct {
        alloc: std.mem.Allocator,
        applied_themes: shared_theme.AppliedThemes = .{},
    };
    var app: FakeApp = .{ .alloc = alloc };
    defer app.applied_themes.deinit();
    defer shared_theme.setSource(null, .none);
    defer ui_render.initTheme(false, null);

    var theme = shared_theme.builtin(false);
    theme.dim_style = "\x1b[38;5;66m";
    _ = try app.applied_themes.keep(alloc, theme);
    // `/theme off` after a named theme: the kept theme stays in the store,
    // and the terminal's own colors are on screen.
    shared_theme.setSource(null, .off);
    const terminal_colors = shared_theme.off(false);
    ui_render.applyTheme(terminal_colors, null);

    Runtime(FakeApp).releaseAppliedThemes(&app);
    try std.testing.expect(ui_render.dim_style.ptr == terminal_colors.dim_style.ptr);
    try std.testing.expect(shared_theme.current().dim_style.ptr == terminal_colors.dim_style.ptr);
}

/// A terminal that counts the theme queries fx writes to it. Test helper.
const ThemeQueryTerminal = struct {
    notification_enables: u8 = 0,
    scheme_queries: u8 = 0,
    background_queries: u8 = 0,
    /// Whether writing the background query fails, as on a terminal that
    /// went away.
    background_query_fails: bool = false,

    pub fn enableThemeNotifications(self: *ThemeQueryTerminal) !void {
        self.notification_enables += 1;
    }

    pub fn requestThemeColorScheme(self: *ThemeQueryTerminal) !void {
        self.scheme_queries += 1;
    }

    pub fn requestThemeBackground(self: *ThemeQueryTerminal) !void {
        self.background_queries += 1;
        if (self.background_query_fails) return error.BrokenPipe;
    }
};

/// A transcript whose retint holds and that records, for each one, the mode
/// of the theme it left and of the theme it drew. Test helper.
const RetintRecordingShell = struct {
    render_requests: RetintFailsApp.Shell.Requests = .{},
    retints: [8]struct { from_light: bool, to_light: bool } = undefined,
    retint_count: usize = 0,

    pub fn setCommandOutputRenderPolicy(_: *RetintRecordingShell, _: anytype) void {}
    pub fn retintEntriesForTheme(self: *RetintRecordingShell, _: std.mem.Allocator, from: shared_theme.Theme, to: shared_theme.Theme) !void {
        if (self.retint_count < self.retints.len) self.retints[self.retint_count] = .{ .from_light = from.light, .to_light = to.light };
        self.retint_count += 1;
    }
    pub fn redrawEntriesInActiveStyles(_: *RetintRecordingShell, _: std.mem.Allocator) !void {}
    pub fn markTranscriptContentDirty(_: *RetintRecordingShell) void {}
    pub fn requestTerminalReset(_: *RetintRecordingShell, _: anytype) !void {}
};

test "late launch theme reply after scrollback repaints inline without requesting a terminal reset" {
    const saved = shared_theme.current();
    const saved_source = shared_theme.currentSource();
    const saved_bg = ui_render.activeTerminalBackground();
    const saved_light = ui_render.is_light;
    defer {
        shared_theme.restoreSource(saved_source);
        ui_render.applyTheme(saved, saved_bg);
        ui_render.is_light = saved_light;
    }

    const alloc = std.testing.allocator;
    shared_theme.setSource(null, .none);
    ui_render.initTheme(false, null);

    var shell = transcript_runtime.TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        },
        .has_committed_frame = true,
    };
    defer shell.deinit(alloc);
    shell.transcript_commit_state = .{ .stable = .{
        .selection = .{ .top_row = 1, .bottom_row = 20, .start_line = 10, .partial_skip_rows = 0, .line_count = 20 },
        .visual_offset = 10,
        .history_visual_offset = 10,
        .total_visual_rows = 30,
        .flow = &.{},
        .cursor_row = 20,
        .cursor_col = 1,
        .occupied_last_row = 20,
        .occupied_last_row_blank = false,
        .layout_id = 1,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
    } };
    shell.shadow_vt_alloc = alloc;

    const LaunchThemeApp = struct {
        alloc: std.mem.Allocator,
        shell: transcript_runtime.TranscriptRuntime,
        metrics: types.Metrics = .{},
        pacer: struct {
            pub fn retintForTheme(_: *@This(), _: std.mem.Allocator, _: shared_theme.Theme, _: shared_theme.Theme) !void {}
        } = .{},
    };
    var app = LaunchThemeApp{ .alloc = alloc, .shell = shell };
    // Avoid double-deinit of the moved struct; `app.shell` now owns it.
    shell = .{};
    defer app.shell.deinit(alloc);

    try Runtime(LaunchThemeApp).applyThemeUpdateWithOrigin(
        &app,
        true,
        .{ .r = 0xff, .g = 0xff, .b = 0xff },
        true,
    );
    try std.testing.expect(ui_render.is_light);
    try std.testing.expect(!app.shell.terminal_reset_pending);
}

/// Answers the background read a switch out of a pinned theme wrote:
/// `replies` (the background reply, a report, or none) with the fence, then
/// the query's deadline. Applies what settles, as the app does (`main.zig`
/// `collectThemeFacts`). Test helper.
fn finishPinExitRead(app: *PinExitTestApp, replies: []const u8) !void {
    const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
    const fence = "\x1b[?1;2c";
    // The switch timed its read on the clock.
    const now = io_mod.milliTimestamp();
    // The switch wrote the query itself, so the loop asks nothing more.
    try std.testing.expectEqual(@as(u8, 1), app.terminal.background_queries);
    try std.testing.expect(monitor.takeQueryRequest(now) == null);
    for (replies) |byte| _ = monitor.feed(byte, now);
    for (fence) |byte| _ = monitor.feed(byte, now);
    // Well past the query's deadline.
    monitor.poll(now + 10_000);
    if (monitor.takeSettledUpdate()) |update| try Runtime(PinExitTestApp).applyThemeUpdateWithOrigin(app, update.light, update.rgb, false);
}

/// An app that keeps its themes as the terminal app does, with a terminal
/// that counts what fx asks it and the monitor that reads its replies.
const PinExitTestApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    shell: RetintRecordingShell = .{},
    pacer: RetintFailsApp.Pacer = .{},
    metrics: u8 = 0,
    applied_themes: shared_theme.AppliedThemes = .{},
    terminal: ThemeQueryTerminal = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
    /// The paste the input loop reads, as the app's `input_runtime.paste`.
    input_runtime: struct { paste: TestPaste = .{} } = .{},
    /// Whether the committed frames gave the terminal fx's background.
    shadow_background: bool = false,

    const TestPaste = struct {
        on: bool = false,
        pub fn active(self: TestPaste) bool {
            return self.on;
        }
    };

    /// Notes the shadow for the monitor, as `main.zig` does.
    pub fn noteOwnBackground(self: *PinExitTestApp) void {
        self.terminal_input_runtime.terminal_theme_monitor.noteOwnBackground(self.shadow_background);
    }

    /// Starts pinned to `pin` with the terminal's mode `learned`, or none,
    /// in `env`, as a launch with the theme pinned does.
    fn startPinned(env: *const std.process.Environ.Map, pin: shared_theme.Pin, learned: ?bool) PinExitTestApp {
        io_mod.setEnvironMap(env);
        ui_render.resetTerminalModeForTest();
        if (learned) |light| ui_render.noteTerminalMode(light);
        switch (pin) {
            .off => ui_render.applyTheme(shared_theme.off(false), null),
            .light, .dark => ui_render.initTheme(pin == .light, null),
            .none => unreachable,
        }
        shared_theme.setSource(null, pin);
        var app: PinExitTestApp = .{};
        app.terminal_input_runtime.terminal_theme_monitor.start();
        return app;
    }

    fn deinit(self: *PinExitTestApp) void {
        Runtime(PinExitTestApp).releaseAppliedThemes(self);
        self.terminal_input_runtime.deinit(self.alloc);
        shared_theme.setSource(null, .none);
        ui_render.resetTerminalModeForTest();
        io_mod.resetEnvironForTest();
    }
};

test "a switch out of a pinned theme during a paste or the native clear probe writes no theme byte until it ends" {
    // A settings change that leaves a pin during a bracketed paste holds the
    // theme notifications and the color-scheme request, so the terminal's
    // `CSI ?997;1n` never goes into the paste (RULES D9).
    // After the paste the loop sends what the switch held, and then the read's
    // query, so the read's guess waits for the report.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    defer ui_render.initTheme(false, null);
    for ([_]enum { paste, probe }{ .paste, .probe }) |hold| {
        errdefer std.debug.print("hold {t}\n", .{hold});
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("HOME", home);
        var app = PinExitTestApp.startPinned(&env, .off, null);
        defer app.deinit();
        const probe = &app.terminal_input_runtime.native_clear_probe;
        switch (hold) {
            .paste => app.input_runtime.paste.on = true,
            .probe => probe.begin(.{ .expected_row = 1 }),
        }

        try std.testing.expect(try Runtime(PinExitTestApp).applyThemeSetting(&app, "geist"));
        try std.testing.expectEqual(@as(u8, 0), app.terminal.background_queries);
        try std.testing.expectEqual(@as(u8, 0), app.terminal.notification_enables);
        try std.testing.expectEqual(@as(u8, 0), app.terminal.scheme_queries);

        switch (hold) {
            .paste => app.input_runtime.paste.on = false,
            .probe => probe.settle(),
        }
        // The loop's pass after the hold (`main.zig` `collectThemeFacts`):
        // what the switch held first, and then the read.
        const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
        const now = io_mod.milliTimestamp();
        try std.testing.expect(monitor.takeHeldSchemeRequest());
        try std.testing.expect(!monitor.takeHeldSchemeRequest());
        try std.testing.expectEqual(theme_monitor.QueryRequest.response_fence, monitor.takeQueryRequest(now).?);
        for ("\x1b[?1;2c") |byte| _ = monitor.feed(byte, now);
        try std.testing.expectEqual(theme_monitor.QueryRequest.background, monitor.takeQueryRequest(now).?);
        for ("\x1b]11;rgb:0000/0000/0000\x1b\\" ++ "\x1b[?1;2c") |byte| _ = monitor.feed(byte, now);
        try std.testing.expect(!monitor.takeSettledUpdate().?.light);
    }
}

test "a switch whose query cannot be written while a paste's switch holds its scheme request still reads the terminal for the guess" {
    // A switch during a paste holds its scheme request, and after the paste a
    // second switch's background query fails to write before that switch
    // sends the held request. The failed read keeps COLORFGBG's guess for the
    // request's report, and the loop still reads the terminal again, so the
    // guess settles (`tests/tla/theme/ThemeReads.tla` Deadline).
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    defer ui_render.initTheme(false, null);
    for ([_]bool{ true, false }) |terminal_answers| {
        errdefer std.debug.print("terminal answers: {}\n", .{terminal_answers});
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("HOME", home);
        try env.put("COLORFGBG", "0;15");
        var app = PinExitTestApp.startPinned(&env, .off, null);
        defer app.deinit();
        const monitor = &app.terminal_input_runtime.terminal_theme_monitor;

        app.input_runtime.paste.on = true;
        try std.testing.expect(try Runtime(PinExitTestApp).applyThemeSetting(&app, "geist"));
        app.input_runtime.paste.on = false;
        // Before the loop's next pass, the theme is pinned and left again,
        // and that switch cannot write its query.
        _ = try Runtime(PinExitTestApp).applyThemeSetting(&app, "off");
        app.terminal.background_query_fails = true;
        _ = try Runtime(PinExitTestApp).applyThemeSetting(&app, "geist");
        try std.testing.expectEqual(@as(u8, 1), app.terminal.background_queries);
        try std.testing.expectEqual(@as(u8, 1), app.terminal.scheme_queries);
        try std.testing.expect(monitor.takeSettledUpdate() == null);

        // No report comes, so the loop reads the terminal for the guess.
        app.terminal.background_query_fails = false;
        const now = io_mod.milliTimestamp();
        try std.testing.expect(!monitor.takeHeldSchemeRequest());
        try std.testing.expectEqual(@as(?theme_monitor.QueryRequest, .response_fence), monitor.takeQueryRequest(now));
        for ("\x1b[?1;2c") |byte| _ = monitor.feed(byte, now);
        try std.testing.expectEqual(theme_monitor.QueryRequest.background, monitor.takeQueryRequest(now).?);
        if (terminal_answers) {
            for ("\x1b]11;rgb:0000/0000/0000\x1b\\" ++ "\x1b[?1;2c") |byte| _ = monitor.feed(byte, now);
            try std.testing.expect(!monitor.takeSettledUpdate().?.light);
        } else {
            // With no answer, COLORFGBG's light guess settles at the read's
            // deadline.
            for ("\x1b[?1;2c") |byte| _ = monitor.feed(byte, now);
            monitor.poll(now + 10_000);
            try std.testing.expect(monitor.takeSettledUpdate().?.light);
        }
    }
}

test "a switch out of a pinned theme writes no theme byte while nothing reads the terminal's replies" {
    // With the monitor not started, a reply would
    // be typed into the composer, and the loop never turns the notifications
    // on for such a terminal either.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    defer ui_render.initTheme(false, null);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("COLORFGBG", "15;0");
    var app = PinExitTestApp.startPinned(&env, .off, null);
    defer app.deinit();
    app.terminal_input_runtime.terminal_theme_monitor.enabled = false;
    try std.testing.expect(try Runtime(PinExitTestApp).applyThemeSetting(&app, "geist"));
    try std.testing.expectEqual(@as(u8, 0), app.terminal.background_queries);
    try std.testing.expectEqual(@as(u8, 0), app.terminal.notification_enables);
    try std.testing.expectEqual(@as(u8, 0), app.terminal.scheme_queries);
    // COLORFGBG settles at once.
    try std.testing.expect(!shared_theme.current().light);
}

test "a switch out of a pinned theme whose redraw fails notes no terminal mode" {
    // COLORFGBG settles at once with no
    // terminal to read, but the failed redraw puts the pin back, so the mode
    // stays unknown (`redrawLeavingPin`).
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("COLORFGBG", "0;15");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    ui_render.resetTerminalModeForTest();
    defer ui_render.resetTerminalModeForTest();
    defer shared_theme.setSource(null, .none);
    defer ui_render.initTheme(false, null);
    ui_render.applyTheme(shared_theme.off(false), null);
    shared_theme.setSource(null, .off);
    var app: RetintFailsApp = .{ .alloc = alloc };
    try std.testing.expect(!try Runtime(RetintFailsApp).applyThemeSetting(&app, "fx"));
    try std.testing.expectEqual(shared_theme.Pin.off, shared_theme.sourcePin());
    try std.testing.expect(shared_theme.terminalLight() == null);
}

test "a switch out of a pinned theme takes the mode fx learned, else the terminal's, else COLORFGBG's, else the pinned theme's" {
    // A launch with the theme pinned never learns the terminal's mode, so a
    // switch out of the pin that took the pinned theme's would show geist's
    // dark variant for `/theme geist` in a light terminal.
    // COLORFGBG waits for the terminal, which may answer.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    defer ui_render.initTheme(false, null);
    const Case = struct { pin: shared_theme.Pin, colorfgbg: ?[]const u8, learned: ?bool, first: bool, light: bool };
    for ([_]Case{
        // A terminal that answers neither: COLORFGBG at the read's deadline.
        .{ .pin = .off, .colorfgbg = "0;15", .learned = null, .first = false, .light = true },
        .{ .pin = .dark, .colorfgbg = "0;15", .learned = null, .first = false, .light = true },
        .{ .pin = .off, .colorfgbg = "15;0", .learned = null, .first = false, .light = false },
        // A mode fx learned comes first.
        .{ .pin = .off, .colorfgbg = "0;15", .learned = false, .first = false, .light = false },
        .{ .pin = .dark, .colorfgbg = "15;0", .learned = true, .first = true, .light = true },
        // With nothing to say, the pinned theme's mode stays the guess.
        .{ .pin = .off, .colorfgbg = null, .learned = null, .first = false, .light = false },
        .{ .pin = .light, .colorfgbg = null, .learned = null, .first = true, .light = true },
    }) |case| {
        errdefer std.debug.print("pin {t} COLORFGBG {?s} learned {?}\n", .{ case.pin, case.colorfgbg, case.learned });
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("HOME", home);
        if (case.colorfgbg) |value| try env.put("COLORFGBG", value);
        var app = PinExitTestApp.startPinned(&env, case.pin, case.learned);
        defer app.deinit();

        try std.testing.expect(try Runtime(PinExitTestApp).applyThemeSetting(&app, "geist"));
        try std.testing.expectEqualStrings("geist", shared_theme.sourceName().?);
        // It draws at once in the mode it has, and asks the terminal: its
        // color-scheme report and its background.
        try std.testing.expectEqual(case.first, shared_theme.current().light);
        try std.testing.expectEqual(@as(u8, 1), app.terminal.scheme_queries);
        try finishPinExitRead(&app, "");
        try std.testing.expectEqual(case.light, shared_theme.current().light);
        try std.testing.expectEqualStrings("geist", shared_theme.sourceName().?);
    }
}

test "a switch out of a pinned theme in a dark terminal with a light COLORFGBG draws only the dark variant" {
    // COLORFGBG says light, but the switch waits for the terminal's dark
    // reply and draws only geist's dark variant: in 256 colors a retint
    // cannot tell inline code from the slots that share its light color, so
    // the code would keep a wrong color.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    defer ui_render.initTheme(false, null);
    const Case = struct { name: []const u8, replies: []const u8 };
    for ([_]Case{
        .{ .name = "background reply", .replies = "\x1b]11;rgb:0000/0000/0000\x1b\\" },
        .{ .name = "color-scheme report", .replies = "\x1b[?997;1n" },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("HOME", home);
        try env.put("COLORFGBG", "0;15");
        var app = PinExitTestApp.startPinned(&env, .off, null);
        defer app.deinit();

        try std.testing.expect(try Runtime(PinExitTestApp).applyThemeSetting(&app, "geist"));
        try finishPinExitRead(&app, case.replies);
        try std.testing.expect(!shared_theme.current().light);
        try std.testing.expectEqualStrings("geist", shared_theme.sourceName().?);
        // No retint ever drew the light variant. The reply's background can
        // redraw the dark one again for its tint, which maps nothing.
        try std.testing.expect(app.shell.retint_count >= 1);
        for (app.shell.retints[0..@min(app.shell.retint_count, app.shell.retints.len)]) |retint| {
            try std.testing.expect(!retint.to_light);
        }
    }
}

test "a switch out of a pinned theme looks at what the terminal shows before it writes its background query" {
    // The pin's frame has not given the terminal its background back, and
    // the loop has not looked since: a query now would read fx's color.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    defer ui_render.initTheme(false, null);
    for ([_]bool{ true, false }) |shadow_background| {
        errdefer std.debug.print("shadow background {}\n", .{shadow_background});
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("HOME", home);
        var app = PinExitTestApp.startPinned(&env, .off, null);
        defer app.deinit();
        app.shadow_background = shadow_background;

        try std.testing.expect(try Runtime(PinExitTestApp).applyThemeSetting(&app, "geist"));
        const queries: u8 = if (shadow_background) 0 else 1;
        try std.testing.expectEqual(queries, app.terminal.background_queries);
        // The report still answers, so the mode is the terminal's.
        try std.testing.expectEqual(@as(u8, 1), app.terminal.scheme_queries);
        const now = io_mod.milliTimestamp();
        for ("\x1b[?997;2n") |byte| _ = app.terminal_input_runtime.terminal_theme_monitor.feed(byte, now);
        // Well past the read's deadline.
        app.terminal_input_runtime.terminal_theme_monitor.poll(now + 10_000);
        const update = app.terminal_input_runtime.terminal_theme_monitor.takeSettledUpdate() orelse return error.TestUnexpectedResult;
        try std.testing.expect(update.light);
    }
}

test "a switch out of a pinned theme follows the terminal's background reply, whatever COLORFGBG says" {
    // A light terminal that answers OSC 11 but sends no color-scheme report.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    defer ui_render.initTheme(false, null);
    for ([_]?[]const u8{ null, "15;0" }) |colorfgbg| {
        errdefer std.debug.print("COLORFGBG {?s}\n", .{colorfgbg});
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("HOME", home);
        if (colorfgbg) |value| try env.put("COLORFGBG", value);
        var app = PinExitTestApp.startPinned(&env, .off, null);
        defer app.deinit();

        try std.testing.expect(try Runtime(PinExitTestApp).applyThemeSetting(&app, "geist"));
        try std.testing.expect(!shared_theme.current().light);
        try finishPinExitRead(&app, "\x1b]11;rgb:ffff/ffff/ffff\x1b\\");
        try std.testing.expect(shared_theme.current().light);
        try std.testing.expectEqualStrings("geist", shared_theme.sourceName().?);
        // The pinned theme's mode first, then the reply's.
        try std.testing.expectEqual(@as(usize, 2), app.shell.retint_count);
        try std.testing.expect(app.shell.retints[1].to_light);
    }
}

test "a switch out of a pinned theme into a pair with its own background reads the terminal's background, not fx's" {
    // The frame gives the terminal holly's own background, so the switch
    // reads the terminal's background before that frame, not after it and
    // not from COLORFGBG. Else a dark terminal with a stale light COLORFGBG
    // swaps to holly-light, a light terminal stays on holly-dark, and a late
    // dark report draws dark, light, then dark.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/holly-dark.json", .data = "{\"type\":\"dark\",\"background\":\"#0b3d0b\",\"colors\":{\"hint\":\"#11aa11\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/holly-light.json", .data = "{\"type\":\"light\",\"background\":\"#f4f0e0\",\"colors\":{\"hint\":\"#aa1111\"}}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    defer ui_render.initTheme(false, null);

    // Counts each query fx writes, so the terminal answers only those.
    const Terminal = struct {
        background_queries: u8 = 0,
        fence_queries: u8 = 0,
        scheme_queries: u8 = 0,
        pub fn enableThemeNotifications(_: *@This()) !void {}
        pub fn requestThemeColorScheme(self: *@This()) !void {
            self.scheme_queries += 1;
        }
        pub fn requestThemeBackground(self: *@This()) !void {
            self.background_queries += 1;
        }
        pub fn requestThemeResponseFence(self: *@This()) !void {
            self.fence_queries += 1;
        }
    };
    const TestApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        shell: RetintRecordingShell = .{},
        pacer: RetintFailsApp.Pacer = .{},
        metrics: u8 = 0,
        applied_themes: shared_theme.AppliedThemes = .{},
        terminal: Terminal = .{},
        terminal_input_runtime: ui_input.Runtime = .{},
        answered_background: u8 = 0,
        answered_fences: u8 = 0,

        /// One pass of the loop's theme facts (`main.zig` `collectThemeFacts`):
        /// the shadow holds the shown theme's background once its frame is
        /// out, a settled update redraws, and a query the monitor asks for
        /// is written.
        fn tick(self: *@This(), now_ms: i64) !void {
            const monitor = &self.terminal_input_runtime.terminal_theme_monitor;
            monitor.noteOwnBackground(shared_theme.current().background != null);
            monitor.poll(now_ms);
            if (monitor.takeSettledUpdate()) |update| try Runtime(@This()).applyThemeUpdateWithOrigin(self, update.light, update.rgb, false);
            if (monitor.takeQueryRequest(now_ms)) |request| switch (request) {
                .response_fence => try self.terminal.requestThemeResponseFence(),
                .background => try self.terminal.requestThemeBackground(),
            };
        }

        /// The terminal answers each query fx wrote, in order: its own
        /// background when `background` says one, and the fence.
        fn answer(self: *@This(), background: ?[]const u8, now_ms: i64) void {
            const monitor = &self.terminal_input_runtime.terminal_theme_monitor;
            const fence = "\x1b[?1;2c";
            while (self.answered_fences < self.terminal.fence_queries) : (self.answered_fences += 1) {
                for (fence) |byte| _ = monitor.feed(byte, now_ms);
            }
            while (self.answered_background < self.terminal.background_queries) : (self.answered_background += 1) {
                if (background) |reply| {
                    for (reply) |byte| _ = monitor.feed(byte, now_ms);
                }
                for (fence) |byte| _ = monitor.feed(byte, now_ms);
            }
        }
    };

    const dark_reply = "\x1b]11;rgb:0000/0000/0000\x1b\\";
    const light_reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
    const Case = struct { name: []const u8, colorfgbg: ?[]const u8, background: ?[]const u8, report: ?[]const u8, light: bool };
    for ([_]Case{
        .{ .name = "dark terminal, stale light COLORFGBG", .colorfgbg = "0;15", .background = dark_reply, .report = null, .light = false },
        .{ .name = "light terminal, no COLORFGBG", .colorfgbg = null, .background = light_reply, .report = null, .light = true },
        .{ .name = "dark report 30 ms late, no background reply, stale light COLORFGBG", .colorfgbg = "0;15", .background = null, .report = "\x1b[?997;1n", .light = false },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("HOME", home);
        if (case.colorfgbg) |value| try env.put("COLORFGBG", value);
        io_mod.setEnvironMap(&env);
        defer io_mod.resetEnvironForTest();
        ui_render.resetTerminalModeForTest();
        defer ui_render.resetTerminalModeForTest();
        ui_render.applyTheme(shared_theme.off(false), null);
        shared_theme.setSource(null, .off);
        defer shared_theme.setSource(null, .none);
        var app: TestApp = .{};
        app.terminal_input_runtime.terminal_theme_monitor.start();
        defer {
            Runtime(TestApp).releaseAppliedThemes(&app);
            app.terminal_input_runtime.deinit(app.alloc);
        }

        try std.testing.expect(try Runtime(TestApp).applyThemeSetting(&app, "holly-dark"));
        // The switch timed its read on the clock. The frame with holly's
        // background is out; then the terminal's replies come, a report 30
        // ms after the switch, and the deadline.
        const now = io_mod.milliTimestamp();
        try app.tick(now + 1);
        app.answer(case.background, now + 2);
        try app.tick(now + 3);
        if (case.report) |report| {
            for (report) |byte| _ = app.terminal_input_runtime.terminal_theme_monitor.feed(byte, now + 30);
        }
        try app.tick(now + 31);
        try app.tick(now + 10_000);
        try app.tick(now + 10_001);
        app.answer(case.background, now + 10_002);
        try app.tick(now + 10_003);
        try app.tick(now + 20_000);
        // The read ended: nothing waits.
        try std.testing.expect(!app.terminal_input_runtime.terminal_theme_monitor.due(now + 30_000));
        try std.testing.expect(app.terminal_input_runtime.terminal_theme_monitor.takeQueryRequest(now + 30_000) == null);

        try std.testing.expectEqual(case.light, shared_theme.current().light);
        try std.testing.expect(shared_theme.current().background != null);
        // A dark terminal never drew the light variant on the way.
        if (!case.light) {
            for (app.shell.retints[0..@min(app.shell.retint_count, app.shell.retints.len)]) |retint| {
                try std.testing.expect(!retint.to_light);
            }
        }
    }
}

test "pending prompt projection waits for a paintable terminal width" {
    const alloc = std.testing.allocator;
    const submission_state = @import("../session/submission_state.zig");
    const TestApp = struct {
        alloc: std.mem.Allocator,
        main_agent: struct {
            submission: submission_state.State,
        },

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    const prompt = try alloc.dupe(u8, "visible prompt");
    var app = TestApp{
        .alloc = alloc,
        .main_agent = .{ .submission = .{ .pending = .{ .draft = .{
            .turn_id = 1,
            .prompt = prompt,
            .images = &.{},
            .skill_display_spans = &.{},
        } } } },
    };
    defer app.agent().submission.pending.?.deinit(alloc);

    for ([_]u16{ 1, 2 }) |cols| {
        var shell = transcript_runtime.TranscriptRuntime{
            .layout = .{
                .rows = 4,
                .cols = cols,
                .content_bottom = 1,
                .divider_top_row = 2,
                .input_row = 2,
            },
            .cursor_row = 1,
            .cursor_col = 1,
        };
        defer shell.deinit(alloc);

        try std.testing.expect((try buildPendingCardProjection(
            TestApp,
            &app,
            &shell,
            null,
        )) == null);
        try std.testing.expectEqual(
            submission_state.PendingPhase.awaiting_frame,
            app.agent().submission.pending.?.phase,
        );
    }

    var resized_shell = transcript_runtime.TranscriptRuntime{
        .layout = .{
            .rows = 4,
            .cols = 80,
            .content_bottom = 1,
            .divider_top_row = 2,
            .input_row = 2,
        },
        .cursor_row = 1,
        .cursor_col = 1,
    };
    defer resized_shell.deinit(alloc);
    var projection = (try buildPendingCardProjection(
        TestApp,
        &app,
        &resized_shell,
        null,
    )).?;
    defer projection.deinit(alloc);
    try std.testing.expect(projection.paint_row_count > 0);
}

test "pending prompt commits at narrow widths and renders after resize" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { cols: u16, rows: u16 }{
        .{ .cols = 1, .rows = 24 },
        .{ .cols = 2, .rows = 24 },
        .{ .cols = 1, .rows = 5 },
        .{ .cols = 2, .rows = 5 },
        .{ .cols = 80, .rows = 5 },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var file = try tmp.dir.createFile(std.testing.io, "pending-narrow-width.log", .{ .read = true });
        defer file.close(std.testing.io);
        var app = try CoordinatorTestApp.init(.{
            .alloc = alloc,
            .shell = .{
                .stdout_file = file,
                .layout = .{
                    .cols = case.cols,
                    .rows = case.rows,
                    .content_bottom = case.rows - 4,
                    .divider_top_row = case.rows - 3,
                    .input_row = case.rows - 2,
                },
            },
        });
        defer app.deinit();
        try app.selected_model.appendSlice(alloc, "test-model");
        try app.shell.initBacking(alloc);
        try app.shell.enableShadowVt(alloc);
        var physical = try vt_emulator.Grid.init(alloc, case.cols, case.rows);
        defer physical.deinit();
        physical.defer_sync_updates = false;
        var history: std.ArrayList(u8) = .empty;
        defer history.deinit(alloc);
        var offset: u64 = 0;

        app.shell.render_requests.request(.first_frame);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const first = try readCoordinatorFrameBytes(alloc, file, &offset);
        defer alloc.free(first);
        try feedRewritePublicationFrame(alloc, &physical, &history, first);

        const prompt = "NARROW_PROMPT_TEXT";
        app.agent().submission.pending = .{ .draft = .{
            .turn_id = 1,
            .prompt = try alloc.dupe(u8, prompt),
            .images = &.{},
            .skill_display_spans = &.{},
        } };
        app.shell.render_requests.request(.transcript);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const pending_bytes = try readCoordinatorFrameBytes(alloc, file, &offset);
        defer alloc.free(pending_bytes);
        try feedRewritePublicationFrame(alloc, &physical, &history, pending_bytes);
        try std.testing.expectEqual(@as(usize, 1), app.pending_frame_commits);

        // Adoption stores the canonical UserTurn even when the card is hidden
        // at 1-2 columns; a subsequent reply streams cleanly and resizing back
        // to 80x24 restores both prompt and reply in the rendered view.
        app.agent().submission.pending.?.phase = .adopted;
        _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = app.agent().submission.pending.?.draft.prompt }, true, &.{});
        const reply = "NARROW_REPLY_TEXT";
        _ = try app.shell.appendRawTranscriptEntryClassified(alloc, reply, .unknown_raw);
        app.shell.render_requests.request(.transcript);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const reply_bytes = try readCoordinatorFrameBytes(alloc, file, &offset);
        defer alloc.free(reply_bytes);
        try feedRewritePublicationFrame(alloc, &physical, &history, reply_bytes);
        // Once adopted, later frames do not fire notePendingFrameCommitted again.
        try std.testing.expectEqual(@as(usize, 1), app.pending_frame_commits);

        try @import("../../ui/resize_runtime.zig").applyResizeWithLayoutResolved(&app.shell, &app.metrics, .{
            .cols = 80,
            .rows = 24,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        }, true, null);
        try physical.resize(80, 24);
        history.clearRetainingCapacity();
        app.shell.render_requests.request(.resize);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const wide_bytes = try readCoordinatorFrameBytes(alloc, file, &offset);
        defer alloc.free(wide_bytes);
        try feedRewritePublicationFrame(alloc, &physical, &history, wide_bytes);
        const restored = try rewritePublicationText(alloc, &physical, history.items);
        defer alloc.free(restored);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, restored, prompt));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, restored, reply));
    }
}

test "launch at 1 to 4 rows draws composer, commits prompts, and restores full view on resize" {
    const ui_terminal = @import("../../ui/terminal/terminal.zig");
    const alloc = std.testing.allocator;
    const cases = [_]struct { cols: u16, rows: u16 }{
        .{ .cols = 80, .rows = 1 },
        .{ .cols = 80, .rows = 2 },
        .{ .cols = 80, .rows = 3 },
        .{ .cols = 80, .rows = 4 },
        .{ .cols = 1, .rows = 1 },
        .{ .cols = 2, .rows = 2 },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var file = try tmp.dir.createFile(std.testing.io, "short-rows.log", .{ .read = true });
        defer file.close(std.testing.io);
        const layout = try ui_terminal.layoutFromSize(case.rows, case.cols, 4);
        var app = try CoordinatorTestApp.init(.{
            .alloc = alloc,
            .shell = .{
                .stdout_file = file,
                .layout = layout,
            },
        });
        defer app.deinit();
        try app.selected_model.appendSlice(alloc, "test-model");
        try app.shell.initBacking(alloc);
        try app.shell.enableShadowVt(alloc);
        var physical = try vt_emulator.Grid.init(alloc, case.cols, case.rows);
        defer physical.deinit();
        physical.defer_sync_updates = false;
        var history: std.ArrayList(u8) = .empty;
        defer history.deinit(alloc);
        var offset: u64 = 0;

        app.shell.render_requests.request(.first_frame);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const first = try readCoordinatorFrameBytes(alloc, file, &offset);
        defer alloc.free(first);
        try feedRewritePublicationFrame(alloc, &physical, &history, first);
        const first_view = try rewritePublicationText(alloc, &physical, history.items);
        defer alloc.free(first_view);
        // Composer rail is drawn first even at 1 row.
        try std.testing.expect(std.mem.find(u8, first_view, "┃") != null);

        const prompt = "SHORT_HEIGHT_PROMPT";
        app.agent().submission.pending = .{ .draft = .{
            .turn_id = 1,
            .prompt = try alloc.dupe(u8, prompt),
            .images = &.{},
            .skill_display_spans = &.{},
        } };
        app.shell.render_requests.request(.transcript);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const pending_bytes = try readCoordinatorFrameBytes(alloc, file, &offset);
        defer alloc.free(pending_bytes);
        try feedRewritePublicationFrame(alloc, &physical, &history, pending_bytes);
        try std.testing.expectEqual(@as(usize, 1), app.pending_frame_commits);

        app.agent().submission.pending.?.phase = .adopted;
        _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = app.agent().submission.pending.?.draft.prompt }, true, &.{});
        const reply = "SHORT_HEIGHT_REPLY";
        _ = try app.shell.appendRawTranscriptEntryClassified(alloc, reply, .unknown_raw);
        app.shell.render_requests.request(.transcript);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const reply_bytes = try readCoordinatorFrameBytes(alloc, file, &offset);
        defer alloc.free(reply_bytes);
        try feedRewritePublicationFrame(alloc, &physical, &history, reply_bytes);
        try std.testing.expectEqual(@as(usize, 1), app.pending_frame_commits);

        try @import("../../ui/resize_runtime.zig").applyResizeWithLayoutResolved(
            &app.shell,
            &app.metrics,
            try ui_terminal.layoutFromSize(24, 80, 4),
            true,
            null,
        );
        try physical.resize(80, 24);
        history.clearRetainingCapacity();
        app.shell.render_requests.request(.resize);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const wide_bytes = try readCoordinatorFrameBytes(alloc, file, &offset);
        defer alloc.free(wide_bytes);
        try feedRewritePublicationFrame(alloc, &physical, &history, wide_bytes);
        const restored = try rewritePublicationText(alloc, &physical, history.items);
        defer alloc.free(restored);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, restored, prompt));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, restored, reply));
    }
}

test "pending steering cards preserve feedback order and tool waiting placement" {
    const alloc = std.testing.allocator;
    var shell = transcript_runtime.TranscriptRuntime{
        .layout = .{
            .cols = 40,
            .rows = 12,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
        },
        .cursor_row = 3,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);
    var feedback = [_][]u8{@constCast("accepted earlier")};
    var queued = [_][]u8{@constCast("accepted later")};
    var steering = SteeringProjection{ .messages = &queued, .pending_feedback = &feedback };
    var card = (try buildPendingSteeringCardProjection(alloc, &shell, steering, null)).?;
    defer card.deinit(alloc);
    const first = std.mem.find(u8, card.bytes, "accepted earlier").?;
    const second = std.mem.find(u8, card.bytes, "accepted later").?;
    try std.testing.expect(first < second);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, card.bytes, "┃"));
    try std.testing.expect(std.mem.find(u8, card.bytes, "┋") == null);

    steering.waits_for_boundary = true;
    var waiting = (try buildPendingSteeringCardProjection(alloc, &shell, steering, null)).?;
    defer waiting.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, waiting.bytes, "accepted earlier") != null);
    try std.testing.expect(std.mem.find(u8, waiting.bytes, "accepted later") == null);
    steering.pending_feedback = &.{};
    try std.testing.expect((try buildPendingSteeringCardProjection(alloc, &shell, steering, null)) == null);

    steering.waits_for_boundary = false;
    shell.layout.content_bottom = 1;
    var clipped = (try buildPendingSteeringCardProjection(alloc, &shell, steering, null)).?;
    defer clipped.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 1), clipped.paint_row_count);
    for ([_]u16{ 1, 2 }) |cols| {
        shell.layout.cols = cols;
        try std.testing.expect((try buildPendingSteeringCardProjection(alloc, &shell, steering, null)) == null);
    }
}

test "occupiedTranscriptRowsWithPendingTail preserves pending card rows past trailing separator" {
    const single_rows = occupiedTranscriptRowsWithPendingTail(1, 8, 10, 1, 1, 1, false, 0, false);
    try std.testing.expectEqual(@as(u16, 10), single_rows);
    const stacked_rows = occupiedTranscriptRowsWithPendingTail(1, 19, 21, 1, 4, 3, false, 0, false);
    try std.testing.expectEqual(@as(u16, 23), stacked_rows);
    // With the activity row below, the band also holds the blank row above it.
    const active_rows = occupiedTranscriptRowsWithPendingTail(1, 19, 21, 1, 4, 3, false, 0, true);
    try std.testing.expectEqual(@as(u16, 24), active_rows);
    // Mid-line full-screen endpoint keeps canonical + reserved height (`17 + 3 = 20`),
    // whose last advance row is already the blank row above the activity row.
    for ([_]bool{ false, true }) |activity_visible| {
        const full_rows = occupiedTranscriptRowsWithPendingTail(1, 17, 17, 20, 3, 1, true, 2, activity_visible);
        try std.testing.expectEqual(@as(u16, 20), full_rows);
    }

    const stacked_card: PendingCardProjection = .{
        .bytes = @constCast("a\nb\nc"),
        .row_count = 3,
        .paint_row_count = 3,
        .leading_advance_rows = 0,
    };
    const paint = PendingCardPaintContext.init(stacked_card, .{ .top = 1, .bottom = stacked_rows, .owner = .transcript }, 21, false).?;
    try std.testing.expectEqual(@as(u16, 21), paint.row);
    try std.testing.expectEqual(@as(u16, 3), paint.max_rows);
    // The band with the activity row's blank row still paints every row.
    const active_paint = PendingCardPaintContext.init(stacked_card, .{ .top = 1, .bottom = active_rows, .owner = .transcript }, 21, true).?;
    try std.testing.expectEqual(@as(u16, 21), active_paint.row);
    try std.testing.expectEqual(@as(u16, 3), active_paint.max_rows);

    const base_preview: render_engine.frame_layout.TranscriptFlowPreview = .{
        .natural_visual_rows = 19,
        .trailing_boundary_blank_rows = 1,
    };
    // The card's rows and its trailing gap, as the transcript writes them.
    const reserved = pendingTailReservedRows(base_preview, stacked_card, false, false);
    try std.testing.expectEqual(@as(u16, 4), reserved);
    const preview = previewWithPendingCard(base_preview, stacked_card, reserved);
    try std.testing.expectEqual(@as(u16, 23), preview.natural_visual_rows);
    // A card that starts on a fresh row adds the blank row above the activity
    // row; one that starts with the user-turn separator already holds it.
    try std.testing.expectEqual(@as(u16, 5), pendingTailReservedRows(base_preview, stacked_card, false, true));
    var separated = stacked_card;
    separated.leading_advance_rows = 2;
    separated.row_count = 5;
    try std.testing.expectEqual(@as(u16, 5), pendingTailReservedRows(base_preview, separated, false, true));
}

test "pending prompt at an occupied band bottom preserves the summary through adoption" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "pending-paste.log", .{ .read = true });
    defer file.close(std.testing.io);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .cols = 168, .rows = 75, .content_bottom = 71, .divider_top_row = 72, .input_row = 73 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    var physical = try vt_emulator.Grid.init(alloc, 168, 75);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(alloc);
    var offset: u64 = 0;
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("previous answer\n", 235), .unknown_raw);
    const summary = "  10m 31s (↑177 ↓21k)";
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, summary, .turn_summary);
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const first = try readCoordinatorFrameBytes(alloc, file, &offset);
    defer alloc.free(first);
    try feedRewritePublicationFrame(alloc, &physical, &history, first);
    for (0..3) |_| _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expect(app.shell.cursor_col > 1);
    try std.testing.expect(app.shell.cursor_row >= app.shell.layout.content_bottom);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, history.items, "↑177"));
    const initial = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(initial);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, initial, summary));

    const last_line = "- evidence gaps that could still change the design.";
    const prompt = text_utils.repeat("PASTE_BODY\n", 383) ++ last_line;
    app.agent().submission.pending = .{ .draft = .{
        .turn_id = 1,
        .prompt = try alloc.dupe(u8, prompt),
        .images = &.{},
        .skill_display_spans = &.{},
    } };
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    const preview = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(preview);
    const preview_summary_count = std.mem.count(u8, preview, summary);
    const preview_card_count = std.mem.count(u8, preview, last_line);
    const preview_row = app.shell.transcript_commit_state.stable.cursor_row;
    const preview_col = app.shell.transcript_commit_state.stable.cursor_col;
    try std.testing.expectEqual(@as(usize, 1), app.pending_frame_commits);

    app.agent().submission.pending.?.phase = .adopted;
    _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = app.agent().submission.pending.?.draft.prompt }, true, &.{});
    const scroll = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    const adopted = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(adopted);
    errdefer std.debug.print("pending paste preview cursor={d},{d} summary={d} card_tail={d}; adoption scroll={d} summary={d} tail_prefix={d} full_tail={d}\n", .{
        preview_row,                           preview_col, preview_summary_count, preview_card_count, scroll,
        std.mem.count(u8, adopted, summary),
        std.mem.count(u8, adopted, "┃ - evidence gaps"),
        std.mem.count(u8, adopted, last_line),
    });
    try std.testing.expect(scroll > preview_row);
    try std.testing.expectEqual(@as(usize, 1), preview_summary_count);
    try std.testing.expectEqual(@as(usize, 1), preview_card_count);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, history.items, summary));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, adopted, summary));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, adopted, "┃ - evidence gaps"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, adopted, last_line));
    try std.testing.expectEqual(@as(usize, 0), publicationLineCount(adopted, "┃ - evidence gaps tha"));
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("FOLLOWUP\n", 80), .unknown_raw);
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, history.items, summary));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, history.items, last_line));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, history.items, "┃ - evidence gaps"));
    const finished = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(finished);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, finished, last_line));
    try std.testing.expect(std.mem.find(u8, finished, summary).? < std.mem.find(u8, finished, last_line).?);
    try std.testing.expectEqual(@as(u32, 0), try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset));
    const quiet = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(quiet);
    try std.testing.expectEqualStrings(finished, quiet);
}

fn currentCompactSource(shell: *transcript_runtime.TranscriptRuntime) ?*transcript_runtime.TranscriptPreparationSource {
    for (&shell.notebook.compact_transcript_source_cache.entries) |*entry| {
        if (entry.*) |*cached| {
            if (cached.content_revision == shell.notebook.full_transcript_content_revision and
                cached.cols == shell.layout.cols and
                cached.has_committed_frame == shell.has_committed_frame)
            {
                return &cached.source;
            }
        }
    }
    return null;
}

const compact_source_cache_capacity = @typeInfo(@FieldType(
    @FieldType(transcript_runtime.TranscriptNotebook, "compact_transcript_source_cache"),
    "entries",
)).array.len;

fn compactSourceCacheSlots(shell: *const transcript_runtime.TranscriptRuntime) [compact_source_cache_capacity]?[*]const u8 {
    var slots: [compact_source_cache_capacity]?[*]const u8 = undefined;
    for (shell.notebook.compact_transcript_source_cache.entries, &slots) |entry, *slot| {
        slot.* = if (entry) |cached| cached.source.bytes.ptr else null;
    }
    return slots;
}

fn findGridRow(alloc: std.mem.Allocator, physical: *vt_emulator.Grid, needle: []const u8) !?u16 {
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    for (1..physical.rows + 1) |row| {
        row_text.clearRetainingCapacity();
        try physical.rowTextTrimmed(@intCast(row), &row_text);
        if (std.mem.find(u8, row_text.items, needle) != null) return @intCast(row);
    }
    return null;
}

test "pending prompt on a full screen is visible before adoption and keeps its row" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "pending-full-screen.log", .{ .read = true });
    defer file.close(std.testing.io);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    var physical = try vt_emulator.Grid.init(alloc, 80, 24);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(alloc);
    var offset: u64 = 0;
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("previous answer\n", 60), .unknown_raw);
    const summary = "  6m 25s (↑14 ↓30k)";
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, summary, .turn_summary);
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const first = try readCoordinatorFrameBytes(alloc, file, &offset);
    defer alloc.free(first);
    try feedRewritePublicationFrame(alloc, &physical, &history, first);
    for (0..3) |_| _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    // The flow endpoint sits mid-line at the content bottom, as after any
    // finished turn in a long session.
    try std.testing.expect(app.shell.cursor_col > 1);
    try std.testing.expect(app.shell.cursor_row >= app.shell.layout.content_bottom);

    const prompt = "FULL_SCREEN_PROMPT";
    app.agent().submission.pending = .{ .draft = .{
        .turn_id = 1,
        .prompt = try alloc.dupe(u8, prompt),
        .images = &.{},
        .skill_display_spans = &.{},
    } };
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expectEqual(@as(usize, 1), app.pending_frame_commits);
    const preview_row = (try findGridRow(alloc, &physical, prompt)) orelse return error.PendingPreviewNotPainted;
    const summary_row = (try findGridRow(alloc, &physical, "6m 25s")) orelse return error.SummaryMissing;
    try std.testing.expect(preview_row <= app.shell.layout.content_bottom);
    try std.testing.expectEqual(summary_row + 2, preview_row);
    const preview = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(preview);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, preview, summary));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, preview, prompt));

    app.agent().submission.pending.?.phase = .adopted;
    _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = app.agent().submission.pending.?.draft.prompt }, true, &.{});
    const seeded = currentCompactSource(&app.shell) orelse return error.CommittedSourceNotCached;
    const slots_before = compactSourceCacheSlots(&app.shell);
    // A cache hit refreshes replaceable_row from the shell, so clearing this
    // row proves the frame read the commit's source instead of rebuilding.
    const poisoned_row = std.math.maxInt(@TypeOf(seeded.replaceable_row));
    seeded.replaceable_row = poisoned_row;
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expectEqual(slots_before, compactSourceCacheSlots(&app.shell));
    try std.testing.expect(seeded.replaceable_row != poisoned_row);
    try std.testing.expectEqual(preview_row, (try findGridRow(alloc, &physical, prompt)) orelse return error.AdoptedCardMissing);
    const adopted = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(adopted);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, adopted, summary));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, adopted, prompt));
    try std.testing.expectEqual(@as(u32, 0), try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset));
    const quiet = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(quiet);
    try std.testing.expectEqualStrings(adopted, quiet);
}

const PendingCardKind = enum { submitted_prompt, steering };

/// Paints `message` as a pending card above the thinking row in a pane `rows`
/// tall, then writes the real card the way adoption or the worker does, and
/// checks the grid of both frames row by row.
fn expectPendingCardFrames(
    kind: PendingCardKind,
    rows: u16,
    message: []const u8,
    expected_pending: []const u8,
    expected_written: []const u8,
) !void {
    return expectPendingCardFramesAfter(.turn_summary, kind, rows, message, expected_pending, expected_written);
}

/// What the transcript holds before the pending card shows.
const PendingCardHistory = enum { turn_summary, empty };

fn expectPendingCardFramesAfter(
    history_kind: PendingCardHistory,
    kind: PendingCardKind,
    rows: u16,
    message: []const u8,
    expected_pending: []const u8,
    expected_written: []const u8,
) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "pending-card-gap.log", .{ .read = true });
    defer file.close(std.testing.io);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .cols = 80, .rows = rows, .content_bottom = rows - 4, .divider_top_row = rows - 3, .input_row = rows - 2 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    var physical = try vt_emulator.Grid.init(alloc, 80, rows);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(alloc);
    var offset: u64 = 0;
    if (history_kind == .turn_summary) {
        _ = try app.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("previous answer\n", 10), .unknown_raw);
        _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "  6m 25s (↑14 ↓30k)", .turn_summary);
    }
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const first = try readCoordinatorFrameBytes(alloc, file, &offset);
    defer alloc.free(first);
    try feedRewritePublicationFrame(alloc, &physical, &history, first);
    for (0..3) |_| _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);

    switch (kind) {
        // Its clock starts at its Enter, as `installPendingSubmission` starts it.
        .submitted_prompt => app.agent().submission.pending = .{
            .draft = .{
                .turn_id = 1,
                .prompt = try alloc.dupe(u8, message),
                .images = &.{},
                .skill_display_spans = &.{},
            },
            .clock = .start(1, io_mod.milliTimestamp()),
        },
        .steering => {
            app.agent().stream.active = true;
            app.agent().stream.phase = .thinking;
            app.agent().worker.steering_messages = &.{message};
        },
    }
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    const pending = try rewritePublicationText(alloc, &physical, "");
    defer alloc.free(pending);
    try std.testing.expectEqualStrings(expected_pending, pending);

    switch (kind) {
        .submitted_prompt => app.agent().submission.pending.?.phase = .adopted,
        .steering => app.agent().worker.steering_messages = &.{},
    }
    const card_text = try alloc.dupe(u8, message);
    defer alloc.free(card_text);
    _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = card_text }, true, &.{});
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    const written = try rewritePublicationText(alloc, &physical, "");
    defer alloc.free(written);
    try std.testing.expectEqualStrings(expected_written, written);
    const transcript = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(transcript);
    if (history_kind == .turn_summary) {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "6m 25s"));
    }
    // A wrapped card breaks its text across rows, so count its first row's
    // start, cut on a UTF-8 boundary.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, message[0..text_utils.utf8BackwardBoundary(message, 40)]));
}

/// The activity row under a pending card: a submitted prompt that waits to
/// start says Working with its seconds from its first frame, and steering
/// shows the word of the turn it joins, here one whose model thinks.
inline fn pendingCardActivityRow(comptime kind: PendingCardKind) []const u8 {
    return switch (kind) {
        .submitted_prompt => "• Working (0s)",
        .steering => "• Thinking",
    };
}

test "a pending card keeps the blank row above the thinking row" {
    const message = "it's really nice now . were u able to animate favicon?";
    const summary = "  6m 25s (↑14 ↓30k)\n";
    const card = "┃ it's really nice now . were u able to animate favicon?\n";
    inline for (.{ PendingCardKind.submitted_prompt, PendingCardKind.steering }) |kind| {
        const activity_and_footer = pendingCardActivityRow(kind) ++ "\n\n┃\n\nrun /login · ask · test-model\n";
        // Eight rows leave the card no row between the summary's separator and
        // the gap, so the card waits for the transcript instead of touching
        // the thinking row.
        try expectPendingCardFrames(
            kind,
            8,
            message,
            summary ++ "\n\n" ++ activity_and_footer,
            "\n" ++ card ++ "\n" ++ activity_and_footer,
        );
        try expectPendingCardFrames(
            kind,
            9,
            message,
            summary ++ "\n" ++ card ++ "\n" ++ activity_and_footer,
            summary ++ "\n" ++ card ++ "\n" ++ activity_and_footer,
        );
    }
}

test "a pending card on an empty transcript keeps the blank row above the thinking row" {
    const message = "the first prompt of the session";
    inline for (.{ PendingCardKind.submitted_prompt, PendingCardKind.steering }) |kind| {
        // The card starts at the top row, with no separator above it, and the
        // transcript writes it at the same rows.
        const frame = "┃ the first prompt of the session\n" ++
            "\n" ++
            pendingCardActivityRow(kind) ++ "\n" ++
            "\n" ++
            "┃\n" ++
            "\n" ++
            "run /login · ask · test-model\n" ++
            text_utils.repeat("\n", 17);
        try expectPendingCardFramesAfter(.empty, kind, 24, message, frame, frame);
    }
}

test "a wrapped pending card keeps its rows when the transcript writes it" {
    const message = "let's take it further though, and have astra implement it. have it be super careful, with lots of tests";
    inline for (.{ PendingCardKind.submitted_prompt, PendingCardKind.steering }) |kind| {
        const card_to_footer =
            "  6m 25s (↑14 ↓30k)\n" ++
            "\n" ++
            "┃ let's take it further though, and have astra implement it. have it be super\n" ++
            "┃ careful, with lots of tests\n" ++
            "\n" ++
            pendingCardActivityRow(kind) ++ "\n" ++
            "\n" ++
            "┃\n" ++
            "\n" ++
            "run /login · ask · test-model\n";
        // A full pane: the frame scrolls the transcript up to fit both card rows.
        const full = "previous answer\n" ++ "\n" ++ card_to_footer;
        // A pane with room below the summary: nothing scrolls.
        const roomy = text_utils.repeat("previous answer\n", 10) ++ "\n" ++ card_to_footer ++ "\n\n\n";
        // The frame before the transcript writes the card and the frame after
        // it hold the same rows, so nothing above the composer moves.
        try expectPendingCardFrames(kind, 12, message, full, full);
        try expectPendingCardFrames(kind, 24, message, roomy, roomy);
    }
    // Wide characters and an emoji: the card wraps by display width, and the
    // transcript check cuts the message on a character boundary.
    const wide = "日本語のとても長いプロンプトで、行を折り返す必要があります。絵文字🎉も含みますので、ちゃんと二行になります。";
    inline for (.{ PendingCardKind.submitted_prompt, PendingCardKind.steering }) |kind| {
        const wide_frame = "previous answer\n" ++ "\n" ++
            "  6m 25s (↑14 ↓30k)\n" ++
            "\n" ++
            "┃ 日本語のとても長いプロンプトで、行を折り返す必要があります。絵文字🎉も含みます\n" ++
            "┃ ので、ちゃんと二行になります。\n" ++
            "\n" ++
            pendingCardActivityRow(kind) ++ "\n" ++
            "\n" ++
            "┃\n" ++
            "\n" ++
            "run /login · ask · test-model\n";
        try expectPendingCardFrames(kind, 12, wide, wide_frame, wide_frame);
    }
}

test "prompts held behind a waiting prompt show as queued rows under its card, with their escapes made safe" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "held-prompts.log", .{ .read = true });
    defer file.close(std.testing.io);
    const rows: u16 = 24;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .cols = 80, .rows = rows, .content_bottom = rows - 4, .divider_top_row = rows - 3, .input_row = rows - 2 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    var physical = try vt_emulator.Grid.init(alloc, 80, rows);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(alloc);
    var offset: u64 = 0;
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const first = try readCoordinatorFrameBytes(alloc, file, &offset);
    defer alloc.free(first);
    try feedRewritePublicationFrame(alloc, &physical, &history, first);

    app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = try alloc.dupe(u8, "the waiting prompt"), .images = &.{}, .skill_display_spans = &.{} } };
    try app.agent().submission.held.append(alloc, .{ .turn_id = 2, .prompt = try alloc.dupe(u8, "the second prompt"), .images = &.{}, .skill_display_spans = &.{} });
    try app.agent().submission.held.append(alloc, .{ .turn_id = 3, .prompt = try alloc.dupe(u8, "the third \x1b[31mprompt"), .images = &.{}, .skill_display_spans = &.{} });

    // The card painted before adoption, then the card the transcript wrote.
    for ([_]@import("../session/submission_state.zig").PendingPhase{ .awaiting_frame, .adopted }) |phase| {
        if (phase == .adopted) {
            app.agent().submission.pending.?.phase = .adopted;
            _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = app.agent().submission.pending.?.draft.prompt }, true, &.{});
        }
        _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
        const card = (try findGridRow(alloc, &physical, "┃ the waiting prompt")) orelse return error.PendingCardNotPainted;
        const second = (try findGridRow(alloc, &physical, "┋ the second prompt")) orelse return error.HeldPromptNotPainted;
        const third = (try findGridRow(alloc, &physical, "┋ the third")) orelse return error.HeldPromptNotPainted;
        try std.testing.expect(card < second);
        try std.testing.expectEqual(second + 1, third);
        // The escape shows as text instead of reaching the terminal (RULES S8).
        try std.testing.expectEqual(@as(?u16, third), try findGridRow(alloc, &physical, "[31mprompt"));
    }
}

test "a long list of held prompts shows its newest few and a count, so the card and the notices above it stay" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tall-held-prompts.log", .{ .read = true });
    defer file.close(std.testing.io);
    const rows: u16 = 40;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .cols = 80, .rows = rows, .content_bottom = rows - 4, .divider_top_row = rows - 3, .input_row = rows - 2 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    var physical = try vt_emulator.Grid.init(alloc, 80, rows);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(alloc);
    var offset: u64 = 0;
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const first = try readCoordinatorFrameBytes(alloc, file, &offset);
    defer alloc.free(first);
    try feedRewritePublicationFrame(alloc, &physical, &history, first);

    app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = try alloc.dupe(u8, "the waiting prompt"), .images = &.{}, .skill_display_spans = &.{} } };
    app.agent().submission.pending.?.phase = .adopted;
    _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = app.agent().submission.pending.?.draft.prompt }, true, &.{});
    const held_count = 45;
    for (0..held_count) |index| {
        const prompt = try alloc.print("held prompt {d:0>2}", .{index + 1});
        try app.agent().submission.held.append(alloc, .{ .turn_id = index + 2, .prompt = prompt, .images = &.{}, .skill_display_spans = &.{} });
    }
    try app.shell.writeNotice(alloc, &app.metrics, .{ .topic = "prompt", .tone = .@"error", .body = "64 prompts already wait behind one that has not started, so this one stays in the composer." }, true);

    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    const card = (try findGridRow(alloc, &physical, "┃ the waiting prompt")) orelse return error.PendingCardNotPainted;
    const notice = (try findGridRow(alloc, &physical, "64 prompts already wait")) orelse return error.NoticeNotPainted;
    const count_text = std.fmt.comptimePrint("┋ … {d} more queued", .{held_count - render_input.max_banner_messages});
    const count = (try findGridRow(alloc, &physical, count_text)) orelse return error.HeldCountNotPainted;
    const newest = (try findGridRow(alloc, &physical, "┋ held prompt 45")) orelse return error.HeldPromptNotPainted;
    try std.testing.expect(card < notice);
    try std.testing.expect(notice < count);
    try std.testing.expect(count < newest);
    // Only the newest few show: the oldest of them is right under the count.
    const oldest_shown = std.fmt.comptimePrint("┋ held prompt {d:0>2}", .{held_count - render_input.max_banner_messages + 1});
    try std.testing.expectEqual(@as(?u16, count + 1), try findGridRow(alloc, &physical, oldest_shown));
    try std.testing.expectEqual(@as(?u16, null), try findGridRow(alloc, &physical, "┋ held prompt 01"));
}

/// Shows `messages` as pending steering above the thinking row in the frame
/// that resets the terminal. The reset puts the shell's cursor back at 1,1,
/// as a resize or Ctrl+L does, while the transcript it reprints ends mid-row.
/// Returns that frame's rows.
const TranscriptTail = enum { turn_summary, user_prompt };

fn pendingSteeringRowsAfterReset(alloc: std.mem.Allocator, rows: u16, tail: TranscriptTail, messages: []const []const u8) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "pending-steering-reset.log", .{ .read = true });
    defer file.close(std.testing.io);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .cols = 80, .rows = rows, .content_bottom = rows - 4, .divider_top_row = rows - 3, .input_row = rows - 2 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("previous answer\n", 10), .unknown_raw);
    switch (tail) {
        .turn_summary => _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "  6m 25s (↑14 ↓30k)", .turn_summary),
        // The prompt that started the turn the steering joins.
        .user_prompt => {
            const prompt = try alloc.dupe(u8, "run the tests");
            defer alloc.free(prompt);
            _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = prompt }, true, &.{});
        },
    }
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    app.agent().stream.active = true;
    app.agent().worker.steering_messages = messages;
    defer app.agent().worker.steering_messages = &.{};
    app.shell.terminal_reset_pending = true;
    app.shell.cursor_row = app.shell.owned_top_row;
    app.shell.cursor_col = 1;
    app.shell.viewport_top_row = app.shell.owned_top_row;
    app.shell.invalidateTranscriptAnchor("reanchor_top_test");
    try @import("../../ui/shell_runtime.zig").requestRedraw(&app.shell, &app.metrics, .replay_viewport);
    try std.testing.expectEqual(@as(u16, 1), app.shell.cursor_col);
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.shell.terminal_reset_pending);
    return rewritePublicationText(alloc, app.shell.shadow_vt.?, "");
}

/// Sends "run the tests", paints it, runs `change`, and paints again.
/// Returns the screen a terminal shows after both frames.
fn sentMessageScreenAfter(alloc: std.mem.Allocator, comptime change: fn (*CoordinatorTestApp) anyerror!void) !vt_emulator.Grid {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "sent-message.log", .{ .read = true });
    defer file.close(std.testing.io);
    const rows: u16 = 12;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .cols = 80, .rows = rows, .content_bottom = rows - 4, .divider_top_row = rows - 3, .input_row = rows - 2 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    const prompt = try alloc.dupe(u8, "run the tests");
    defer alloc.free(prompt);
    _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = prompt }, true, &.{});
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    // The turn goes on as a live one does: an answer, its summary, and a
    // notice, each painted, so the prompt's rows are committed history.
    _ = try app.shell.streamAssistantChunk(alloc, &app.metrics, "  the tests pass\n");
    try flushTestTranscriptFrame(&app);
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "  0s (↑4 ↓5)\n", .turn_summary);
    try flushTestTranscriptFrame(&app);
    _ = try app.shell.appendSemanticNotice(alloc, .{ .topic = "settings", .tone = .neutral, .body = "saved" });
    try flushTestTranscriptFrame(&app);

    try change(&app);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    const bytes = try alloc.alloc(u8, @intCast(try file.length(std.testing.io)));
    defer alloc.free(bytes);
    _ = try file.readPositionalAll(std.testing.io, bytes, 0);
    var screen = try vt_emulator.Grid.init(alloc, 80, rows);
    errdefer screen.deinit();
    try screen.feed(bytes);
    return screen;
}

fn flushTestTranscriptFrame(app: *CoordinatorTestApp) !void {
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(app, app.agent());
}

/// The row whose first cell is the sent message's rail.
fn sentMessageRow(screen: *const vt_emulator.Grid) !u16 {
    var row: u16 = 1;
    while (row <= screen.rows) : (row += 1) {
        const cell = screen.cellAt(row, 1).?;
        if (cell.codepoint == '┃' and screen.cellAt(row, 3).?.codepoint == 'r') return row;
    }
    return error.TestExpectedSentMessage;
}

/// Every cell from the column after the rail to the column before the right
/// edge has `fill`, the rail's column keeps the terminal's background, and
/// the last column stays an empty plain cell.
fn expectSentMessageFill(screen: *const vt_emulator.Grid, fill: vt_emulator.Color) !void {
    const row = try sentMessageRow(screen);
    try std.testing.expect(screen.cellAt(row, 1).?.style.bg.eql(.default));
    var col: u16 = 2;
    while (col < screen.cols) : (col += 1) {
        try std.testing.expect(screen.cellAt(row, col).?.style.bg.eql(fill));
    }
    const gap = screen.cellAt(row, screen.cols).?;
    try std.testing.expect(gap.codepoint == ' ' and gap.style.eql(.{}));
}

test "a new terminal background on the same side repaints sent messages in its fill" {
    const alloc = std.testing.allocator;
    ui_render.setTruecolorSupport(true);
    ui_render.initTheme(false, .{ .r = 20, .g = 80, .b = 140 });
    ui_render.setMessageBackground(true);
    defer {
        ui_render.setMessageBackground(false);
        ui_render.initTheme(false, null);
    }
    const Change = struct {
        fn run(app: *CoordinatorTestApp) !void {
            try Runtime(CoordinatorTestApp).applyThemeUpdateWithOrigin(app, false, .{ .r = 60, .g = 20, .b = 20 }, false);
        }
    };
    var screen = try sentMessageScreenAfter(alloc, Change.run);
    defer screen.deinit();
    // The new background tinted 8% toward white, not the old one's 38;94;149.
    try expectSentMessageFill(&screen, .{ .rgb = .{ .r = 75, .g = 38, .b = 38 } });
}

test "a theme change to the other side repaints sent messages in its fill" {
    const alloc = std.testing.allocator;
    ui_render.setTruecolorSupport(true);
    ui_render.initTheme(false, .{ .r = 20, .g = 80, .b = 140 });
    ui_render.setMessageBackground(true);
    defer {
        ui_render.setMessageBackground(false);
        ui_render.initTheme(false, null);
    }
    const Change = struct {
        fn run(app: *CoordinatorTestApp) !void {
            try Runtime(CoordinatorTestApp).applyThemeUpdateWithOrigin(app, true, .{ .r = 255, .g = 255, .b = 255 }, false);
        }
    };
    var screen = try sentMessageScreenAfter(alloc, Change.run);
    defer screen.deinit();
    try expectSentMessageFill(&screen, .{ .rgb = .{ .r = 242, .g = 242, .b = 242 } });
    try std.testing.expect(screen.cellAt(try sentMessageRow(&screen), 1).?.style.fg.eql(.{ .indexed = 235 }));
}

test "turning the message background on repaints the sent messages on screen at once" {
    const alloc = std.testing.allocator;
    ui_render.setTruecolorSupport(false);
    ui_render.initTheme(false, .{ .r = 30, .g = 30, .b = 30 });
    defer {
        ui_render.setMessageBackground(false);
        ui_render.setTruecolorSupport(true);
        ui_render.initTheme(false, null);
    }
    const TurnOn = struct {
        fn run(app: *CoordinatorTestApp) !void {
            ui_render.setMessageBackground(true);
            try Runtime(CoordinatorTestApp).redrawTranscriptsInNewStyles(app, "test");
        }
    };
    var on = try sentMessageScreenAfter(alloc, TurnOn.run);
    defer on.deinit();
    try expectSentMessageFill(&on, .{ .indexed = 236 });

    const TurnOff = struct {
        fn run(app: *CoordinatorTestApp) !void {
            ui_render.setMessageBackground(false);
            try Runtime(CoordinatorTestApp).redrawTranscriptsInNewStyles(app, "test");
        }
    };
    ui_render.setMessageBackground(true);
    var off = try sentMessageScreenAfter(alloc, TurnOff.run);
    defer off.deinit();
    try expectSentMessageFill(&off, .default);
}

test "pending steering keeps every row above the thinking row after a terminal reset" {
    const alloc = std.testing.allocator;
    const activity_and_footer = "\n• Working\n\n┃\n\nrun /login · ask · test-model\n";
    // Two queued messages, stacked.
    const stacked = try pendingSteeringRowsAfterReset(alloc, 12, .turn_summary, &.{ "SKILL_3_OLDER", "SKILL_4_NEWER" });
    defer alloc.free(stacked);
    try std.testing.expectEqualStrings(
        "\n" ++
            "  6m 25s (↑14 ↓30k)\n" ++
            "\n" ++
            "┃ SKILL_3_OLDER\n" ++
            "\n" ++
            "┃ SKILL_4_NEWER\n" ++
            activity_and_footer,
        stacked,
    );
    // One message that wraps to two rows.
    const wrapped = try pendingSteeringRowsAfterReset(alloc, 12, .turn_summary, &.{"let's take it further though, and have astra implement it. have it be super careful, with lots of tests"});
    defer alloc.free(wrapped);
    try std.testing.expectEqualStrings(
        "previous answer\n" ++
            "\n" ++
            "  6m 25s (↑14 ↓30k)\n" ++
            "\n" ++
            "┃ let's take it further though, and have astra implement it. have it be super\n" ++
            "┃ careful, with lots of tests\n" ++
            activity_and_footer,
        wrapped,
    );
}

test "pending steering after a reset keeps every row when the turn's prompt ends the transcript" {
    const alloc = std.testing.allocator;
    const wrapped_message = "let's take it further though, and have astra implement it. have it be super careful, with lots of tests";
    const prompt_to_footer = "\n┃ run the tests\n\n";
    const activity_and_footer = "\n• Working\n\n┃\n\nrun /login · ask · test-model\n";
    const stacked_cards = "┃ SKILL_3_OLDER\n\n┃ SKILL_4_NEWER\n";
    const wrapped_card =
        "┃ let's take it further though, and have astra implement it. have it be super\n" ++
        "┃ careful, with lots of tests\n";
    const cases = [_]struct { rows: u16, messages: []const []const u8, expected: []const u8 }{
        // A full pane scrolls the transcript up to fit every card row.
        .{ .rows = 12, .messages = &.{ "SKILL_3_OLDER", "SKILL_4_NEWER" }, .expected = prompt_to_footer ++ stacked_cards ++ activity_and_footer },
        .{ .rows = 12, .messages = &.{wrapped_message}, .expected = "previous answer\n" ++ prompt_to_footer ++ wrapped_card ++ activity_and_footer },
        // A pane with room below the prompt: nothing scrolls.
        .{ .rows = 24, .messages = &.{ "SKILL_3_OLDER", "SKILL_4_NEWER" }, .expected = text_utils.repeat("previous answer\n", 10) ++ prompt_to_footer ++ stacked_cards ++ activity_and_footer ++ "\n\n" },
        .{ .rows = 24, .messages = &.{wrapped_message}, .expected = text_utils.repeat("previous answer\n", 10) ++ prompt_to_footer ++ wrapped_card ++ activity_and_footer ++ "\n\n\n" },
    };
    for (cases) |case| {
        const frame = try pendingSteeringRowsAfterReset(alloc, case.rows, .user_prompt, case.messages);
        defer alloc.free(frame);
        try std.testing.expectEqualStrings(case.expected, frame);
    }
}

test "pending steering on a full screen paints below the summary and leaves no fragment" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "pending-steering-full-screen.log", .{ .read = true });
    defer file.close(std.testing.io);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    var physical = try vt_emulator.Grid.init(alloc, 80, 24);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(alloc);
    var offset: u64 = 0;
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("previous answer\n", 60), .unknown_raw);
    const summary = "  6m 25s (↑14 ↓30k)";
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, summary, .turn_summary);
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const first = try readCoordinatorFrameBytes(alloc, file, &offset);
    defer alloc.free(first);
    try feedRewritePublicationFrame(alloc, &physical, &history, first);
    for (0..3) |_| _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expect(app.shell.cursor_col > 1);
    try std.testing.expect(app.shell.cursor_row >= app.shell.layout.content_bottom);

    const steering = "FULL_SCREEN_STEERING";
    app.agent().worker.steering_messages = &.{steering};
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    const steering_row = (try findGridRow(alloc, &physical, steering)) orelse return error.SteeringPreviewNotPainted;
    const summary_row = (try findGridRow(alloc, &physical, "6m 25s")) orelse return error.SummaryMissing;
    try std.testing.expectEqual(summary_row + 2, steering_row);
    try std.testing.expect(steering_row <= app.shell.layout.content_bottom);
    const preview = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(preview);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, preview, summary));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, preview, steering));

    app.agent().worker.steering_messages = &.{};
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    const cleared = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(cleared);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, cleared, summary));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, cleared, steering));
}

test "pending prompt taller than a near-empty transcript reaches scrollback through adoption" {
    // The short terminal leaves the preview no row below the flow endpoint.
    for ([_]struct { rows: u16, preview_tail: usize }{
        .{ .rows = 24, .preview_tail = 1 },
        .{ .rows = 7, .preview_tail = 0 },
    }) |case| try expectTallPendingPromptReachesScrollback(case.rows, case.preview_tail);
}

fn expectTallPendingPromptReachesScrollback(rows: u16, preview_tail: usize) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "pending-banner-paste.log", .{ .read = true });
    defer file.close(std.testing.io);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .cols = 80, .rows = rows, .content_bottom = rows - 4, .divider_top_row = rows - 3, .input_row = rows - 2 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    var physical = try vt_emulator.Grid.init(alloc, 80, rows);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(alloc);
    var offset: u64 = 0;
    const banner = "BANNER_ROW · Run /help for commands";
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, banner, .unknown_raw);
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const first = try readCoordinatorFrameBytes(alloc, file, &offset);
    defer alloc.free(first);
    try feedRewritePublicationFrame(alloc, &physical, &history, first);
    try std.testing.expectEqual(@as(u16, 1), app.shell.cursor_row);
    try std.testing.expect(app.shell.cursor_col > 1);

    const first_line = "FIRST_PROMPT_LINE";
    const last_line = "LAST_PROMPT_LINE";
    const prompt = first_line ++ "\n" ++ text_utils.repeat("PASTE_BODY\n", 60) ++ last_line;
    // Its clock starts at its Enter, as `installPendingSubmission` starts it, so its Working row takes a row.
    app.agent().submission.pending = .{
        .draft = .{
            .turn_id = 1,
            .prompt = try alloc.dupe(u8, prompt),
            .images = &.{},
            .skill_display_spans = &.{},
        },
        .clock = .start(1, io_mod.milliTimestamp()),
    };
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expectEqual(@as(usize, 1), app.pending_frame_commits);
    try std.testing.expect(app.shell.transcript_commit_state == .stable);
    const preview = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(preview);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, preview, banner));
    try std.testing.expectEqual(preview_tail, std.mem.count(u8, preview, last_line));

    app.agent().submission.pending.?.phase = .adopted;
    _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = app.agent().submission.pending.?.draft.prompt }, true, &.{});
    try std.testing.expect(try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset) > 0);
    const adopted = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(adopted);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, adopted, banner));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, adopted, first_line));
    try std.testing.expectEqual(@as(usize, 60), std.mem.count(u8, adopted, "PASTE_BODY"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, adopted, last_line));
    try std.testing.expect(std.mem.find(u8, adopted, banner).? < std.mem.find(u8, adopted, first_line).?);
}

test "pending prompt preview preserves blank bottom rows and canonical leading space" {
    const alloc = std.testing.allocator;
    const TestApp = struct {
        alloc: std.mem.Allocator,
        main_agent: struct {
            submission: @import("../session/submission_state.zig").State,
        },

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app = TestApp{
        .alloc = alloc,
        .main_agent = .{ .submission = .{ .pending = .{ .draft = .{
            .turn_id = 1,
            .prompt = try alloc.dupe(u8, text_utils.repeat("line\n", 30)),
            .images = &.{},
            .skill_display_spans = &.{},
        } } } },
    };
    defer app.agent().submission.pending.?.deinit(alloc);
    // Rows at or near the content bottom keep the canonical separator; the
    // frame scrolls to reserve it, so only unscrolled rows check the paint row.
    const cases = [_]struct { row: u16, col: u16, advance: u16, unscrolled: bool }{
        .{ .row = 20, .col = 1, .advance = 0, .unscrolled = true },
        .{ .row = 8, .col = 47, .advance = 2, .unscrolled = true },
        .{ .row = 19, .col = 47, .advance = 2, .unscrolled = false },
        .{ .row = 20, .col = 47, .advance = 2, .unscrolled = false },
        .{ .row = 24, .col = 47, .advance = 2, .unscrolled = false },
    };
    for (cases) |case| {
        var shell = transcript_runtime.TranscriptRuntime{
            .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 },
            .cursor_row = case.row,
            .cursor_col = case.col,
        };
        defer shell.deinit(alloc);
        var card = (try buildPendingCardProjection(TestApp, &app, &shell, null)).?;
        defer card.deinit(alloc);
        try std.testing.expectEqual(case.advance, card.leading_advance_rows);
        try std.testing.expect(!card.overlaps_flow_endpoint(case.col));
        if (!case.unscrolled) continue;
        const context = PendingCardPaintContext.init(card, .{ .top = 1, .bottom = 20, .owner = .transcript }, case.row, false).?;
        try std.testing.expectEqual(case.row + case.advance, context.row);
        try std.testing.expect(context.max_rows > 0);
    }
}

test "pending prompt uses the canonical user turn boundary" {
    try std.testing.expectEqual(@as(u16, 2), pendingCardLeadingAdvanceRows(47));
    try std.testing.expectEqual(@as(u16, 0), pendingCardLeadingAdvanceRows(1));
}

test "pending prompt painting fits the solved transcript band" {
    const card: PendingCardProjection = .{
        .bytes = @constCast("first\r\nsecond\r\nlast"),
        .paint_row_count = 3,
        .row_count = 5,
        .leading_advance_rows = 2,
    };
    const clipped = PendingCardPaintContext.init(card, .{
        .top = 1,
        .bottom = 3,
        .owner = .transcript,
    }, null, true).?;
    try std.testing.expectEqual(@as(u16, 1), clipped.row);
    try std.testing.expectEqual(@as(u16, 2), clipped.max_rows);
    try std.testing.expectEqualStrings("second\r\nlast", clipped.bytes);

    const tiny = PendingCardPaintContext.init(card, .{
        .top = 1,
        .bottom = 1,
        .owner = .transcript,
    }, null, false).?;
    try std.testing.expectEqual(@as(u16, 1), tiny.max_rows);
    try std.testing.expectEqualStrings("last", tiny.bytes);
    try std.testing.expect(PendingCardPaintContext.init(
        card,
        .empty(.transcript),
        null,
        true,
    ) == null);

    const following = PendingCardPaintContext.init(card, .{
        .top = 1,
        .bottom = 8,
        .owner = .transcript,
    }, 3, true).?;
    try std.testing.expectEqual(@as(u16, 5), following.row);
    try std.testing.expectEqual(@as(u16, 3), following.max_rows);
    try std.testing.expectEqualStrings(card.bytes, following.bytes);

    // On the band's last row the card would sit right on the activity row.
    try std.testing.expect(PendingCardPaintContext.init(card, .{
        .top = 1,
        .bottom = 8,
        .owner = .transcript,
    }, 6, true) == null);
    const last_row = PendingCardPaintContext.init(card, .{
        .top = 1,
        .bottom = 8,
        .owner = .transcript,
    }, 6, false).?;
    try std.testing.expectEqual(@as(u16, 8), last_row.row);
    try std.testing.expectEqual(@as(u16, 1), last_row.max_rows);
    try std.testing.expectEqualStrings("last", last_row.bytes);
}

test "assistant tail writability changes remain traceable" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "assistant-tail.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "scroll");

    var runtime = transcript_runtime.TranscriptRuntime{};
    set_transcript_assistant_tail_writable(&runtime, false);
    set_transcript_assistant_tail_writable(&runtime, true);
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer trace_file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 4096);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(
        u8,
        trace,
        "assistant tail writability changed writable=false",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        trace,
        "assistant tail writability changed writable=true",
    ) != null);
}

test "core.app_render_runtime fixed point retry resumes after acknowledged release" {
    var first_ctx = FixedPointTestContext{ .inline_advance_rows = 3 };
    const first = try solveFixedPointForTest(&first_ctx, fixedPointTestInput(12, 5, 1, 3, .transcript));
    var shell = transcript_runtime.TranscriptRuntime{
        .layout = fixedPointTestInput(12, 5, 1, 3, .transcript).terminal,
        .owned_top_row = 5,
        .viewport_top_row = 5,
    };
    defer shell.deinit(std.testing.allocator);
    try first.scroll_plan.validate(shell.layout.rows);
    shell.ackPreservedRowReleaseAssumeValid(first.scroll_plan, first.scroll_plan.terminal_scroll_rows);

    var retry_ctx = FixedPointTestContext{};
    const retry = try solveFixedPointForTest(&retry_ctx, fixedPointTestInput(12, shell.owned_top_row, 1, 3, .transcript));

    try std.testing.expectEqual(@as(u16, 1), shell.owned_top_row);
    try std.testing.expectEqual(@as(u16, 0), retry.scroll_plan.preserved_release_rows);
    try std.testing.expectEqual(@as(u16, 0), retry.scroll_plan.terminal_scroll_rows);
}

test "core.app_render_runtime fixed point shrink acknowledgment resumes from normalized ownership" {
    var first_ctx = FixedPointTestContext{};
    const first = try solveFixedPointForTest(&first_ctx, fixedPointTestInput(5, 9, 0, 5, .transcript));
    var shell = transcript_runtime.TranscriptRuntime{
        .layout = fixedPointTestInput(5, 9, 0, 5, .transcript).terminal,
        .owned_top_row = 9,
        .viewport_top_row = 9,
    };
    defer shell.deinit(std.testing.allocator);
    try first.scroll_plan.validate(shell.layout.rows);
    shell.ackPreservedRowReleaseAssumeValid(first.scroll_plan, 2);

    var retry_ctx = FixedPointTestContext{};
    const retry = try solveFixedPointForTest(&retry_ctx, fixedPointTestInput(5, shell.owned_top_row, 0, 5, .transcript));

    try std.testing.expectEqual(@as(u16, 3), shell.owned_top_row);
    try std.testing.expectEqual(@as(u16, 2), retry.scroll_plan.preserved_release_rows);
    try std.testing.expectEqual(@as(u16, 1), retry.scroll_plan.post_scroll_owned_top);
}

test "core.app_render_runtime gives all transient activity the turn-summary footer gap" {
    var shell = transcript_runtime.TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);

    const inactive = surface_frame.SurfaceFooterMeasurement{};
    try std.testing.expectEqual(@as(?render_engine.paint_plan.LiveBand, null), liveBandFromMeasurement(&shell, &inactive));

    const active = surface_frame.SurfaceFooterMeasurement{
        .live_row = .{ .kind = .turn, .label = "thinking" },
    };
    const band = liveBandFromMeasurement(&shell, &active) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 1), band.gap_below);
}

test "core.app_render_runtime liveBandFromMeasurement handles boundary widths and tones" {
    var shell = transcript_runtime.TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    const tones = [_]activity_runtime.ActivityProjection.Tone{ .thinking, .warning, .danger };
    const labels = [_][]const u8{ "", "Working", "A very long status label that wraps across narrow terminal columns repeatedly" };
    for ([_]u16{ 0, 1, 2, 10, 80, std.math.maxInt(u16) }) |cols| {
        shell.layout = .{ .rows = 24, .cols = cols, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 };
        const none = surface_frame.SurfaceFooterMeasurement{};
        try std.testing.expectEqual(@as(?render_engine.paint_plan.LiveBand, null), liveBandFromMeasurement(&shell, &none));
        for (tones) |tone| for (labels) |label| {
            const active = surface_frame.SurfaceFooterMeasurement{ .live_row = .{ .kind = if (tone == .thinking) .turn else .status, .label = label, .tone = tone, .max_rows = if (tone == .thinking) 1 else render_input.max_static_status_activity_rows } };
            const band = liveBandFromMeasurement(&shell, &active) orelse return error.TestUnexpectedResult;
            try std.testing.expect(band.row_count >= 1 and band.gap_below == 1);
        };
    }
}

test "core.app_render_runtime rejects prepared transcript outside final plan band" {
    const plan = render_engine.paint_plan.PaintPlan{
        .layout = .{
            .rows = 45,
            .cols = 168,
            .content_bottom = 41,
            .divider_top_row = 42,
            .input_row = 43,
        },
        .viewport = .{
            .top_row = 1,
            .bottom_row = 39,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 40,
            .last_visible_row = 39,
        },
        .footer = .{
            .top = 42,
            .top_divider = 42,
            .banner = 42,
            .banner_active = false,
            .input_base = 43,
            .picker_divider = 44,
            .picker_start = 45,
            .bottom_divider = 44,
            .hint = 45,
            .total_rows = 4,
        },
        .activity = .{ .row = 41, .gap_above = 1 },
        .preserved_band = render_engine.paint_plan.FrameBand.empty(.preserved_shell),
        .transcript_band = .{ .top = 1, .bottom = 39, .owner = .transcript },
        .activity_band = .{ .top = 41, .bottom = 41, .owner = .activity },
        .footer_band = .{ .top = 42, .bottom = 45, .owner = .footer },
        .invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = 43, .col = 3, .visible = true },
    };
    const prepared = transcript_painter.PreparedTranscriptSurfacePaint{
        .selection = .{
            .top_row = 1,
            .bottom_row = 41,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 40,
            .last_visible_row = 41,
        },
    };

    try std.testing.expectError(error.InvalidPaintPlan, validatePreparedTranscriptFitsPlan(&prepared, plan));
}

noinline fn shouldResetPhysicalTerminal(
    alternate_screen_active: bool,
    main_reset_pending: bool,
) bool {
    return !alternate_screen_active and main_reset_pending;
}

test "core.app_render_runtime alternate presentation cannot reset primary scrollback" {
    try std.testing.expect(!shouldResetPhysicalTerminal(true, true));
    try std.testing.expect(!shouldResetPhysicalTerminal(true, false));
    try std.testing.expect(!shouldResetPhysicalTerminal(false, false));
    try std.testing.expect(shouldResetPhysicalTerminal(false, true));
}

const CoordinatorFault = enum {
    committed,
    preparation_error,
    input_pending,
    terminal_partial_write,
    shadow_feed_failed,
};

const BufferedInputCheckpointTestApp = struct {
    const PollState = struct {
        readable: bool = false,

        fn closed(_: PollState) bool {
            return false;
        }
    };

    const Terminal = struct {
        fn peekInput(_: *Terminal) !PollState {
            return .{};
        }
    };

    terminal: Terminal = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
};

test "transcript checkpoint sees input retained above an empty terminal" {
    var app = BufferedInputCheckpointTestApp{};
    app.terminal_input_runtime.terminal_theme_monitor.start();
    _ = app.terminal_input_runtime.terminal_theme_monitor.feed(0x1b, 0);
    var checkpoint = Runtime(BufferedInputCheckpointTestApp).transcriptBuildCheckpoint(&app).?;

    try std.testing.expectError(error.InputPending, build_checkpoint.poll(&checkpoint));
}

const WakeKeepingTestApp = struct {
    terminal: shell_runtime.TerminalState = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
};

test "the transcript's input check leaves a resize wake for the event loop" {
    if (comptime @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (stdin_pipe) |fd| {
        _ = std.c.close(fd);
    };
    const wake_pipe = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (wake_pipe) |fd| {
        _ = std.c.close(fd);
    };
    const wake = [_]u8{1};
    try std.testing.expectEqual(@as(isize, 1), std.c.write(wake_pipe[1], &wake, 1));
    var app = WakeKeepingTestApp{ .terminal = .{ .stdin_fd = stdin_pipe[0], .resize_wake_pipe = wake_pipe } };

    try std.testing.expect(!Runtime(WakeKeepingTestApp).transcriptInputPending(&app));

    var fds = [_]std.posix.pollfd{.{ .fd = wake_pipe[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 0));
}

const CoordinatorFaultTestApp = struct {
    main_agent: struct {} = .{},
    alloc: std.mem.Allocator = std.testing.allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    shell: struct {
        terminal_dimensions_invalid: bool = false,
        terminal_reset_pending: bool = false,
        resize_history_row_delta: ?i32 = null,
        pending_resize_observation: ?transcript_runtime.ResizeObservation = null,
        layout: struct {
            rows: u16 = 24,
            cols: u16 = 80,
        } = .{},
        render_requests: render_request.RenderRequestState = .{},
    } = .{},
    fault: CoordinatorFault = .committed,
    attempts: usize = 0,
    injected_reason: ?render_request.Reason = null,
    inject_animation_reset: bool = false,
    animation_visible: bool = false,
    notification_flushes: usize = 0,
    file_picker_receipt: ?input_completion_runtime.FilePickerReceipt = null,
    approval_screen: interaction_state.ApprovalScreenState = .{},
    approval_receipt: ?interaction_state.ApprovalScreenCommit = null,
    last_snapshot: ?render_request.AttemptSnapshot = null,

    pub fn flushNotifications(self: *CoordinatorFaultTestApp) void {
        self.notification_flushes += 1;
    }

    pub fn renderFrameAttemptForTest(
        self: *CoordinatorFaultTestApp,
        snapshot: render_request.AttemptSnapshot,
    ) !FrameAttemptResult {
        self.attempts += 1;
        self.last_snapshot = snapshot;
        if (self.injected_reason) |reason| {
            self.shell.render_requests.request(reason);
        }
        if (self.inject_animation_reset) {
            self.shell.render_requests.requestAnimationReset();
        }

        return switch (self.fault) {
            .committed => blk: {
                self.shell.terminal_reset_pending = false;
                break :blk .{
                    .shadow_state = .committed,
                    .animation_visible = self.animation_visible,
                    .file_picker_receipt = self.file_picker_receipt,
                    .approval_receipt = self.approval_receipt,
                };
            },
            .preparation_error => error.TestPreparationFailure,
            .input_pending => error.InputPending,
            .terminal_partial_write => .{
                .shadow_state = .terminal_partial_write,
                .animation_visible = self.animation_visible,
            },
            .shadow_feed_failed => .{
                .shadow_state = .shadow_feed_failed,
                .animation_visible = self.animation_visible,
            },
        };
    }
    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "file picker receipt aborts preserve authority and uncertain writes revoke it" {
    const state_mod = @import("../input/file_completion_state.zig");
    const alloc = std.testing.allocator;
    for ([_]CoordinatorFault{ .preparation_error, .input_pending, .terminal_partial_write, .shadow_feed_failed }) |fault| {
        var app: CoordinatorFaultTestApp = .{};
        defer app.input_runtime.deinit(alloc);
        try app.input_runtime.textReplacementState().replace(alloc, "@file");
        const picker = &app.input_runtime.picker;
        _ = picker.draft.file_completion.reconcile(picker.activeFilePickerQuery(&app.input_runtime.edit_state), 0, true);
        const values = [_]file_index.SearchResult{.{ .path = "file.txt", .kind = .file, .matched_spans = &.{} }};
        picker.draft.file_completion.stage(alloc, .{}, .ready, try state_mod.Rows.copy(alloc, &values));
        app.file_picker_receipt = picker.draft.file_completion.view(0, 0).receipt;
        app.shell.render_requests.request(.footer);
        try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
        try std.testing.expect(picker.draft.file_completion.selected(0) != null);
        picker.draft.file_completion.stage(alloc, .{}, .ready, try state_mod.Rows.copy(alloc, &values));
        app.file_picker_receipt = picker.draft.file_completion.view(0, 0).receipt;
        app.fault = fault;
        app.shell.render_requests.request(.footer);
        if (fault == .preparation_error) {
            try std.testing.expectError(error.TestPreparationFailure, Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent()));
        } else try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
        try std.testing.expect(picker.draft.file_completion.prepared != null);
        try std.testing.expectEqual(fault == .preparation_error or fault == .input_pending, picker.draft.file_completion.selected(0) != null);
        app.fault = .committed;
        try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
        try std.testing.expect(picker.draft.file_completion.prepared == null);
        try std.testing.expectEqualStrings("file.txt", picker.draft.file_completion.selected(0).?.path);
    }
}

fn approvalCommitForTest(request_id: u64) interaction_state.ApprovalScreenCommit {
    return .{
        .request_id = request_id,
        .rows = 24,
        .cols = 80,
        .identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = false,
        .document_scrollable = false,
        .choice_index = 0,
        .choice_labels_whole = @splat(true),
    };
}

test "an approval stays shown only until a frame that does not show it reaches the terminal" {
    for ([_]CoordinatorFault{ .committed, .preparation_error, .input_pending, .terminal_partial_write, .shadow_feed_failed }) |fault| {
        var app: CoordinatorFaultTestApp = .{};
        app.approval_receipt = approvalCommitForTest(7);
        app.shell.render_requests.request(.modal);
        try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
        try std.testing.expectEqual(@as(u64, 7), app.approval_screen.screen_commit.?.request_id);

        app.approval_receipt = null;
        app.fault = fault;
        app.shell.render_requests.request(.footer);
        if (fault == .preparation_error) {
            try std.testing.expectError(error.TestPreparationFailure, Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent()));
        } else try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
        try std.testing.expectEqual(fault == .input_pending, app.approval_screen.screen_commit != null);
    }
}

test "core.app_render_runtime requested-frame flush skips absent and blocked work" {
    var app = CoordinatorFaultTestApp{};

    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.attempts);

    app.shell.render_requests.request(.footer);
    app.shell.terminal_dimensions_invalid = true;
    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.attempts);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.shell.terminal_dimensions_invalid = false;
    app.shell.render_requests.observeResizeSignal(100, 80);
    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.attempts);
    try std.testing.expect(app.shell.render_requests.blocksFrameCommit());
}

test "core.app_render_runtime requested-frame flush commits one coalesced snapshot" {
    var app = CoordinatorFaultTestApp{};
    app.shell.render_requests.request(.first_frame);
    app.shell.render_requests.request(.footer);
    app.shell.render_requests.request(.modal);

    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.attempts);
    try std.testing.expectEqual(@as(usize, 3), app.last_snapshot.?.reasons.count());
    try std.testing.expect(!app.shell.render_requests.hasPending());
}

test "core.app_render_runtime flushes notifications only after a committed frame" {
    for ([_]CoordinatorFault{ .terminal_partial_write, .shadow_feed_failed }) |fault| {
        var app = CoordinatorFaultTestApp{ .fault = fault };
        app.shell.render_requests.request(.notification);

        try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
        try std.testing.expectEqual(@as(usize, 0), app.notification_flushes);
        try std.testing.expect(app.shell.render_requests.hasReason(.notification));

        app.fault = .committed;
        try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
        try std.testing.expectEqual(@as(usize, 1), app.notification_flushes);
        try std.testing.expect(!app.shell.render_requests.hasReason(.notification));
    }
}

test "core.app_render_runtime requested-frame flush preserves work injected during commit" {
    var app = CoordinatorFaultTestApp{
        .injected_reason = .modal,
    };
    app.shell.render_requests.request(.footer);

    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.attempts);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "core.app_render_runtime requested-frame flush restores preparation errors" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var app = CoordinatorFaultTestApp{
        .fault = .preparation_error,
        .injected_reason = .modal,
    };
    app.shell.render_requests.request(.footer);
    app.shell.render_requests.requestInvalidation(.{
        .reason = .external_clear,
        .top = 3,
        .bottom = 4,
    });

    try std.testing.expectError(
        error.TestPreparationFailure,
        Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent()),
    );

    var render_events: [8]diagnostics.RenderEvent = undefined;
    const render_event_count = diagnostics.snapshotRenderEvents(&render_events);
    var found_frame_error = false;
    for (render_events[0..render_event_count]) |*event| {
        if (std.mem.startsWith(u8, event.detail(), "frame_error err=TestPreparationFailure")) {
            found_frame_error = true;
        }
    }
    try std.testing.expect(found_frame_error);

    try std.testing.expectEqual(@as(usize, 1), app.attempts);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
    try std.testing.expect(app.shell.render_requests.hasReason(.external_damage));
    try std.testing.expectEqual(
        @as(u8, 1),
        app.shell.render_requests.pendingInvalidations().len,
    );
}

test "core.app_render_runtime requested-frame flush restores input-interrupted work" {
    var app = CoordinatorFaultTestApp{ .fault = .input_pending };
    app.shell.render_requests.request(.modal);

    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.attempts);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));

    app.fault = .committed;
    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 2), app.attempts);
    try std.testing.expect(!app.shell.render_requests.hasPending());
}

test "core.app_render_runtime requested-frame flush restores terminal recovery outcomes" {
    for ([_]CoordinatorFault{ .terminal_partial_write, .shadow_feed_failed }) |fault| {
        var app = CoordinatorFaultTestApp{
            .fault = fault,
            .injected_reason = .modal,
        };
        app.shell.render_requests.request(.transcript);
        app.shell.render_requests.requestInvalidation(.{
            .reason = .partial_write,
            .top = 2,
            .bottom = 5,
        });

        try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

        try std.testing.expectEqual(@as(usize, 1), app.attempts);
        try std.testing.expect(app.shell.render_requests.hasReason(.transcript));
        try std.testing.expect(app.shell.render_requests.hasReason(.modal));
        try std.testing.expect(app.shell.render_requests.hasReason(.external_damage));
        try std.testing.expectEqual(
            @as(u8, 1),
            app.shell.render_requests.pendingInvalidations().len,
        );
    }
}

test "core.app_render_runtime failed resize reset accepts only the superseding reset commit" {
    // A settled resize queued this reset: the reflow it owed is handed to
    // the reset, which stays queued until its frame commits.
    var app = CoordinatorFaultTestApp{ .fault = .terminal_partial_write };
    app.shell.pending_resize_observation = .{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        },
        .apply_after_ms = 100,
        .expected_row = 13,
        .result = .{ .measured = 7 },
        .phase = .reset_queued,
    };
    app.shell.resize_history_row_delta = 7;
    app.shell.terminal_reset_pending = true;
    app.shell.render_requests.request(.resize);

    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(app.shell.terminal_reset_pending);
    try std.testing.expectEqual(@as(?i32, 7), app.shell.resize_history_row_delta);
    try std.testing.expect(app.shell.pending_resize_observation != null);
    try std.testing.expect(!shell_runtime.resizeLifecycleIdle(&app.shell));
    try std.testing.expect(app.shell.render_requests.hasReason(.resize));

    app.shell.render_requests.observeResizeSignal(200, 80);
    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.attempts);
    try std.testing.expect(app.shell.terminal_reset_pending);
    try std.testing.expectEqual(@as(?i32, 7), app.shell.resize_history_row_delta);

    app.shell.pending_resize_observation = .{
        .layout = .{
            .rows = 40,
            .cols = 120,
            .content_bottom = 36,
            .divider_top_row = 37,
            .input_row = 38,
        },
        .apply_after_ms = 280,
        .expected_row = 16,
        .result = .{ .measured = 3 },
        .phase = .reset_queued,
    };
    app.shell.resize_history_row_delta = 3;
    app.shell.render_requests.completeResizeGeometry(false);
    app.fault = .committed;
    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 2), app.attempts);
    try std.testing.expect(!app.shell.terminal_reset_pending);
    try std.testing.expectEqual(
        @as(?transcript_runtime.ResizeObservation, null),
        app.shell.pending_resize_observation,
    );
    try std.testing.expectEqual(@as(?i32, null), app.shell.resize_history_row_delta);
    try std.testing.expect(!app.shell.render_requests.resizeLifecyclePending());
}

test "core.app_render_runtime awaiting resize observation blocks every flush caller" {
    var app = CoordinatorFaultTestApp{};
    app.shell.pending_resize_observation = .{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        },
        .apply_after_ms = 100,
        .expected_row = 13,
        .result = .awaiting,
        .phase = .live,
    };
    app.shell.render_requests.request(.footer);

    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 0), app.attempts);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.shell.pending_resize_observation.?.result = .unavailable;
    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.attempts);
}

test "core.app_render_runtime committed resize light blocks intervening frames" {
    var app = CoordinatorFaultTestApp{};
    app.shell.render_requests.completeResizeGeometry(true);
    app.shell.pending_resize_observation = .{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        },
        .apply_after_ms = 100,
        .expected_row = 13,
        .result = .{ .measured = 3 },
        .phase = .live,
    };
    app.shell.resize_history_row_delta = 3;
    app.shell.render_requests.request(.resize);

    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.attempts);
    try std.testing.expectEqual(
        transcript_runtime.ResizeObservationPhase.settle_pending,
        app.shell.pending_resize_observation.?.phase,
    );
    try std.testing.expectEqual(@as(?i32, null), app.shell.resize_history_row_delta);

    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.attempts);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "core.app_render_runtime animation retries the captured phase after every failure outcome" {
    for ([_]CoordinatorFault{
        .preparation_error,
        .terminal_partial_write,
        .shadow_feed_failed,
    }) |fault| {
        var app = CoordinatorFaultTestApp{
            .fault = fault,
            .animation_visible = true,
        };
        app.shell.render_requests.animation_visible = true;
        app.shell.render_requests.animation_next_deadline_ms = 100;
        try std.testing.expect(app.shell.render_requests.requestAnimationDue(100));

        if (fault == .preparation_error) {
            try std.testing.expectError(
                error.TestPreparationFailure,
                Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent()),
            );
        } else {
            try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
        }
        const failed_candidate = app.last_snapshot.?.animation_candidate.?;

        try std.testing.expectEqual(
            @as(i16, -8),
            app.shell.render_requests.visibleAnimationPhase(),
        );
        try std.testing.expectEqual(
            @as(i64, 100),
            app.shell.render_requests.animation_next_deadline_ms,
        );

        app.fault = .committed;
        try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
        const retry_candidate = app.last_snapshot.?.animation_candidate.?;

        try std.testing.expectEqual(failed_candidate.generation, retry_candidate.generation);
        try std.testing.expectEqual(failed_candidate.phase, retry_candidate.phase);
        try std.testing.expectEqual(
            retry_candidate.phase,
            app.shell.render_requests.visibleAnimationPhase(),
        );
        try std.testing.expect(app.shell.render_requests.animation_next_deadline_ms > 100);
    }
}

test "core.app_render_runtime animation retry stays ahead of a newer fact" {
    var app = CoordinatorFaultTestApp{
        .fault = .terminal_partial_write,
        .inject_animation_reset = true,
        .animation_visible = true,
    };
    app.shell.render_requests.animation_visible = true;
    app.shell.render_requests.animation_next_deadline_ms = 100;
    try std.testing.expect(app.shell.render_requests.requestAnimationDue(100));

    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
    const failed_candidate = app.last_snapshot.?.animation_candidate.?;
    try std.testing.expectEqual(
        @as(i16, -8),
        app.shell.render_requests.visibleAnimationPhase(),
    );

    app.fault = .committed;
    app.inject_animation_reset = false;
    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
    const retry_candidate = app.last_snapshot.?.animation_candidate.?;
    try std.testing.expectEqual(failed_candidate.generation, retry_candidate.generation);
    try std.testing.expect(app.shell.render_requests.hasReason(.animation));

    try Runtime(CoordinatorFaultTestApp).flushRequestedFrame(&app, (&app).agent());
    const newer_candidate = app.last_snapshot.?.animation_candidate.?;
    try std.testing.expect(newer_candidate.generation > retry_candidate.generation);
    try std.testing.expectEqual(
        newer_candidate.phase,
        app.shell.render_requests.visibleAnimationPhase(),
    );
    try std.testing.expect(!app.shell.render_requests.hasPending());
}

const CoordinatorTestWorker = struct {
    submitted_permission: ?types.ToolPermissionDecision = null,
    cancel_requested: bool = false,
    cancel_continues_turn: bool = false,
    steering_messages: []const []const u8 = &.{},
    pending_feedback: []const []const u8 = &.{},
    waits_for_boundary: bool = false,
    compaction: @import("../output/compaction_activity.zig").State = .{},

    pub fn compactionActivitySnapshot(self: *const @This()) @import("../output/compaction_activity.zig").Snapshot {
        return self.compaction.snapshot;
    }

    pub fn snapshotSteeringPresentation(
        self: *const @This(),
        alloc: std.mem.Allocator,
    ) !@import("../agent/worker_runtime.zig").SteeringPresentationSnapshot {
        var snapshot: @import("../agent/worker_runtime.zig").SteeringPresentationSnapshot = .{};
        errdefer snapshot.deinit(alloc);
        snapshot.waits_for_boundary = self.waits_for_boundary;
        if (self.steering_messages.len > 0) {
            snapshot.messages = try alloc.alloc([]u8, self.steering_messages.len);
            for (snapshot.messages) |*message| message.* = &.{};
            for (self.steering_messages, 0..) |message, index| {
                snapshot.messages[index] = try alloc.dupe(u8, message);
            }
        }
        if (self.pending_feedback.len > 0) {
            snapshot.pending_feedback = try alloc.alloc([]u8, self.pending_feedback.len);
            for (snapshot.pending_feedback) |*message| message.* = &.{};
            for (self.pending_feedback, 0..) |message, index| {
                snapshot.pending_feedback[index] = try alloc.dupe(u8, message);
            }
        }
        return snapshot;
    }

    pub fn isCancelRequested(self: *const @This()) bool {
        return self.cancel_requested;
    }

    pub fn cancellationStopsTurn(self: *const @This()) bool {
        return self.cancel_requested and !self.cancel_continues_turn;
    }

    pub fn submitPermissionResponse(
        self: *@This(),
        _: u64,
        response: permission_request.OwnedPermissionResponse,
    ) @import("../agent/worker_runtime.zig").PermissionSubmissionResult {
        var owned = response;
        defer owned.deinit();
        self.submitted_permission = owned.decision;
        return .accepted;
    }
};

const CoordinatorTestUpgrader = struct {
    fn statusLabel(_: *@This(), _: []u8) []const u8 {
        return "";
    }
};

const CoordinatorTestPacer = struct {
    pending: bool = false,
    completed_token_progress: ?types.TurnTokenProgress = null,
    completed_turn_started_ms: ?i64 = null,
    real: ?assistant_pacer.AssistantPacer = null,

    fn hasCompletedAssistantPresentationTail(self: *const CoordinatorTestPacer) bool {
        if (self.real) |*p| return p.hasCompletedAssistantPresentationTail();
        return self.completed_token_progress != null;
    }

    fn hasPending(self: *const CoordinatorTestPacer) bool {
        if (self.real) |*p| return p.hasPending();
        return self.pending;
    }

    fn completedAssistantPresentationTokenProgress(self: *const CoordinatorTestPacer) ?types.TurnTokenProgress {
        if (self.real) |*p| return p.completedAssistantPresentationTokenProgress();
        return self.completed_token_progress;
    }

    pub fn completedAssistantPresentationStartedMs(self: *const CoordinatorTestPacer) ?i64 {
        if (self.real) |*p| return p.completedAssistantPresentationStartedMs();
        return self.completed_turn_started_ms;
    }

    pub fn takeDeferredSaveFailure(self: *CoordinatorTestPacer) ?anyerror {
        if (self.real) |*p| return p.takeDeferredSaveFailure();
        return null;
    }

    pub fn retintForTheme(self: *CoordinatorTestPacer, alloc: std.mem.Allocator, from: shared_theme.Theme, to: shared_theme.Theme) !void {
        if (self.real) |*p| try p.retintForTheme(alloc, from, to);
    }
};

const coordinator_test_slash_specs = [_]command_specs.SlashSpec{.{
    .kind = .help,
    .command = "/help",
    .help_entry = "/help",
    .completion_description = "show available slash commands",
    .presentation_category = .general,
}};
const coordinator_test_slash_registry = command_specs.SlashRegistry.fromSpecs(coordinator_test_slash_specs[0..]);

const CoordinatorTestTerminalClient = struct {
    snapshot_count: usize = 0,
    source_running: bool = false,
};

const CoordinatorTestApp = struct {
    alloc: std.mem.Allocator,
    terminal: shell_runtime.TerminalState = .{},
    /// The pipe whose read end `init` makes the terminal's stdin, so no test
    /// reads the test process's own: at end of file it always reads as input
    /// waiting, and a frame stopped before it drew. No end is
    /// written, so the terminal stays idle; `deinit` closes both.
    idle_input: [2]std.posix.fd_t = .{ -1, -1 },
    shell: transcript_runtime.TranscriptRuntime,
    metrics: types.Metrics = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
    approval_screen: interaction_state.ApprovalScreenState = .{},
    selected_model: std.ArrayList(u8) = .empty,
    workspace_root: []const u8 = "",
    workspace_identity: statusline_identity.Runtime = .{},
    pacer: CoordinatorTestPacer = .{},
    auth: auth_runtime.Runtime = .{},
    main_agent: struct {
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        effort: types.ReasoningEffort = .auto,
        total_input_tokens: u64 = 0,
        approval_prompt: approval_prompt.ApprovalPrompt = .{},
        question_prompt: question_prompt.QuestionPrompt = .{},
        submission: @import("../session/submission_state.zig").State = .{},
        session_persistence: app_session_runtime.Persistence = .{},
        worker: CoordinatorTestWorker = .{},
        stream: types.StreamState = .{},
    } = .{},
    skills: skill_runtime.Runtime = .{},
    model_cache: model_cache_runtime.Runtime = model_cache_runtime.Runtime.init(std.testing.allocator, "/v1/models"),
    model_cache_loading: bool = false,
    fast_mode: bool = false,
    fast_mode_model_bound: bool = true,
    hidden_fast_mode: bool = false,
    statusline_context: bool = false,
    intrinsic_fast_model: ?[]const u8 = null,
    gateway_metadata_model: ?[]const u8 = null,
    gateway_metadata: model_capabilities.GatewayMetadata = .{},
    permission_state: app_permission_runtime.State = .{},
    upgrader: CoordinatorTestUpgrader = .{},
    terminal_client: CoordinatorTestTerminalClient = .{},
    file_completion_values: []const file_index.SearchResult = &.{},
    file_completion_calls: usize = 0,
    capability_reads: usize = 0,
    pending_frame_commits: usize = 0,
    should_exit: bool = false,

    pub fn notePendingFrameCommitted(self: *CoordinatorTestApp, _: anytype) void {
        self.pending_frame_commits += 1;
    }

    pub fn slashRegistry(_: *const CoordinatorTestApp) command_specs.SlashRegistry {
        return coordinator_test_slash_registry;
    }

    /// `app` with an idle stdin of its own (`idle_input`). Every test builds
    /// its app here; `deinit` checks that.
    fn init(app: CoordinatorTestApp) !CoordinatorTestApp {
        var opened = app;
        if (comptime @import("builtin").target.os.tag == .wasi) return opened;
        opened.idle_input = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        opened.terminal.stdin_fd = opened.idle_input[0];
        return opened;
    }

    fn deinit(self: *CoordinatorTestApp) void {
        if (comptime @import("builtin").target.os.tag != .wasi) {
            std.debug.assert(self.idle_input[0] >= 0 and self.terminal.stdin_fd == self.idle_input[0]);
        }
        for (self.idle_input) |fd| {
            if (fd >= 0) _ = std.c.close(fd);
        }
        if (self.agent().submission.pending) |*pending| pending.deinit(self.alloc);
        self.agent().submission.freeHeld(self.alloc);
        self.shell.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.agent().approval_prompt.deinit(self.alloc);
        self.agent().question_prompt.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.workspace_identity.deinit(self.alloc);
        self.agent().pending_images.deinit(self.alloc);
        if (self.pacer.real) |*p| p.deinit(self.alloc);
        self.model_cache.deinit();
    }

    pub fn prepareDirectoryCompletion(self: *CoordinatorTestApp) void {
        const completion = @import("../input/file_completion_state.zig");
        const state = &self.input_runtime.picker.draft.file_completion;
        const rows = completion.Rows.copy(self.alloc, self.file_completion_values) catch {
            state.stage(self.alloc, .{ .state = .ready }, .unavailable, null);
            return;
        };
        self.file_completion_calls += 1;
        state.stage(self.alloc, .{ .state = .ready }, if (rows.results.len == 0) .empty else .ready, rows);
    }

    pub fn modelCompletions(_: *CoordinatorTestApp, _: []const u8, _: [][]const u8) usize {
        return 0;
    }

    /// The catalog knows every model, so a `/model` pick in the text opens
    /// its effort and speed columns.
    pub fn catalogModelCompletion(_: *CoordinatorTestApp, model: []const u8) ?[]const u8 {
        return model;
    }

    pub fn fileCompletions(
        self: *CoordinatorTestApp,
        _: []const u8,
        out: []file_index.SearchResult,
        _: []file_index.MatchSpan,
        _: []u8,
    ) file_index.SearchError!usize {
        self.file_completion_calls += 1;
        const count = @min(out.len, self.file_completion_values.len);
        @memcpy(out[0..count], self.file_completion_values[0..count]);
        return count;
    }

    pub fn writeDomainNotice(_: *CoordinatorTestApp, _: types.SemanticNotice, _: bool) !void {}

    fn isModelCacheLoading(self: *CoordinatorTestApp) bool {
        return self.model_cache_loading;
    }

    fn isModelCacheFailed(_: *CoordinatorTestApp) bool {
        return false;
    }

    /// The screen's agent keeps `fast_mode`; any other agent keeps `hidden_fast_mode`, as the app's slots do.
    pub fn fastModeOf(self: *const CoordinatorTestApp, who: *const @FieldType(CoordinatorTestApp, "main_agent")) bool {
        return if (who == &self.main_agent) self.fast_mode else self.hidden_fast_mode;
    }

    pub fn fastModeModelBound(self: *const CoordinatorTestApp, _: *const @FieldType(CoordinatorTestApp, "main_agent")) bool {
        return self.fast_mode_model_bound;
    }

    pub fn resolvedModelCapabilities(self: *CoordinatorTestApp, model: []const u8) model_capabilities.Capabilities {
        self.capability_reads += 1;
        var fallback = model_capabilities.Capabilities{
            .context_window = 1_000_000,
            .catalog_loading = self.model_cache_loading,
        };
        if (self.intrinsic_fast_model) |intrinsic_model| {
            fallback.intrinsic_fast = std.mem.eql(u8, intrinsic_model, model);
        }
        if (self.gateway_metadata_model) |metadata_model| {
            if (std.mem.eql(u8, metadata_model, model)) {
                var merged = model_capabilities.mergeCapabilities(
                    fallback,
                    self.gateway_metadata,
                );
                merged.catalog_loading = self.model_cache_loading;
                return merged;
            }
        }
        return fallback;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "CoordinatorTestApp.init gives the app an idle stdin of its own" {
    // Under `zig build test` stdin is
    // an open pipe, so no other test there would see a fixture that reads
    // the test process's own stdin, which at end of file reads as input
    // waiting and stops each frame before it draws.
    if (comptime @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    var app = try CoordinatorTestApp.init(.{ .alloc = std.testing.allocator, .shell = .{} });
    defer app.deinit();
    try std.testing.expectEqual(app.idle_input[0], app.terminal.stdin_fd);
    try std.testing.expect(!Runtime(CoordinatorTestApp).transcriptInputPending(&app));
    // A byte on the fixture's own pipe is input the app sees, whatever fd the
    // pipe got: fd 0 itself when the test binary starts with stdin closed.
    const byte = [_]u8{'x'};
    try std.testing.expectEqual(@as(isize, 1), std.c.write(app.idle_input[1], &byte, 1));
    try std.testing.expect(Runtime(CoordinatorTestApp).transcriptInputPending(&app));
}

// A worker that takes only the request it waits on, as `WorkerRuntime` does:
// an answer for any other id is `.stale`, and one with nothing waiting is
// `.no_pending` (`permissionSubmissionBlockedLocked` in
// `src/core/agent/worker_runtime.zig`).
const approval_screen_failure_feedback_capacity_bytes: usize = 128;

const ApprovalScreenFailureWorker = struct {
    waiting_id: ?u64 = null,
    accepted: usize = 0,
    request_id: ?u64 = null,
    decision: ?types.ToolPermissionDecision = null,
    feedback_buf: [approval_screen_failure_feedback_capacity_bytes]u8 = undefined,
    feedback_len: usize = 0,

    pub fn submitPermissionResponse(
        self: *ApprovalScreenFailureWorker,
        request_id: u64,
        response: permission_request.OwnedPermissionResponse,
    ) worker_runtime.PermissionSubmissionResult {
        var owned = response;
        defer owned.deinit();
        const waiting = self.waiting_id orelse return .no_pending;
        if (waiting != request_id) return .stale;
        self.accepted += 1;
        self.request_id = request_id;
        self.decision = owned.decision;
        if (owned.feedback) |text| {
            self.feedback_len = @min(text.len, self.feedback_buf.len);
            @memcpy(self.feedback_buf[0..self.feedback_len], text[0..self.feedback_len]);
        }
        return .accepted;
    }

    fn feedbackText(self: *const ApprovalScreenFailureWorker) []const u8 {
        return self.feedback_buf[0..self.feedback_len];
    }
};

const ApprovalScreenFailureAgent = struct {
    approval_prompt: approval_prompt.ApprovalPrompt = .{},
    worker: ApprovalScreenFailureWorker = .{},
};

// An app whose screen shows the approval `lender` holds a copy of, as
// `lentApproval` reports for main's screen.
const ApprovalScreenFailureTestApp = struct {
    alloc: std.mem.Allocator,
    metrics: types.Metrics = .{},
    terminal: shell_runtime.TerminalState = .{},
    shell: transcript_runtime.TranscriptRuntime = .{},
    approval_screen: interaction_state.ApprovalScreenState = .{},
    main_agent: ApprovalScreenFailureAgent = .{},
    lender: ?*ApprovalScreenFailureAgent = null,
    /// The hosted child this app answers for, as `child_agents` holds it:
    /// production withdraws a binding only for an agent that is one, and main
    /// is not.
    hosted_child: ?*ApprovalScreenFailureAgent = null,
    notice_count: usize = 0,
    notice_buf: [128]u8 = undefined,
    notice_len: usize = 0,
    withdrawn: usize = 0,

    pub fn approvalWorker(
        self: *ApprovalScreenFailureTestApp,
        agent: *ApprovalScreenFailureAgent,
    ) *ApprovalScreenFailureWorker {
        const lender = self.lender orelse return &agent.worker;
        return &lender.worker;
    }

    pub fn withdrawAnsweredApproval(
        self: *ApprovalScreenFailureTestApp,
        agent: *ApprovalScreenFailureAgent,
        _: u64,
    ) void {
        const child = self.hosted_child orelse return;
        if (agent != child) return;
        self.withdrawn += 1;
    }

    pub fn writeDomainNotice(
        self: *ApprovalScreenFailureTestApp,
        notice: types.SemanticNotice,
        _: bool,
    ) !void {
        self.notice_count += 1;
        self.notice_len = @min(notice.body.len, self.notice_buf.len);
        @memcpy(self.notice_buf[0..self.notice_len], notice.body[0..self.notice_len]);
    }

    fn noticeBody(self: *const ApprovalScreenFailureTestApp) []const u8 {
        return self.notice_buf[0..self.notice_len];
    }
};

test "only an on value fails the next approval screen" {
    approval_screen_fail_used = false;
    defer approval_screen_fail_used = false;
    try std.testing.expect(!approvalScreenFailureForced(null));
    try std.testing.expect(!approvalScreenFailureForced("0"));
    try std.testing.expect(!approvalScreenFailureForced(""));
    try std.testing.expect(!approvalScreenFailureForced("false"));
    try std.testing.expect(approvalScreenFailureForced("1"));
    // One shot: an on value fails one screen, not every later one.
    try std.testing.expect(!approvalScreenFailureForced("1"));
}

test "a failed approval screen denies the request on the worker that owns it" {
    const alloc = std.testing.allocator;
    var app: ApprovalScreenFailureTestApp = .{ .alloc = alloc };
    defer app.main_agent.approval_prompt.deinit(alloc);
    var child: ApprovalScreenFailureAgent = .{};
    defer child.approval_prompt.deinit(alloc);
    child.worker.waiting_id = 7;
    app.lender = &child;
    // Main's screen holds the copy of the subagent's request, as
    // `lendApproval` leaves it.
    _ = try app.main_agent.approval_prompt.syncRequest(alloc, .{
        .id = 7,
        .label = "write_file note.txt",
        .origin = .{ .subagent = "writer" },
    });

    _ = try Runtime(ApprovalScreenFailureTestApp).failApprovalScreen(
        &app,
        &app.main_agent,
        7,
        error.OutOfMemory,
    );

    try std.testing.expectEqual(@as(usize, 1), child.worker.accepted);
    try std.testing.expectEqual(@as(?u64, 7), child.worker.request_id);
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), child.worker.decision);
    try std.testing.expectEqualStrings(
        subagent_execution.unshown_approval_feedback,
        child.worker.feedbackText(),
    );
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.accepted);
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings(approval_screen_failure_notice, app.noticeBody());
    // The screen agent is main, which is not a hosted child, so production
    // withdraws nothing: the key path passes main here too and the binding, if
    // the request has one, is the subagent's own.
    try std.testing.expectEqual(@as(usize, 0), app.withdrawn);
}

test "a failed approval screen never answers the screen's own request with the same id" {
    const alloc = std.testing.allocator;
    var app: ApprovalScreenFailureTestApp = .{ .alloc = alloc };
    defer app.main_agent.approval_prompt.deinit(alloc);
    var child: ApprovalScreenFailureAgent = .{};
    defer child.approval_prompt.deinit(alloc);
    // Every worker numbers its requests from 1, so main's own request can have
    // the lent request's id (`allocatePermissionRequestIdLocked` in
    // `src/core/agent/worker_runtime.zig`).
    app.main_agent.worker.waiting_id = 7;
    child.worker.waiting_id = 7;
    app.lender = &child;
    _ = try app.main_agent.approval_prompt.syncRequest(alloc, .{
        .id = 7,
        .label = "shell ls",
        .origin = .{ .subagent = "writer" },
    });

    _ = try Runtime(ApprovalScreenFailureTestApp).failApprovalScreen(
        &app,
        &app.main_agent,
        7,
        error.OutOfMemory,
    );

    try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.accepted);
    try std.testing.expectEqual(@as(usize, 1), child.worker.accepted);
    // Main's own screen answers through the subagent's worker and withdraws
    // nothing for main.
    try std.testing.expectEqual(@as(usize, 0), app.withdrawn);
}

test "a failed screen on the subagent's own screen withdraws its answered request" {
    const alloc = std.testing.allocator;
    var app: ApprovalScreenFailureTestApp = .{ .alloc = alloc };
    var child: ApprovalScreenFailureAgent = .{};
    defer child.approval_prompt.deinit(alloc);
    child.worker.waiting_id = 7;
    app.hosted_child = &child;
    // The subagent's own screen shows its request, so the answer goes to its
    // worker, and its binding goes with the answer
    // (`withdrawAnsweredApproval` for a hosted child).
    _ = try child.approval_prompt.syncRequest(alloc, .{
        .id = 7,
        .label = "write_file note.txt",
        .origin = .{ .subagent = "writer" },
    });

    _ = try Runtime(ApprovalScreenFailureTestApp).failApprovalScreen(
        &app,
        &child,
        7,
        error.OutOfMemory,
    );

    try std.testing.expectEqual(@as(usize, 1), child.worker.accepted);
    try std.testing.expect(!child.approval_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqual(@as(usize, 1), app.withdrawn);
}

test "a failed approval screen that no worker takes withdraws nothing" {
    const alloc = std.testing.allocator;
    var app: ApprovalScreenFailureTestApp = .{ .alloc = alloc };
    var child: ApprovalScreenFailureAgent = .{};
    defer child.approval_prompt.deinit(alloc);
    // The request ended before the deny arrived: its own worker waits on
    // nothing.
    child.worker.waiting_id = null;
    app.hosted_child = &child;
    _ = try child.approval_prompt.syncRequest(alloc, .{
        .id = 7,
        .label = "write_file note.txt",
        .origin = .{ .subagent = "writer" },
    });

    _ = try Runtime(ApprovalScreenFailureTestApp).failApprovalScreen(
        &app,
        &child,
        7,
        error.OutOfMemory,
    );

    try std.testing.expectEqual(@as(usize, 0), child.worker.accepted);
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.accepted);
    // A deny nobody took answers nothing, so no binding goes with it and no
    // notice claims a request was denied.
    try std.testing.expectEqual(@as(usize, 0), app.withdrawn);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
}

fn initCoordinatorProjectionTestApp(
    alloc: std.mem.Allocator,
    file: std.Io.File,
) !CoordinatorTestApp {
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 12,
                .cols = 80,
                .content_bottom = 8,
                .divider_top_row = 9,
                .input_row = 10,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
        .terminal_client = .{
            .source_running = true,
        },
    });
    errdefer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    return app;
}

test "file picker real frame receipt promotes only visible rows and preserves prepared identity" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(std.testing.io);
    var app = try initCoordinatorProjectionTestApp(alloc, sink);
    defer app.deinit();
    app.terminal_client.source_running = false;
    const completion = input_completion_runtime.CompletionRuntime(CoordinatorTestApp);
    const first = [_]file_index.SearchResult{
        .{ .path = "b.txt", .kind = .file, .matched_spans = &.{} },
        .{ .path = "c.txt", .kind = .file, .matched_spans = &.{} },
    };
    app.file_completion_values = &first;
    try app.input_runtime.textReplacementState().replace(alloc, "@txt");
    completion.prepareFilePicker(&app, (&app).agent());
    try std.testing.expect(app.input_runtime.picker.draft.file_completion.selected(0) == null);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqualStrings("b.txt", app.input_runtime.picker.draft.file_completion.selected(0).?.path);
    var grid: std.ArrayList(u8) = .empty;
    defer grid.deinit(alloc);
    try app.shell.shadow_vt.?.snapshot(&grid);
    try std.testing.expect(std.mem.find(u8, grid.items, "c.txt") != null);
    const picker = &app.input_runtime.picker;
    picker.draft.file_completion.navigate(&picker.draft.file_completion_index, &picker.draft.file_completion_window_start, 1);
    const next = [_]file_index.SearchResult{.{ .path = "a.txt", .kind = .file, .matched_spans = &.{} }} ++ first;
    app.file_completion_values = &next;
    picker.draft.file_completion.retry();
    completion.prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqualStrings("c.txt", picker.draft.file_completion.selected(picker.draft.file_completion_index).?.path);
    // A catalog owns the frame while the completion stays staged.
    app.input_runtime.help_menu.active = true;
    completion.reconcileFilePicker(&app, (&app).agent());
    const prepared_revision = completion.filePickerView(&app).receipt.?.revision;
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(picker.draft.file_completion.prepared != null);
    try std.testing.expect(picker.draft.file_completion.selected(picker.draft.file_completion_index) == null);
    app.input_runtime.help_menu.active = false;
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(prepared_revision, completion.filePickerView(&app).receipt.?.revision);
    try std.testing.expectEqualStrings("c.txt", picker.draft.file_completion.selected(picker.draft.file_completion_index).?.path);
    try std.testing.expectEqual(@as(usize, 2), app.file_completion_calls);
}

test "core.app_render_runtime keeps Generating with turn start and tokens during paced response tail" {
    const alloc = std.testing.allocator;
    const progress: types.TurnTokenProgress = .{
        .input_tokens = 50_000,
        .output_tokens = 20_000,
    };
    const started_ms = io_mod.milliTimestamp() - 12_000;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .pacer = .{
            .pending = true,
            .completed_token_progress = progress,
            .completed_turn_started_ms = started_ms,
        },
    });
    defer app.deinit();

    var upgrade_status_buf: [64]u8 = undefined;

    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    const ctx = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    try std.testing.expectEqual(progress, ctx.stream.token_progress);
    try std.testing.expectEqual(started_ms, ctx.stream.turn_started_ms);
    var expected_buf: [128]u8 = undefined;
    const expected_secs = @divTrunc(ctx.now_ms - started_ms, std.time.ms_per_s);
    const expected_label = try std.mem.print(&expected_buf, "• Generating ({d}s) (↑50k ↓20k)", .{expected_secs});
    var activity_buf: [128]u8 = undefined;
    const row = render_input.buildLiveRow(&activity_buf, &app.shell, ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected_label, row.label);
    try std.testing.expectEqual(activity_runtime.ActivityProjection.Tone.thinking, row.tone);

    app.pacer.pending = false;
    app.pacer.completed_token_progress = null;
    app.pacer.completed_turn_started_ms = null;
    const done_ctx = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );
    var done_buf: [128]u8 = undefined;
    try std.testing.expect(render_input.buildLiveRow(&done_buf, &app.shell, done_ctx, null) == null);
}

test "core.app_render_runtime switches footer from Generating to done in the same tick the summary row is written" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .pacer = .{ .real = .{} },
    });
    defer app.deinit();

    const pacer = &app.pacer.real.?;
    const progress: types.TurnTokenProgress = .{ .input_tokens = 120, .output_tokens = 45 };
    const summary: types.TurnSummary = .{
        .thinking_duration_ms = 500,
        .turn_duration_ms = 4_000,
        .token_progress = progress,
    };
    const started_ms = io_mod.milliTimestamp() - 4_000;
    try pacer.enqueue(alloc, "hello world");
    try std.testing.expect(pacer.deferFinish(.{
        .summary = summary,
        .terminal_outcome = .completed,
        .is_assistant = true,
    }));
    pacer.attachDeferredStreamMetrics(started_ms, progress);

    const Callbacks = struct {
        fn emit(raw: *anyopaque, text: []const u8) anyerror!void {
            const target: *CoordinatorTestApp = @ptrCast(@alignCast(raw));
            _ = try target.shell.streamAssistantChunk(target.alloc, &target.metrics, text);
        }

        fn finish(raw: *anyopaque, presentation: assistant_pacer.DeferredPresentation) anyerror!assistant_pacer.FinishResult {
            const target: *CoordinatorTestApp = @ptrCast(@alignCast(raw));
            if (presentation.summary) |s| {
                _ = try target.shell.appendTurnSummaryEntry(target.alloc, s);
            }
            return .committed;
        }

        fn countSummaries(target: *const CoordinatorTestApp) usize {
            var count: usize = 0;
            for (target.shell.notebook.entries.items) |entry| switch (entry) {
                .raw_bytes => |raw| if (raw.class == .turn_summary) {
                    count += 1;
                },
                else => {},
            };
            return count;
        }
    };
    const pacer_cb: assistant_pacer.TickCallbacks = .{
        .emit_ctx = &app,
        .emit_fn = Callbacks.emit,
        .finish_ctx = &app,
        .finish_fn = Callbacks.finish,
    };

    var upgrade_status_buf: [64]u8 = undefined;
    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};

    // While pending text and deferred finish sit in the pacer (before its tick),
    // the activity row shows Generating.
    try std.testing.expect(pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), Callbacks.countSummaries(&app));
    {
        const ctx = Runtime(CoordinatorTestApp).footerContext(&app, (&app).agent(), &upgrade_status_buf, &waiting_note_buf, 0, &steering);
        var expected_buf: [128]u8 = undefined;
        const expected_secs = @divTrunc(ctx.now_ms - started_ms, std.time.ms_per_s);
        const expected_label = try std.mem.print(&expected_buf, "• Generating ({d}s) (↑120 ↓45)", .{expected_secs});
        var buf: [128]u8 = undefined;
        const row = render_input.buildLiveRow(&buf, &app.shell, ctx, null) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(expected_label, row.label);
        try std.testing.expectEqual(activity_runtime.ActivityProjection.Tone.thinking, row.tone);
    }

    // One tick releases all of "hello world", writes the summary row, and clears
    // deferred presentation in the same tick -> done.
    try pacer.tick(alloc, 0, pacer_cb);
    try std.testing.expect(!pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 1), Callbacks.countSummaries(&app));
    {
        const ctx = Runtime(CoordinatorTestApp).footerContext(&app, (&app).agent(), &upgrade_status_buf, &waiting_note_buf, 0, &steering);
        var buf: [128]u8 = undefined;
        try std.testing.expect(render_input.buildLiveRow(&buf, &app.shell, ctx, null) == null);
    }
}

test "core.app_render_runtime hides loading after active tool cancellation" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .main_agent = .{ .stream = .{ .active = true } },
    });
    defer app.deinit();
    app.agent().worker.cancel_requested = true;
    _ = try app.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "command" },
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
    } });

    var upgrade_status_buf: [64]u8 = undefined;

    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    const ctx = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    try std.testing.expect(!ctx.stream.active);
    var activity_buf: [128]u8 = undefined;
    try std.testing.expect(render_input.buildLiveRow(&activity_buf, &app.shell, ctx, null) == null);
}

test "core.app_render_runtime keeps loading while cancellation continues the turn" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .main_agent = .{ .stream = .{ .active = true } },
    });
    defer app.deinit();
    app.agent().worker.cancel_requested = true;
    app.agent().worker.cancel_continues_turn = true;

    var upgrade_status_buf: [64]u8 = undefined;

    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    const ctx = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    try std.testing.expect(ctx.stream.active);
}

test "core.app_render_runtime keeps configured controls visible while model capabilities load" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .model_cache_loading = true,
        .fast_mode = true,
        .main_agent = .{ .effort = types.ReasoningEffort.literal("xhigh") },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "anthropic/claude-opus-4.8");

    var upgrade_status_buf: [64]u8 = undefined;

    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    const ctx = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    var hint_buf: [128]u8 = undefined;
    const line = ui_render.buildHintLine(
        false,
        ctx.has_api_key,
        ctx.model,
        ctx.permission_mode,
        ctx.fast_indicator_active,
        ctx.effort,
        ctx.model_supports_effort,
        ctx.statusline,
        80,
        &hint_buf,
    );
    try std.testing.expectEqualStrings(
        "run /login · ask · opus 4.8 · xhigh · ⚡︎",
        line,
    );
}

test "core.app_render_runtime hides an effort a listed model does not offer while its catalog reloads" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .model_cache_loading = true,
        .gateway_metadata_model = "anthropic/claude-opus-4.8",
        .main_agent = .{ .effort = types.ReasoningEffort.literal("xhigh") },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "anthropic/claude-opus-4.8");

    var upgrade_status_buf: [64]u8 = undefined;

    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    const ctx = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    // The listed model offers no levels, so the catalog's reload is not a reason to show the chosen one.
    try std.testing.expect(!ctx.model_supports_effort);
    try std.testing.expectEqual(types.ReasoningEffort.auto, ctx.effort);
}

test "core.app_render_runtime footer fast indicator follows the agent in context, not the screen's fast mode" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .statusline_context = true,
        .gateway_metadata_model = "anthropic/claude-opus-4.8",
        .gateway_metadata = .{ .supports_fast_mode = true },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "anthropic/claude-opus-4.8");
    app.fast_mode = false;
    app.hidden_fast_mode = true;
    // A second agent of the screen's type that is not on screen. It shares the
    // screen agent's buffers, so it is never deinitialised.
    var hidden = app.main_agent;

    var upgrade_status_buf: [64]u8 = undefined;
    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    const ctx = Runtime(CoordinatorTestApp).footerContext(
        &app,
        &hidden,
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );
    try std.testing.expect(ctx.fast_indicator_active);
}

test "core.app_render_runtime reads the active model's capabilities once for the footer" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .statusline_context = true,
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "anthropic/claude-opus-4.8");

    var upgrade_status_buf: [64]u8 = undefined;

    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    _ = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "core.app_render_runtime reads the visible model's capabilities once for the effort picker" {
    const alloc = std.testing.allocator;
    const levels = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .gateway_metadata_model = "anthropic/claude-opus-4.8",
        .gateway_metadata = .{ .reasoning_efforts = .fromSlice(&levels), .supports_fast_mode = true },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "anthropic/claude-opus-4.8");
    try app.input_runtime.textReplacementState().replace(alloc, "/model anthropic/claude-opus-4.8 ");

    var upgrade_status_buf: [64]u8 = undefined;
    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    _ = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "core.app_render_runtime reads the visible model's capabilities once for the speed picker" {
    const alloc = std.testing.allocator;
    const levels = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .gateway_metadata_model = "anthropic/claude-opus-4.8",
        .gateway_metadata = .{ .reasoning_efforts = .fromSlice(&levels), .supports_fast_mode = true },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "anthropic/claude-opus-4.8");
    try app.input_runtime.textReplacementState().replace(alloc, "/model anthropic/claude-opus-4.8 high ");

    var upgrade_status_buf: [64]u8 = undefined;
    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    _ = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "core.app_render_runtime keeps the screen model's fast support in the settings menu during a pick for another model" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .gateway_metadata_model = "anthropic/claude-opus-4.8",
        .gateway_metadata = .{ .supports_fast_mode = true },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "anthropic/claude-opus-4.8");
    try app.input_runtime.textReplacementState().replace(alloc, "/model zai/glm-5.3 ");

    var upgrade_status_buf: [64]u8 = undefined;
    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    const ctx = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    try std.testing.expect(ctx.settings_menu.snapshot.supports_fast_mode);
    // Two distinct models are read: the picked one for the footer and the screen's for the settings menu.
    try std.testing.expectEqual(@as(usize, 2), app.capability_reads);
}

test "core.app_render_runtime keeps Kimi fast indicator stable across catalog hydration" {
    const cases = [_]struct {
        model: []const u8,
        fast_mode: bool,
        intrinsic_fast: bool,
        supports_fast_mode: bool,
        expected_indicator: bool,
    }{
        .{ .model = "moonshotai/kimi-k3", .fast_mode = false, .intrinsic_fast = false, .supports_fast_mode = true, .expected_indicator = false },
        .{ .model = "moonshotai/kimi-k3", .fast_mode = true, .intrinsic_fast = false, .supports_fast_mode = true, .expected_indicator = true },
        .{ .model = "moonshotai/kimi-k3-fast", .fast_mode = false, .intrinsic_fast = true, .supports_fast_mode = false, .expected_indicator = true },
    };

    for (cases) |case| {
        for ([_]bool{ true, false }) |catalog_loading| {
            var app = try CoordinatorTestApp.init(.{
                .alloc = std.testing.allocator,
                .shell = .{},
                .model_cache_loading = catalog_loading,
                .fast_mode = case.fast_mode,
                .intrinsic_fast_model = if (case.intrinsic_fast) case.model else null,
                .gateway_metadata_model = if (catalog_loading) null else case.model,
                .gateway_metadata = .{ .supports_fast_mode = case.supports_fast_mode },
            });
            defer app.deinit();
            try app.selected_model.appendSlice(std.testing.allocator, case.model);

            var upgrade_status_buf: [64]u8 = undefined;

            var waiting_note_buf: [128]u8 = undefined;
            const steering: SteeringProjection = .{};
            const ctx = Runtime(CoordinatorTestApp).footerContext(
                &app,
                (&app).agent(),
                &upgrade_status_buf,
                &waiting_note_buf,
                0,
                &steering,
            );

            try std.testing.expectEqual(case.expected_indicator, ctx.fast_indicator_active);
        }
    }
}

test "core.app_render_runtime fast indicator follows the catalog once it lists the model, and the model binding only before" {
    const model = "anthropic/claude-fable-5";
    const cases = [_]struct {
        label: []const u8,
        catalog_loading: bool,
        listed: bool,
        supports_fast_mode: bool,
        model_bound: bool,
        expected_indicator: bool,
    }{
        // A resumed session whose binding no longer matches the settings, on a model the catalog lists with fast mode.
        .{ .label = "listed fast, unbound", .catalog_loading = false, .listed = true, .supports_fast_mode = true, .model_bound = false, .expected_indicator = true },
        .{ .label = "listed fast, bound", .catalog_loading = false, .listed = true, .supports_fast_mode = true, .model_bound = true, .expected_indicator = true },
        // Requests to a listed model without fast mode never run fast, whatever was bound before.
        .{ .label = "listed without fast, bound", .catalog_loading = false, .listed = true, .supports_fast_mode = false, .model_bound = true, .expected_indicator = false },
        .{ .label = "listed without fast, unbound", .catalog_loading = false, .listed = true, .supports_fast_mode = false, .model_bound = false, .expected_indicator = false },
        // While the catalog loads, the binding stands in for the model's support, so the mark does not flicker.
        .{ .label = "loading, bound", .catalog_loading = true, .listed = false, .supports_fast_mode = false, .model_bound = true, .expected_indicator = true },
        .{ .label = "loading, unbound", .catalog_loading = true, .listed = false, .supports_fast_mode = false, .model_bound = false, .expected_indicator = false },
        // A catalog that finished without the model cannot confirm fast mode, so requests do not ask for it.
        .{ .label = "unlisted after load, bound", .catalog_loading = false, .listed = false, .supports_fast_mode = false, .model_bound = true, .expected_indicator = false },
    };

    for (cases) |case| {
        var app = try CoordinatorTestApp.init(.{
            .alloc = std.testing.allocator,
            .shell = .{},
            .fast_mode = true,
            .fast_mode_model_bound = case.model_bound,
            .model_cache_loading = case.catalog_loading,
            .gateway_metadata_model = if (case.listed) model else null,
            .gateway_metadata = .{ .supports_fast_mode = case.supports_fast_mode },
        });
        defer app.deinit();
        try app.selected_model.appendSlice(std.testing.allocator, model);

        var upgrade_status_buf: [64]u8 = undefined;
        var waiting_note_buf: [128]u8 = undefined;
        const steering: SteeringProjection = .{};
        const ctx = Runtime(CoordinatorTestApp).footerContext(
            &app,
            (&app).agent(),
            &upgrade_status_buf,
            &waiting_note_buf,
            0,
            &steering,
        );

        std.testing.expectEqual(case.expected_indicator, ctx.fast_indicator_active) catch |err| {
            std.debug.print("case: {s}\n", .{case.label});
            return err;
        };
    }
}

test "core.app_render_runtime projects only the visible inline completion suffix" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
    });
    defer app.deinit();
    app.shell.layout.cols = 80;
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed-menu",
        .description = "",
        .path = "/tmp/managed-menu/SKILL.md",
        .source = .global_fx,
    }};
    app.skills.items = @constCast(&skills);
    try app.input_runtime.textReplacementState().replace(alloc, "explain $man");

    var upgrade_status_buf: [64]u8 = undefined;

    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    const ctx = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    try std.testing.expectEqualStrings("aged-menu", ctx.inline_completion_suffix);
    try std.testing.expectEqualStrings("explain $man", ctx.input.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), ctx.input.entities.skill_tokens.items.len);
}

test "core.app_render_runtime projects an inline slash completion suffix after text" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
    });
    defer app.deinit();
    app.shell.layout.cols = 80;
    try app.input_runtime.textReplacementState().replace(alloc, "explain /he");

    var upgrade_status_buf: [64]u8 = undefined;

    var waiting_note_buf: [128]u8 = undefined;
    const steering: SteeringProjection = .{};
    const ctx = Runtime(CoordinatorTestApp).footerContext(
        &app,
        (&app).agent(),
        &upgrade_status_buf,
        &waiting_note_buf,
        0,
        &steering,
    );

    try std.testing.expectEqualStrings("/help", ctx.slash_registry.commandText(ctx.slash_registry.commands[0]));
    try std.testing.expectEqualStrings("lp", ctx.inline_completion_suffix);
    try std.testing.expectEqualStrings("explain /he", ctx.input.edit_state.input.items);
}

test "core.app_render_runtime projects Opus 4.8 one million token context to footer" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .statusline_context = true,
        .main_agent = .{ .total_input_tokens = 43_000 },
    });
    defer app.deinit();

    const statusline = Runtime(CoordinatorTestApp).buildStatuslineItems(
        &app,
        (&app).agent(),
        model_capabilities.resolveForApp(CoordinatorTestApp, &app, "anthropic/claude-opus-4.8"),
    );
    try std.testing.expectEqual(@as(u64, 43_000), statusline.context_used);
    try std.testing.expectEqual(@as(?u32, 1_000_000), statusline.context_total);

    var buf: [128]u8 = undefined;
    const line = ui_render.buildHintLine(
        false,
        true,
        "anthropic/claude-opus-4.8",
        .ask,
        false,
        .auto,
        true,
        statusline,
        100,
        &buf,
    );
    try std.testing.expectEqualStrings("ask · opus 4.8 · 43k/1000k 4%", line);
}

test "core.app_render_runtime uses Gateway context window from resolved capabilities" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .statusline_context = true,
        .gateway_metadata_model = "provider/new-long-context",
        .gateway_metadata = .{ .context_window = 750_000 },
        .main_agent = .{ .total_input_tokens = 12_000 },
    });
    defer app.deinit();

    const statusline = Runtime(CoordinatorTestApp).buildStatuslineItems(
        &app,
        (&app).agent(),
        model_capabilities.resolveForApp(CoordinatorTestApp, &app, "provider/new-long-context"),
    );
    try std.testing.expectEqual(@as(u64, 12_000), statusline.context_used);
    try std.testing.expectEqual(@as(?u32, 750_000), statusline.context_total);
}

test "core.app_render_runtime request owner authorizes explicit frame causes" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
        .main_agent = .{ .stream = .{ .active = true } },
    });
    defer app.deinit();

    app.shell.shimmer_active = true;
    try std.testing.expect(!app.shell.render_requests.hasPending());

    app.shell.markTranscriptDirty();
    try std.testing.expect(app.shell.render_requests.hasReason(.transcript));

    app.shell.render_requests.request(.footer);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    try app.shell.recordFrameInvalidation(.{
        .reason = .external_clear,
        .top = 1,
        .bottom = 1,
    });
    try std.testing.expect(app.shell.render_requests.hasReason(.external_damage));
}

test "core.app_render_runtime exposes one requested-frame flush boundary" {
    try std.testing.expect(@hasDecl(Runtime(CoordinatorTestApp), "flushRequestedFrame"));
}

test "core.app_render_runtime requested-frame flush commits and acknowledges one snapshot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "requested-frame.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 12,
                .cols = 64,
                .content_bottom = 8,
                .divider_top_row = 9,
                .input_row = 10,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "requested frame content\n", true);
    app.shell.terminal_reset_pending = true;

    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(app.shell.has_committed_frame);
    try std.testing.expect(!app.shell.terminal_reset_pending);
    try std.testing.expect(!app.shell.render_requests.hasPending());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "requested frame content"));
}

test "core.app_render_runtime inline frame omits background terminal chrome and animation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "terminal-projection.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var app = try initCoordinatorProjectionTestApp(alloc, file);
    defer app.deinit();

    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 0), app.terminal_client.snapshot_count);
    try std.testing.expect(app.terminal_client.source_running);
    try std.testing.expect(!app.shell.render_requests.animation_visible);
    try std.testing.expect(!(try coordinatorGridContains(
        app.shell.shadow_vt.?.*,
        "background (",
    )));
}

noinline fn readCoordinatorFrameBytes(alloc: std.mem.Allocator, file: std.Io.File, read_offset: *u64) ![]u8 {
    const total = try file.length(io_mod.getIo());
    const want: usize = @intCast(total - read_offset.*);
    const bytes = try alloc.alloc(u8, want);
    errdefer alloc.free(bytes);
    const n = try file.readPositionalAll(io_mod.getIo(), bytes, read_offset.*);
    try std.testing.expectEqual(want, n);
    read_offset.* += n;
    return bytes;
}

noinline fn coordinatorGridContains(grid: vt_emulator.Grid, needle: []const u8) !bool {
    var row: u16 = 1;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(grid.alloc);

    while (row <= grid.rows) : (row += 1) {
        buf.clearRetainingCapacity();
        try grid.rowTextTrimmed(row, &buf);
        if (std.mem.find(u8, buf.items, needle) != null) return true;
    }
    return false;
}

fn feedRewritePublicationFrame(
    alloc: std.mem.Allocator,
    physical: *vt_emulator.Grid,
    exported: *std.ArrayList(u8),
    bytes: []const u8,
) !void {
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    const starts = try alloc.alloc(usize, @as(usize, physical.rows) + 1);
    defer alloc.free(starts);
    for (bytes) |byte| {
        rows.clearRetainingCapacity();
        for (0..physical.rows) |index| {
            starts[index] = rows.items.len;
            try physical.rowTextTrimmed(@intCast(index + 1), &rows);
            try rows.append(alloc, '\n');
        }
        starts[physical.rows] = rows.items.len;
        const normal_buffer = physical.saved_normal_screen == null;
        var stats: vt_emulator.FeedStats = .{};
        try physical.feedWithStats(&.{byte}, &stats);
        if (normal_buffer and stats.scroll_rows > 0) {
            try exported.appendSlice(alloc, rows.items[0..starts[@min(stats.scroll_rows, physical.rows)]]);
            try exported.appendNTimes(alloc, '\n', stats.scroll_rows -| physical.rows);
        }
    }
}

fn publicationLineCount(text: []const u8, label: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, std.mem.trim(u8, line, " \r"), label)) {
        count += 1;
    };
    return count;
}

fn rewritePublicationText(alloc: std.mem.Allocator, physical: *vt_emulator.Grid, exported: []const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    try text.appendSlice(alloc, exported);
    for (0..physical.rows) |index| {
        try physical.rowTextTrimmed(@intCast(index + 1), &text);
        try text.append(alloc, '\n');
    }
    return text.toOwnedSlice(alloc);
}

fn flushRebasedPublicationFrame(app: *CoordinatorTestApp, file: std.Io.File, physical: *vt_emulator.Grid, history: *std.ArrayList(u8), offset: *u64) !u32 {
    const before = app.shell.transcriptCommitDiagnostic().history_visual_offset;
    const rows_before = std.mem.count(u8, history.items, "\n");
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(app, agents.screenAgentOf(app));
    const bytes = try readCoordinatorFrameBytes(app.alloc, file, offset);
    defer app.alloc.free(bytes);
    try feedRewritePublicationFrame(app.alloc, physical, history, bytes);
    const accepted = app.shell.transcriptCommitDiagnostic().history_visual_offset - before;
    try std.testing.expectEqual(@as(usize, accepted), std.mem.count(u8, history.items, "\n") - rows_before);
    return accepted;
}

test "core.app_render_runtime consolidation rebases before publishing followup rows" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "consolidation-publication.log", .{ .read = true });
    defer file.close(std.testing.io);
    var app = try initCoordinatorProjectionTestApp(alloc, file);
    defer app.deinit();
    app.terminal_client.source_running = false;
    var physical = try vt_emulator.Grid.init(alloc, 80, 12);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(alloc);
    var offset: u64 = 0;
    var prompt_text = "CONSOLIDATION_PROMPT".*;
    _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = &prompt_text, .images = &.{} }, false, &.{});
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    var ids: [18]u32 = undefined;
    for (&ids, 0..) |*id, index| {
        var line: [48]u8 = undefined;
        id.* = try app.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&line, "CONSOLIDATION_OUTPUT_{d:0>2}\n", .{index}), .unknown_raw);
        _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    }
    var old_text: std.Io.Writer.Allocating = .init(alloc);
    defer old_text.deinit();
    for (0..24) |index| try old_text.writer.print("{d}. OLD_TABLE_{d:0>2}\n", .{ index + 1, index });
    _ = try app.shell.streamAssistantChunk(alloc, &app.metrics, old_text.written());
    for (0..3) |_| _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, history.items, "CONSOLIDATION_PROMPT"));
    const old_history = try alloc.dupe(u8, history.items);
    defer alloc.free(old_history);
    const before_mutation = try file.length(std.testing.io);
    for (ids) |id| {
        const index = for (app.shell.notebook.entries.items, 0..) |entry, index| {
            if (entry.id() == id) break index;
        } else return error.MissingConsolidationEntry;
        var removed = app.shell.notebook.entries.orderedRemove(index);
        removed.deinit(alloc);
    }
    const summary = try alloc.dupe(u8, "COMPACT_COMMAND_SUMMARY\n");
    _ = try app.shell.appendRawBytesEntryClassified(alloc, summary, .unknown_raw);
    try app.shell.rebuildTranscriptCacheAfterStructuredRewrite(alloc, "command output consolidation");
    try app.shell.writeTranscriptClassified(alloc, &app.metrics, "PERMISSION_ACCEPTED\n", true, .subagent_status);
    try std.testing.expectEqual(before_mutation, try file.length(std.testing.io));
    try std.testing.expectEqualStrings(old_history, history.items);
    try std.testing.expect(std.mem.find(u8, app.shell.transcript_commit_state.stable.flow, "CONSOLIDATION_PROMPT") != null);
    var followup: std.Io.Writer.Allocating = .init(alloc);
    defer followup.deinit();
    for (0..60) |index| try followup.writer.print("{d}. FOLLOWUP_TABLE_{d:0>2}\n", .{ index + 1, index });
    _ = try app.shell.streamAssistantChunk(alloc, &app.metrics, followup.written());
    try std.testing.expect(std.mem.find(u8, app.shell.transcript_commit_state.stable.flow, "FOLLOWUP_TABLE_") == null);
    var released: u32 = 0;
    for (0..4) |_| released += try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expect(released > 0);
    try std.testing.expect(std.mem.startsWith(u8, history.items, old_history));
    const text = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(text);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "CONSOLIDATION_PROMPT"));
    var previous = std.mem.find(u8, text, "CONSOLIDATION_PROMPT").?;
    for (0..18) |index| {
        var label_buffer: [48]u8 = undefined;
        const label = try std.mem.print(&label_buffer, "CONSOLIDATION_OUTPUT_{d:0>2}", .{index});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, label));
        const at = std.mem.find(u8, text, label).?;
        try std.testing.expect(at > previous);
        previous = at;
    }
    for (0..84) |index| {
        var label_buffer: [48]u8 = undefined;
        const label = try std.mem.print(&label_buffer, "{s}_TABLE_{d:0>2}", .{ if (index < 24) "OLD" else "FOLLOWUP", if (index < 24) index else index - 24 });
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, label));
        const at = std.mem.find(u8, text, label).?;
        try std.testing.expect(at > previous);
        if ((index > 0 and index < 24) or index > 24) try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text[previous..at], "\n"));
        previous = at + label.len;
    }
    try std.testing.expect(std.mem.find(u8, text, "OLD_TABLE_23").? < std.mem.find(u8, text, "COMPACT_COMMAND_SUMMARY").?);
    try std.testing.expect(std.mem.find(u8, text, "COMPACT_COMMAND_SUMMARY").? < std.mem.find(u8, text, "PERMISSION_ACCEPTED").?);
    try std.testing.expect(std.mem.find(u8, text, "PERMISSION_ACCEPTED").? < std.mem.find(u8, text, "FOLLOWUP_TABLE_00").?);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "COMPACT_COMMAND_SUMMARY"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "PERMISSION_ACCEPTED"));
    try std.testing.expectEqual(@as(u32, 0), try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset));
    const quiet = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(quiet);
    try std.testing.expectEqualStrings(text, quiet);
}

test "core.app_render_runtime keeps a cancelled row painted through its late end and pin cleanup" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "cancel-publication.log", .{ .read = true });
    defer file.close(std.testing.io);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .cols = 100, .rows = 30, .content_bottom = 26, .divider_top_row = 27, .input_row = 28 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    var physical = try vt_emulator.Grid.init(alloc, 100, 30);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(alloc);
    var offset: u64 = 0;
    const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_mcp" };
    _ = try app.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "mcp_fixture_echo",
        .activity_kind = .command,
        .cancelled_summary = "Cancelled mcp_fixture_echo",
    } });
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expect(try app.shell.presentActiveToolCancellation(alloc));
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    const cancelled = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(cancelled);
    try std.testing.expect(std.mem.find(u8, cancelled, "Cancelled mcp_fixture_echo") != null);

    _ = try app.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .cancelled, .summary = "Cancelled mcp_fixture_echo" },
    } });
    _ = try app.shell.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = id.turn_id,
        .outcome = .interrupted,
    } });
    try app.shell.finishLifecycleBatch(alloc);
    // The late end and the pin cleanup leave the row the cancel showed.
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    const finished = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(finished);
    try std.testing.expectEqualStrings(cancelled, finished);
    try std.testing.expect(try app.shell.stableViewShownForTest(alloc));
    try std.testing.expectEqual(@as(u32, 0), try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset));
    const quiet = try rewritePublicationText(alloc, &physical, history.items);
    defer alloc.free(quiet);
    try std.testing.expectEqualStrings(finished, quiet);
}

const RewritePublicationCase = enum { command_retention, status_retention, status_shrink, removed_conversation };

const PublicationRetry = struct {
    accepted_bytes: ?usize = null,
    observed_frame_bytes: ?*usize = null,
    mutate_before_frame: bool = false,
    mutate_before_retry: bool = false,
    resize_cols: ?u16 = null,
    drain: bool = false,
    drain_frames: usize = 24,
    update_status: bool = false,
    invalidate: bool = false,
    cancel: bool = false,
    viewer: bool = false,
    utf8: bool = false,
    reset: enum { none, clear, session_resume } = .none,
};

const PublicationFaultSink = struct {
    file: std.Io.File,
    remaining: usize,
    calls: usize = 0,
    failed: bool = false,
    fn write(ctx: *anyopaque, _: *types.Metrics, bytes: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        const count = if (self.failed) bytes.len else @min(self.remaining, bytes.len);
        var written: usize = 0;
        while (written < count) {
            const n = self.file.writeStreaming(std.testing.io, &.{}, &.{bytes[written..count]}, 1) catch return .{ .partial = .{ .accepted_bytes = written, .err = error.WriteFailed } };
            if (n == 0) break;
            written += n;
        }
        if (!self.failed) self.remaining -= written;
        if (written == bytes.len) return .complete;
        self.failed = true;
        return .{ .partial = .{ .accepted_bytes = written, .err = error.WriteFailed } };
    }
};

fn checkRewritePublicationThroughCoordinator(case: RewritePublicationCase) !void {
    return checkRewritePublicationRetry(case, .{});
}

fn checkRewritePublicationRetry(case: RewritePublicationCase, retry: PublicationRetry) !void {
    const store = @import("../../ui/transcript/store.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "rewrite-publication.log", .{ .read = true });
    defer file.close(std.testing.io);
    const rows: u16 = if (retry.utf8) 18 else 16;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{ .stdout_file = file, .layout = .{ .rows = rows, .cols = 80, .content_bottom = rows - 4, .divider_top_row = rows - 3, .input_row = rows - 2 } },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    const prefix_id = try app.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("\x1b[0m", 256) ++ text_utils.repeat("prefix padding\n", 2), .subagent_status);
    const text = "1. earlier context\n2. earlier context\n3. earlier context\n4. earlier context\n5. RW_OLD_00\n6. RW_OLD_01\n7. RW_OLD_02\n8. RW_OLD_03\n9. RW_OLD_04\n10. RW_OLD_05\n\n";
    const assistant_id = try app.shell.streamAssistantChunk(alloc, &app.metrics, if (retry.utf8) text ++ text_utils.repeat("界é", 48) ++ "\n\nRW_ARTIFACTS\n" else text ++ "RW_ARTIFACTS\n");
    const status_id = if (retry.cancel) blk: {
        const id: types.ToolLifecycleId = .{ .turn_id = 41, .call_id = "publication-cancel" };
        _ = try app.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{ .id = id, .reconciles_provisional_call_id = null, .tool_name = "run_command", .activity_kind = .command } });
        // Core names the call right after it starts; until then it has no row.
        _ = try app.shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = "● Running publication check" } });
        break :blk app.shell.toolActivityRecord(id).?.entry_id;
    } else try store.appendPinnedToolStatusAtomic(&app.shell, alloc, "phase one\nphase two\nphase three\n");
    var physical = try vt_emulator.Grid.init(alloc, 80, rows);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var exported: std.ArrayList(u8) = .empty;
    defer exported.deinit(alloc);
    var read_offset: u64 = 0;
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const first = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(first);
    try feedRewritePublicationFrame(alloc, &physical, &exported, first);
    var initial_screen: std.ArrayList(u8) = .empty;
    defer initial_screen.deinit(alloc);
    try physical.snapshot(&initial_screen);
    for (0..6) |index| {
        var label_buffer: [32]u8 = undefined;
        const label = try std.mem.print(&label_buffer, "RW_OLD_{d:0>2}", .{index});
        const initial_count = std.mem.count(u8, exported.items, label) + std.mem.count(u8, initial_screen.items, label);
        if (initial_count != 1) std.debug.print("initial {s} {s} count={d}\nexported:\n{s}\nscreen:\n{s}\n", .{ @tagName(case), label, initial_count, exported.items, initial_screen.items });
        try std.testing.expectEqual(@as(usize, 1), initial_count);
    }
    const before_text = try rewritePublicationText(alloc, &physical, exported.items);
    defer alloc.free(before_text);
    const before_gap_start = std.mem.find(u8, before_text, "RW_OLD_05").? + "RW_OLD_05".len;
    const gap_anchor = if (retry.utf8) "界" else "RW_ARTIFACTS";
    if (retry.utf8) {
        try std.testing.expectEqual(@as(usize, 48), std.mem.count(u8, before_text, "界"));
        try std.testing.expectEqual(@as(usize, 48), std.mem.count(u8, before_text, "é"));
        var wrapped_rows: usize = 0;
        var lines = std.mem.splitScalar(u8, before_text, '\n');
        while (lines.next()) |line| if (std.mem.find(u8, line, "界") != null) {
            wrapped_rows += 1;
        };
        try std.testing.expect(wrapped_rows > 1);
    }
    const before_gap_end = std.mem.find(u8, before_text, gap_anchor).?;
    const before_gap = before_text[before_gap_start..before_gap_end];
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, before_gap, "\n"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, exported.items, "RW_OLD_00"));
    try std.testing.expectEqual(.stable, app.shell.transcriptCommitDiagnostic().state);
    try std.testing.expect(app.shell.transcriptCommitDiagnostic().history_visual_offset > 0);
    if (retry.viewer) {
        try std.testing.expectEqual(@as(usize, 0), app.shell.committedRetentionIdentity().?.publication_entries.len);
        try app_lifecycle.openFullTranscript(alloc, &app.terminal, &app.shell, &app.metrics);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const opened = try readCoordinatorFrameBytes(alloc, file, &read_offset);
        defer alloc.free(opened);
        try feedRewritePublicationFrame(alloc, &physical, &exported, opened);
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());
        try std.testing.expect(physical.saved_normal_screen != null);
    }
    switch (case) {
        .command_retention => try app.shell.writeCommandOutputChunk(alloc, &app.metrics, .{}, .stdout, "NEW_COMMAND_OUTPUT\n", true),
        .status_retention => try std.testing.expect(try store.replacePinnedToolStatusAtomic(&app.shell, alloc, status_id, "phase replacement\nsecond phase\nthird phase\nfourth phase\nfifth phase\n")),
        .status_shrink => try std.testing.expect(try store.replacePinnedToolStatusAtomic(&app.shell, alloc, status_id, "ok\n")),
        .removed_conversation => if (retry.viewer) {
            try std.testing.expect(try store.replacePinnedToolStatusAtomic(&app.shell, alloc, status_id, "viewer status replacement\n"));
        } else {
            _ = try store.writeRecordedTranscriptClassifiedAtomic(&app.shell, alloc, &app.metrics, "NEW_NOTICE\n", .unknown_raw);
        },
    }
    // The transcript window drops the closed cycle after the rewrite: the
    // prefix, and for a removed conversation the answer too. The pinned
    // status always stays.
    switch (case) {
        .status_shrink => {},
        .command_retention, .status_retention => try std.testing.expect(try store.dropEntriesAtomic(&app.shell, alloc, &.{prefix_id})),
        .removed_conversation => try std.testing.expect(try store.dropEntriesAtomic(&app.shell, alloc, &.{ prefix_id, assistant_id })),
    }
    const prefix_survives = for (app.shell.notebook.entries.items) |entry| {
        if (entry.id() == prefix_id) break true;
    } else false;
    try std.testing.expectEqual(case == .status_shrink, prefix_survives);
    try std.testing.expectEqual(case != .removed_conversation, store.lookupAssistantSegments(&app.shell, assistant_id) != null);
    if (case == .status_retention) {
        app.agent().stream.active = true;
        app.agent().stream.phase = .running;
    }
    if (retry.viewer) {
        try std.testing.expect(app.terminal.fullTranscriptScreenActive());
        try std.testing.expect(std.mem.findScalar(u32, app.shell.committedRetentionIdentity().?.publication_entries, assistant_id) != null);
        if (retry.resize_cols) |cols| {
            try physical.resize(cols, physical.rows);
            app.shell.layout.cols = cols;
            app.shell.render_requests.request(.resize);
            try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        }
        try app_lifecycle.closeFullTranscript(alloc, &app.terminal, &app.shell, &app.metrics);
        const closed = try readCoordinatorFrameBytes(alloc, file, &read_offset);
        defer alloc.free(closed);
        try feedRewritePublicationFrame(alloc, &physical, &exported, closed);
        try std.testing.expect(physical.saved_normal_screen == null);
    }
    if (retry.invalidate) {
        app.shell.invalidateTranscriptAnchor("external_projection_damage");
        try std.testing.expect(app.shell.committedRetentionIdentity().?.publication_entries.len > 0);
        try app.shell.recordFrameInvalidation(.{ .reason = .external_clear, .top = app.shell.owned_top_row, .bottom = app.shell.layout.content_bottom });
        try physical.feed("\x1b[2J");
    }
    if (retry.reset != .none) {
        try std.testing.expect(app.shell.committedRetentionIdentity().?.publication_entries.len > 0);
        if (retry.reset == .clear) {
            app.shell.clearTranscript(alloc);
            try app.shell.writeTranscript(alloc, &app.metrics, "RESET_SENTINEL\n", true);
        } else {
            var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &app.shell, 0, 1);
            defer projection.deinit();
            _ = try projection.appendRawClassified("RESET_SENTINEL\n", .unknown_raw);
            try projection.finalize();
            projection.install(&app.shell);
        }
        try std.testing.expect(app.shell.committedRetentionIdentity() == null);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const frame = try readCoordinatorFrameBytes(alloc, file, &read_offset);
        defer alloc.free(frame);
        try feedRewritePublicationFrame(alloc, &physical, &exported, frame);
        try std.testing.expect(try coordinatorGridContains(physical, "RESET_SENTINEL"));
        try std.testing.expect(!try coordinatorGridContains(physical, "RW_OLD_00"));
        return;
    }
    if (retry.update_status) {
        try std.testing.expect(try store.replacePinnedToolStatusAtomic(&app.shell, alloc, status_id, "phase new\nphase two\nphase end\n"));
        try std.testing.expectEqualStrings("phase new\nphase two\nphase end", store.toolStatusEntryLabel(&app.shell, status_id).?);
        try std.testing.expect(std.mem.findScalar(u32, app.shell.committedRetentionIdentity().?.publication_entries, status_id) == null);
    }
    if (retry.mutate_before_frame) {
        const held_bytes = app.shell.transcriptCommitDiagnostic().source_bytes;
        for (0..32) |_| {
            _ = try store.writeRecordedTranscriptClassifiedAtomic(&app.shell, alloc, &app.metrics, "P2\n", .unknown_raw);
            var committed = (try app.shell.prepareCommittedRetentionSource(alloc)).?;
            defer committed.deinit(alloc);
            try std.testing.expect(std.mem.find(u8, committed.bytes, "P2") == null);
            try std.testing.expectEqual(held_bytes, committed.bytes.len);
        }
    }
    if (retry.accepted_bytes) |cut| {
        const before_attempt = app.shell.transcriptCommitDiagnostic();
        const exported_before_attempt = exported.items.len;
        var sink = PublicationFaultSink{ .file = file, .remaining = cut };
        app.shell.test_frame_sink = .{ .ctx = &sink, .write_frame = PublicationFaultSink.write };
        Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent()) catch |err| {
            if (err != error.WriteFailed) return err;
        };
        app.shell.test_frame_sink = null;
        try std.testing.expect(sink.calls > 0 and sink.failed);
        const partial = try readCoordinatorFrameBytes(alloc, file, &read_offset);
        defer alloc.free(partial);
        try feedRewritePublicationFrame(alloc, &physical, &exported, partial);
        if (cut == 0) try std.testing.expectEqual(before_attempt.history_visual_offset, app.shell.transcriptCommitDiagnostic().history_visual_offset);
        if (cut >= 64) {
            try std.testing.expect(app.shell.transcriptCommitDiagnostic().history_visual_offset > before_attempt.history_visual_offset);
            try std.testing.expect(exported.items.len > exported_before_attempt);
        }
        if (retry.cancel) {
            app.agent().worker.cancel_requested = true;
            app.agent().stream.active = false;
            _ = try app.shell.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 41, .outcome = .interrupted } });
            try std.testing.expectEqual(.terminal, app.shell.toolActivityRecord(.{ .turn_id = 41, .call_id = "publication-cancel" }).?.phase);
            try app.shell.finishLifecycleBatch(alloc);
            try std.testing.expectEqual(@as(usize, 0), app.shell.lifecyclePinCount());
        }
        if (retry.mutate_before_retry) _ = try store.writeRecordedTranscriptClassifiedAtomic(&app.shell, alloc, &app.metrics, "P3\n", .unknown_raw);
    }
    if (retry.resize_cols) |cols| {
        try physical.resize(cols, physical.rows);
        app.shell.layout.cols = cols;
        app.shell.render_requests.request(.resize);
    }
    for (0..8) |attempt| {
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const next = try readCoordinatorFrameBytes(alloc, file, &read_offset);
        defer alloc.free(next);
        if (attempt == 0) if (retry.observed_frame_bytes) |out_len| {
            out_len.* = next.len;
        };
        try feedRewritePublicationFrame(alloc, &physical, &exported, next);
        if (app.shell.transcript_commit_state == .stable and
            !app.shell.transcript_commit_state.stable.normal_buffer_recovery_pending and
            !app.shell.transcript_commit_state.stable.history_catchup_pending) break;
    }
    if (retry.drain) {
        const seen = try alloc.alloc(bool, retry.drain_frames);
        defer alloc.free(seen);
        @memset(seen, false);
        for (0..retry.drain_frames) |index| {
            var buffer: [32]u8 = undefined;
            const line = try std.mem.print(&buffer, "N{d}\n", .{index});
            _ = try store.writeRecordedTranscriptClassifiedAtomic(&app.shell, alloc, &app.metrics, line, .unknown_raw);
            try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
            const next = try readCoordinatorFrameBytes(alloc, file, &read_offset);
            defer alloc.free(next);
            try feedRewritePublicationFrame(alloc, &physical, &exported, next);
            const visible = try rewritePublicationText(alloc, &physical, exported.items);
            defer alloc.free(visible);
            for (0..index + 1) |prior| {
                var label_buffer: [32]u8 = undefined;
                const label = try std.mem.print(&label_buffer, "N{d}", .{prior});
                const count = publicationLineCount(visible, label);
                if (seen[prior] or count > 0) {
                    try std.testing.expectEqual(@as(usize, 1), count);
                    seen[prior] = true;
                }
            }
            // Below a status that stays pinned, rows past the screen wait for
            // the pin to end (the in-place region, as on main), so stop once
            // the dropped rows are out and released. A finished turn drains on.
            if (!retry.cancel and std.mem.findScalar(u32, app.shell.committedRetentionIdentity().?.publication_entries, assistant_id) == null) break;
        }
        try std.testing.expect(std.mem.findScalar(bool, seen, true) != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, exported.items, "RW_ARTIFACTS"));
        try std.testing.expect(std.mem.find(u8, exported.items, "phase one") == null);
        try std.testing.expect(std.mem.findScalar(u32, app.shell.committedRetentionIdentity().?.publication_entries, assistant_id) == null);
    }
    var screen: std.ArrayList(u8) = .empty;
    defer screen.deinit(alloc);
    try physical.snapshot(&screen);
    for (0..6) |index| {
        var label_buffer: [32]u8 = undefined;
        const label = try std.mem.print(&label_buffer, "RW_OLD_{d:0>2}", .{index});
        const count = std.mem.count(u8, exported.items, label) + std.mem.count(u8, screen.items, label);
        if (count != 1) std.debug.print("rewrite publication {s}: {s} count={d} cut={?d} resize={?d}\nexported:\n{s}\nscreen:\n{s}\n", .{ @tagName(case), label, count, retry.accepted_bytes, retry.resize_cols, exported.items, screen.items });
        try std.testing.expectEqual(@as(usize, 1), count);
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, exported.items, "RW_ARTIFACTS") + std.mem.count(u8, screen.items, "RW_ARTIFACTS"));
    const after_text = try rewritePublicationText(alloc, &physical, exported.items);
    defer alloc.free(after_text);
    const after_gap_start = std.mem.find(u8, after_text, "RW_OLD_05").? + "RW_OLD_05".len;
    const after_gap_end = std.mem.find(u8, after_text, gap_anchor).?;
    try std.testing.expectEqualStrings(before_gap, after_text[after_gap_start..after_gap_end]);
    if (retry.utf8) {
        try std.testing.expectEqual(@as(usize, 48), std.mem.count(u8, after_text, "界"));
        try std.testing.expectEqual(@as(usize, 48), std.mem.count(u8, after_text, "é"));
        const before_end = std.mem.findLast(u8, before_text, "é").? + "é".len;
        const after_end = std.mem.findLast(u8, after_text, "é").? + "é".len;
        try std.testing.expectEqualStrings(before_text[before_end..std.mem.find(u8, before_text, "RW_ARTIFACTS").?], after_text[after_end..std.mem.find(u8, after_text, "RW_ARTIFACTS").?]);
    }
}

test "rewrite publication command retention preserves finalized rows through coordinator" {
    try checkRewritePublicationThroughCoordinator(.command_retention);
}

test "rewrite publication lifecycle retention preserves finalized rows through coordinator" {
    try checkRewritePublicationThroughCoordinator(.status_retention);
}

test "rewrite publication lifecycle shrink without pruning preserves finalized rows through coordinator" {
    try checkRewritePublicationThroughCoordinator(.status_shrink);
}

test "rewrite publication exports pruned finalized conversation rows before replacement" {
    try checkRewritePublicationThroughCoordinator(.removed_conversation);
}

test "rewrite publication retains finalized rows across mutations before the next frame" {
    try checkRewritePublicationRetry(.removed_conversation, .{ .mutate_before_frame = true, .drain = true });
}

test "rewrite publication retries accepted prefixes without duplicating finalized rows" {
    var frame_len: usize = 0;
    try checkRewritePublicationRetry(.removed_conversation, .{ .observed_frame_bytes = &frame_len });
    try std.testing.expect(frame_len > 128);
    for ([_]usize{ 0, 1, 16, 64, 128, frame_len - 1 }) |cut| {
        errdefer std.debug.print("publication cut={d} frame_len={d}\n", .{ cut, frame_len });
        try checkRewritePublicationRetry(.removed_conversation, .{ .accepted_bytes = cut, .mutate_before_retry = true, .drain = true });
    }
}

test "rewrite publication pending rows survive width changes" {
    try checkRewritePublicationRetry(.removed_conversation, .{ .resize_cols = 60, .drain = true });
    try checkRewritePublicationRetry(.removed_conversation, .{ .accepted_bytes = 64, .mutate_before_retry = true, .resize_cols = 100, .drain = true });
}

test "rewrite publication cancellation follows accepted export without losing finalized rows" {
    try checkRewritePublicationRetry(.removed_conversation, .{ .cancel = true, .accepted_bytes = 64, .mutate_before_retry = true, .drain = true });
}

test "rewrite publication first retirement survives the full transcript owner" {
    try checkRewritePublicationRetry(.removed_conversation, .{ .viewer = true, .drain = true });
    try checkRewritePublicationRetry(.removed_conversation, .{ .viewer = true, .resize_cols = 100, .drain = true });
}

test "rewrite publication preserves wrapped UTF8 through pending resize" {
    try checkRewritePublicationRetry(.removed_conversation, .{ .utf8 = true, .resize_cols = 40, .drain = true });
}

test "rewrite publication survives generic projection invalidation" {
    try checkRewritePublicationRetry(.removed_conversation, .{ .invalidate = true, .drain = true });
}

test "rewrite publication replaces a still mutable status after the drop" {
    try checkRewritePublicationRetry(.removed_conversation, .{ .update_status = true, .drain = true });
}

test "rewrite publication does not delay explicit clear or resume" {
    try checkRewritePublicationRetry(.removed_conversation, .{ .reset = .clear });
    try checkRewritePublicationRetry(.removed_conversation, .{ .reset = .session_resume });
}

test "core.app_render_runtime flushStartupResumeAnchorFrame commits first frame even when launch replies sit in stdin" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "resume-anchor.log", .{ .read = true });
    defer file.close(std.testing.io);
    var app = try initCoordinatorProjectionTestApp(alloc, file);
    defer app.deinit();
    app.terminal_client.source_running = false;
    try app.shell.initViewport(&app.metrics, 1);

    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &app.shell, 0, 1);
    defer projection.deinit();
    _ = try projection.appendRawClassified("RESUMED_LINE_1\nRESUMED_LINE_2", .unknown_raw);
    try projection.finalize();
    projection.install(&app.shell);

    // Simulate unread terminal bytes waiting in stdin/decoder during App.init.
    app.terminal_input_runtime.terminal_action_decoder.stage = 2;
    app.shell.render_requests.request(.first_frame);
    app.shell.suppress_input_pending_abort = true;
    defer app.shell.suppress_input_pending_abort = false;
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(app.shell.has_committed_frame);
    try std.testing.expect(!app.shell.flow_unwritten);
    try std.testing.expect((try file.length(std.testing.io)) > 0);
}

test "core.app_render_runtime a resumed history keeps the rows above fx's start row and writes every owed row through the coordinator" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { origin: u16, rows: u16, post_top: u16 }{
        .{ .origin = 1, .rows = 3, .post_top = 1 },
        .{ .origin = 5, .rows = 3, .post_top = 5 },
        .{ .origin = 5, .rows = 6, .post_top = 4 },
        .{ .origin = 8, .rows = 6, .post_top = 4 },
        .{ .origin = 1, .rows = 12, .post_top = 1 },
        .{ .origin = 5, .rows = 12, .post_top = 1 },
        .{ .origin = 1, .rows = 80, .post_top = 1 },
        .{ .origin = 5, .rows = 80, .post_top = 1 },
    };
    for (cases) |case| {
        errdefer std.debug.panic("resume origin={d} rows={d}", .{ case.origin, case.rows });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var file = try tmp.dir.createFile(std.testing.io, "resume-origin.log", .{ .read = true });
        defer file.close(std.testing.io);
        var app = try initCoordinatorProjectionTestApp(alloc, file);
        defer app.deinit();
        app.terminal_client.source_running = false;
        try app.shell.initViewport(&app.metrics, case.origin);

        var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &app.shell, 0, 1);
        defer projection.deinit();
        var flow: std.ArrayList(u8) = .empty;
        defer flow.deinit(alloc);
        for (0..case.rows) |i| {
            var buf: [32]u8 = undefined;
            try flow.appendSlice(alloc, try std.mem.print(
                &buf,
                "{s}ORIGIN_ROW_{d:0>3}",
                .{ if (i == 0) "" else "\n", i },
            ));
        }
        _ = try projection.appendRawClassified(flow.items, .unknown_raw);
        try projection.finalize();
        projection.install(&app.shell);
        try std.testing.expectEqual(.invalid, app.shell.transcriptCommitDiagnostic().state);
        var read_offset = try file.length(std.testing.io);

        // Interrupt actual preparation, not the coordinator's synthetic receipt stub.
        app.terminal_input_runtime.terminal_action_decoder.stage = 2;
        app.shell.render_requests.request(.first_frame);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        try std.testing.expectEqual(read_offset, try file.length(std.testing.io));
        try std.testing.expectEqual(case.origin, app.shell.owned_top_row);
        try std.testing.expectEqual(.invalid, app.shell.transcriptCommitDiagnostic().state);
        try std.testing.expect(app.shell.flow_unwritten);
        try std.testing.expect(app.shell.render_requests.hasPending());
        app.terminal_input_runtime.resetEscapeDecoder();

        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const first = try readCoordinatorFrameBytes(alloc, file, &read_offset);
        defer alloc.free(first);
        const history_rows: u32 = case.rows -| 9;
        // The first frame shows the live view and writes no history row.
        if (history_rows > 0) try std.testing.expect(std.mem.find(u8, first, "ORIGIN_ROW_000") == null);
        var physical = try vt_emulator.Grid.init(alloc, 80, 12);
        defer physical.deinit();
        var first_stats: vt_emulator.FeedStats = .{};
        try physical.feedWithStats(first, &first_stats);
        var physical_scroll_rows = first_stats.scroll_rows;
        try std.testing.expectEqual(case.post_top, app.shell.owned_top_row);
        try std.testing.expectEqual(case.post_top, app.shell.committed_frame_layout.transcript_area.top);
        try std.testing.expectEqual(@as(u32, 0), app.shell.transcriptCommitDiagnostic().history_visual_offset);

        // Later frames write the owed rows, oldest first, until none is owed.
        var frames: usize = 0;
        while (!resumedHistoryWritten(&app)) : (frames += 1) {
            if (frames == 10) return error.TestResumedHistoryNeverWritten;
            try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
            const next = try readCoordinatorFrameBytes(alloc, file, &read_offset);
            defer alloc.free(next);
            var next_stats: vt_emulator.FeedStats = .{};
            try physical.feedWithStats(next, &next_stats);
            physical_scroll_rows += next_stats.scroll_rows;
        }
        for (0..3) |_| {
            try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        }
        try std.testing.expectEqual(.stable, app.shell.transcriptCommitDiagnostic().state);
        try std.testing.expectEqual(history_rows, app.shell.transcriptCommitDiagnostic().history_visual_offset);
        // The rows above fx's start row reach scrollback first, then every
        // history row, and the live view starts right below them.
        try std.testing.expectEqual(history_rows + case.origin - case.post_top, physical_scroll_rows);
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try physical.rowTextTrimmed(case.post_top, &row);
        var expected_buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.mem.print(&expected_buf, "ORIGIN_ROW_{d:0>3}", .{history_rows}), row.items);
        try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, try std.mem.print(&expected_buf, "ORIGIN_ROW_{d:0>3}", .{case.rows - 1})));

        const anchor = app.shell.transcript_commit_state.stable;
        read_offset = try file.length(std.testing.io);
        try app.shell.writeTranscript(alloc, &app.metrics, "\nAFTER_RESUME", true);
        app.shell.render_requests.request(.transcript);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const appended = try readCoordinatorFrameBytes(alloc, file, &read_offset);
        defer alloc.free(appended);
        var cursor_buf: [32]u8 = undefined;
        const append_cursor = try std.mem.print(&cursor_buf, "\x1b[{d};{d}H", .{ anchor.cursor_row, anchor.cursor_col });
        if (history_rows > 0) {
            const suffix_start = std.mem.find(u8, appended, "AFTER_RESUME") orelse return error.MissingAppend;
            try std.testing.expect(std.mem.find(u8, appended[0..suffix_start], append_cursor) != null);
        }
        try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "AFTER_RESUME"));
    }
}

/// A resumed history's rows: how many, and how many filler bytes follow
/// each row's number.
const ResumedHistoryShape = struct {
    rows: usize = 300,
    filler: usize = 0,
};
const resumed_history_prompt = "SENT_WHILE_PUBLISHING";
const resumed_history_composer = "COMPOSER_LINE_ONE\nCOMPOSER_LINE_TWO\nCOMPOSER_LINE_THREE";
const resumed_history_typed = "TYPED_WHILE_OWED";
/// The bytes every grid fed while the frame that showed `.key_typed` text
/// was built and written.
var resumed_history_key_frame_fed: usize = 0;
/// Whether the frame that showed `.key_typed` text asked for the next frame.
var resumed_history_key_frame_asks_next: bool = false;
const resumed_history_notice: types.SemanticNotice = .{
    .topic = "session",
    .tone = .information,
    .body = "RESTORED_NOTICE a notice long enough to wrap over several rows of the eighty column " ++
        "terminal, as a restored prompt's notice can, so the transcript grows by more than one row " ++
        "in the frame right after the resumed history is handed off.",
};

/// What grows during a resume, or right after it.
const ResumeGrowth = enum {
    none,
    /// A prompt sent as Enter sends it, after the first frame: its card
    /// shows above the composer.
    prompt_card,
    /// A composer of several lines after the first frame, with nothing sent.
    taller_composer,
    /// A notice in the transcript right after the last history row is
    /// written, as a restored prompt's notice lands.
    notice_after_handoff,
    /// Text typed into the composer after the first frame, read as terminal
    /// input is.
    key_typed,
};

/// The resumed flow's first frame committed and no history row is owed.
fn resumedHistoryWritten(app: *const CoordinatorTestApp) bool {
    return !app.shell.flow_unwritten and
        !app.shell.historyCatchupPending() and
        app.shell.transcriptCommitDiagnostic().state == .stable;
}

/// Resumes `shape.rows` numbered rows into the 12-row coordinator terminal
/// and paints frames until every history row is written, with `growth`
/// applied. Appends the history rows each frame wrote into scrollback to
/// `frame_rows` and each frame's bytes to `frame_bytes`, and checks that
/// every row reached the terminal once, in order, above what grew.
fn publishResumedHistory(
    alloc: std.mem.Allocator,
    growth: ResumeGrowth,
    shape: ResumedHistoryShape,
    frame_rows: *std.ArrayList(u32),
    frame_bytes: *std.ArrayList(usize),
) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "resume-publication.log", .{ .read = true });
    defer file.close(std.testing.io);
    var app = try initCoordinatorProjectionTestApp(alloc, file);
    defer app.deinit();
    app.terminal_client.source_running = false;
    try app.shell.initViewport(&app.metrics, 1);

    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &app.shell, 0, 1);
    defer projection.deinit();
    var flow: std.ArrayList(u8) = .empty;
    defer flow.deinit(alloc);
    for (0..shape.rows) |i| {
        var buf: [32]u8 = undefined;
        try flow.appendSlice(alloc, try std.mem.print(
            &buf,
            "{s}HISTORY_ROW_{d:0>3}",
            .{ if (i == 0) "" else "\n", i },
        ));
        if (shape.filler > 0) {
            try flow.append(alloc, ' ');
            try flow.appendNTimes(alloc, 'x', shape.filler - 1);
        }
    }
    _ = try projection.appendRawClassified(flow.items, .unknown_raw);
    try projection.finalize();
    projection.install(&app.shell);

    var physical = try vt_emulator.Grid.init(alloc, 80, 12);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var scrollback: std.ArrayList(u8) = .empty;
    defer scrollback.deinit(alloc);
    var offset: u64 = 0;
    app.shell.render_requests.request(.first_frame);
    var settle_frames: usize = 0;
    var notice_added = false;
    while (settle_frames < 3) {
        if (frame_rows.items.len == 40) return error.TestResumePublicationNeverFinished;
        if (growth == .notice_after_handoff and !notice_added and
            frame_rows.items.len > 0 and resumedHistoryWritten(&app))
        {
            _ = try app.shell.appendSemanticNotice(alloc, resumed_history_notice);
            notice_added = true;
        }
        if (frame_rows.items.len == 1) switch (growth) {
            .none, .notice_after_handoff => {},
            .key_typed => {
                try app.input_runtime.edit_state.setText(alloc, resumed_history_typed);
                app.shell.render_requests.noteInputRead();
                app.shell.render_requests.request(.footer);
            },
            .prompt_card => app.agent().submission.pending = .{ .draft = .{
                .turn_id = 1,
                .prompt = try alloc.dupe(u8, resumed_history_prompt),
                .images = &.{},
                .skill_display_spans = &.{},
            } },
            .taller_composer => {
                try app.input_runtime.edit_state.setText(alloc, resumed_history_composer);
                app.shell.render_requests.request(.footer);
            },
        };
        const rows_before = std.mem.count(u8, scrollback.items, "\n");
        app.shell.render_requests.request(.transcript);
        const fed_before = vt_emulator.test_fed_bytes;
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        if (growth == .key_typed and frame_rows.items.len == 1) {
            resumed_history_key_frame_fed = vt_emulator.test_fed_bytes - fed_before;
            resumed_history_key_frame_asks_next = app.shell.render_requests.pending_reasons.contains(.transcript);
        }
        const bytes = try readCoordinatorFrameBytes(alloc, file, &offset);
        defer alloc.free(bytes);
        try feedRewritePublicationFrame(alloc, &physical, &scrollback, bytes);
        try frame_rows.append(alloc, @intCast(std.mem.count(u8, scrollback.items, "\n") - rows_before));
        try frame_bytes.append(alloc, bytes.len);
        if (resumedHistoryWritten(&app)) settle_frames += 1;
    }
    try std.testing.expectEqual(.stable, app.shell.transcriptCommitDiagnostic().state);

    const text = try rewritePublicationText(alloc, &physical, scrollback.items);
    defer alloc.free(text);
    var next_row: usize = 0;
    var last_row_end: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const label = "HISTORY_ROW_";
        if (!std.mem.startsWith(u8, line, label)) continue;
        // A gap or a repeat shows as the expected and the found row number.
        const number = line[label.len..];
        const number_end = std.mem.findScalar(u8, number, ' ') orelse number.len;
        try std.testing.expectEqual(next_row, try std.fmt.parseInt(usize, number[0..number_end], 10));
        next_row += 1;
        last_row_end = lines.index orelse text.len;
    }
    try std.testing.expectEqual(shape.rows, next_row);
    const grown = switch (growth) {
        .none => return,
        .prompt_card => resumed_history_prompt,
        .taller_composer => "COMPOSER_LINE_THREE",
        .notice_after_handoff => "RESTORED_NOTICE",
        .key_typed => resumed_history_typed,
    };
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, grown));
    try std.testing.expect(std.mem.find(u8, text, grown).? > last_row_end);
}

/// The first frame shows the live view and writes no history row; the next
/// frame writes the owed rows, which fit one byte budget, whatever grew.
fn expectHistoryRightAfterFirstFrame(frame_rows: []const u32) !void {
    try std.testing.expectEqual(@as(u32, 0), frame_rows[0]);
    try std.testing.expect(frame_rows[1] > 0);
}

test "core.app_render_runtime a prompt sent while resumed history is owed gets it written in the next frame" {
    const alloc = std.testing.allocator;
    var frame_rows: std.ArrayList(u32) = .empty;
    defer frame_rows.deinit(alloc);
    var frame_bytes: std.ArrayList(usize) = .empty;
    defer frame_bytes.deinit(alloc);
    errdefer std.debug.print("rows per frame: {any}\n", .{frame_rows.items});
    try publishResumedHistory(alloc, .prompt_card, .{}, &frame_rows, &frame_bytes);

    // Without this, the taller footer leaves the history waiting until the
    // turn ends, and the prompt's card waits with it.
    try expectHistoryRightAfterFirstFrame(frame_rows.items);
}

test "core.app_render_runtime a composer of several lines while resumed history is owed gets it written in the next frame" {
    const alloc = std.testing.allocator;
    var frame_rows: std.ArrayList(u32) = .empty;
    defer frame_rows.deinit(alloc);
    var frame_bytes: std.ArrayList(usize) = .empty;
    defer frame_bytes.deinit(alloc);
    errdefer std.debug.print("rows per frame: {any}\n", .{frame_rows.items});
    try publishResumedHistory(alloc, .taller_composer, .{}, &frame_rows, &frame_bytes);

    // No prompt was sent; the footer grew all the same.
    try expectHistoryRightAfterFirstFrame(frame_rows.items);
}

test "core.app_render_runtime a key read while resumed history is owed shows in a frame that writes no history row" {
    const alloc = std.testing.allocator;
    var frame_rows: std.ArrayList(u32) = .empty;
    defer frame_rows.deinit(alloc);
    var frame_bytes: std.ArrayList(usize) = .empty;
    defer frame_bytes.deinit(alloc);
    errdefer std.debug.print("rows per frame: {any} key frame fed: {d}\n", .{ frame_rows.items, resumed_history_key_frame_fed });
    // About 37 KiB of history: one byte budget, and more than a frame that
    // shows input feeds to prove the screen.
    try publishResumedHistory(alloc, .key_typed, .{ .rows = 600, .filler = 60 }, &frame_rows, &frame_bytes);

    // The first frame shows the view, the key's frame writes no history and
    // feeds no more than a screen's worth, and the next frame goes on.
    try std.testing.expectEqual(@as(u32, 0), frame_rows.items[0]);
    try std.testing.expectEqual(@as(u32, 0), frame_rows.items[1]);
    try std.testing.expect(frame_rows.items[2] > 0);
    try std.testing.expect(resumed_history_key_frame_fed < 16 * 1024);
    // It asks for the next frame itself, so the fill goes on with no key.
    try std.testing.expect(resumed_history_key_frame_asks_next);
}

test "core.app_render_runtime a notice right after resumed history is written leaves every history row in scrollback" {
    const alloc = std.testing.allocator;
    var frame_rows: std.ArrayList(u32) = .empty;
    defer frame_rows.deinit(alloc);
    var frame_bytes: std.ArrayList(usize) = .empty;
    defer frame_bytes.deinit(alloc);
    errdefer std.debug.print("rows per frame: {any}\n", .{frame_rows.items});
    // Without this, the frame after the last history row moves the screen
    // top down by the notice's rows without scrolling, and paints over the
    // last history rows before they reach scrollback.
    try publishResumedHistory(alloc, .notice_after_handoff, .{}, &frame_rows, &frame_bytes);
}

test "core.app_render_runtime resumed history larger than one byte budget writes one budget a frame" {
    const alloc = std.testing.allocator;
    var frame_rows: std.ArrayList(u32) = .empty;
    defer frame_rows.deinit(alloc);
    var frame_bytes: std.ArrayList(usize) = .empty;
    defer frame_bytes.deinit(alloc);
    errdefer std.debug.print("rows per frame: {any} bytes per frame: {any}\n", .{ frame_rows.items, frame_bytes.items });
    // About 150 KiB of history: more than one budget, so at least two frames.
    try publishResumedHistory(alloc, .none, .{ .rows = 2000, .filler = 60 }, &frame_rows, &frame_bytes);

    try std.testing.expectEqual(@as(u32, 0), frame_rows.items[0]);
    var writing_frames: usize = 0;
    for (frame_rows.items) |rows| {
        if (rows > 0) writing_frames += 1;
    }
    try std.testing.expect(writing_frames >= 2);
    // A frame holds one budget of history plus at most a 12x80 screen.
    for (frame_bytes.items) |bytes| {
        try std.testing.expect(bytes <= transcript_runtime.history_bytes_per_frame + 16 * 1024);
    }
}

test "core.app_render_runtime first requested startup frame commits through the ordinary coordinator" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "first-startup-frame.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    const layout: types.Layout = .{
        .rows = 12,
        .cols = 64,
        .content_bottom = 8,
        .divider_top_row = 9,
        .input_row = 10,
    };
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = layout,
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "startup frame content\n", true);

    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(app.shell.has_committed_frame);
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "startup frame content"));
    const first_len = try file.length(io_mod.getIo());
    try std.testing.expect(first_len > 0);

    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(first_len, try file.length(io_mod.getIo()));
}

test "core.app_render_runtime main skill menu origins share the inline footer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "skills-screen.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    const skills = [_]skill_runtime.Skill{.{
        .name = "pure-core",
        .description = "Keep data transformations pure.",
        .path = "/skills/pure-core/SKILL.md",
        .source = .global_fx,
    }};
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 14,
                .cols = 72,
                .content_bottom = 10,
                .divider_top_row = 11,
                .input_row = 12,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.input_runtime.edit_state.input.appendSlice(alloc, "$pure");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    app.skills.items = @constCast(&skills);
    app.skills.openMenuAt(.dollar, .{ .start = 0, .end = app.input_runtime.edit_state.input.items.len }, app.input_runtime.edit_state.input.items);
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "transcript stays visible behind the picker\n", true);

    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "$pure"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "pure-core"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "transcript stays visible"));

    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
        .id = 42,
        .label = "web_search latest Zig release",
    }));
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(
        app.shell.shadow_vt.?.*,
        "Would you like to allow this action?",
    ));

    app.agent().approval_prompt.clear(alloc);
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Skills   < All >"));

    const options = [_]types.QuestionOption{
        .{ .label = "Inspect repo state", .description = null },
        .{ .label = "Keep going", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "What should fx do next?", .options = &options },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Inspect repo state"));

    app.agent().question_prompt.discard(alloc, "test_cleanup");
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Skills   < All >"));

    try app.shell.writeTranscript(alloc, &app.metrics, "background transcript update\n", true);
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "background transcript update"));

    app.shell.layout = .{
        .rows = 10,
        .cols = 48,
        .content_bottom = 6,
        .divider_top_row = 7,
        .input_row = 8,
    };
    app.shell.render_requests.request(.resize);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expectEqual(@as(u16, 48), app.shell.shadow_vt.?.cols);
    try std.testing.expectEqual(@as(u16, 10), app.shell.shadow_vt.?.rows);
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "pure-core"));

    app.skills.closeMenu();
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "transcript stays visible"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "background transcript update"));

    app.skills.openMenu(app.input_runtime.edit_state.input.items);
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "pure-core"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "transcript stays visible"));

    app.skills.closeMenu();
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());

    var read_offset: u64 = 0;
    const terminal_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(terminal_bytes);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, terminal_bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, terminal_bytes, "\x1b[?1049l"));
}

test "core.app_render_runtime settings help and resume menus share the inline footer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "inline-catalog-menus.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 100,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "catalog transcript remains visible\n", true);

    app.input_runtime.settings_menu.open();
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "catalog transcript remains visible"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Settings"));

    app.input_runtime.settings_menu.close();
    app.input_runtime.help_menu.open();
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "catalog transcript remains visible"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Commands 1"));

    app.input_runtime.help_menu.close();
    app.agent().session_persistence.session_picker.active = true;
    app.agent().session_persistence.session_picker.load_state = .loading;
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "catalog transcript remains visible"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Loading sessions"));

    var read_offset: u64 = 0;
    const terminal_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(terminal_bytes);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, terminal_bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, terminal_bytes, "\x1b[?1049l"));
}

test "core.app_render_runtime roomy resume footer paints twenty VT session rows" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "resume-twenty-inline.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var summaries: [25]@import("../session/session_store.zig").SessionSummary = undefined;
    for (&summaries) |*summary| {
        summary.* = .{
            .id = @constCast("session-id"),
            .workspace_root = @constCast("/workspace"),
            .title = @constCast("Responsive session title"),
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .conversation_language = .literal("en"),
            .history_len = 1,
        };
    }
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 32,
                .cols = 120,
                .content_bottom = 28,
                .divider_top_row = 29,
                .input_row = 30,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    app.agent().session_persistence.session_picker.active = true;
    app.agent().session_persistence.session_picker.load_state = .ready;
    app.agent().session_persistence.session_picker.summaries.items = summaries[0..];
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "twenty-row transcript remains visible\n", true);

    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    var matching_rows: usize = 0;
    var row_text_buf: std.ArrayList(u8) = .empty;
    defer row_text_buf.deinit(alloc);
    var row: u16 = 1;
    while (row <= app.shell.shadow_vt.?.rows) : (row += 1) {
        row_text_buf.clearRetainingCapacity();
        try app.shell.shadow_vt.?.rowTextTrimmed(row, &row_text_buf);
        if (std.mem.find(u8, row_text_buf.items, "Responsive session title") != null) {
            matching_rows += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 20), matching_rows);
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "twenty-row transcript remains visible"));
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());

    app.agent().session_persistence.session_picker.active = false;
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Responsive session title")));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "twenty-row transcript remains visible"));
}

test "core.app_render_runtime compaction row shows its count and its own clock in the VT, then the turn row goes on" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]u16{ 120, 28 }) |cols| {
        var file = try tmp.dir.createFile(std.testing.io, "compaction-row-vt.log", .{ .read = true });
        defer file.close(io_mod.getIo());
        var app = try CoordinatorTestApp.init(.{
            .alloc = alloc,
            .shell = .{
                .stdout_file = file,
                .layout = .{
                    .rows = 24,
                    .cols = cols,
                    .content_bottom = 20,
                    .divider_top_row = 21,
                    .input_row = 22,
                },
                .owned_top_row = 1,
                .viewport_top_row = 1,
            },
        });
        defer app.deinit();
        try app.selected_model.appendSlice(alloc, "test-model");
        try app.shell.initBacking(alloc);
        try app.shell.enableShadowVt(alloc);
        try app.shell.writeTranscript(alloc, &app.metrics, "earlier turn output\n", true);

        // 10m15s into the turn a compaction began 12 s ago. Each mark sits
        // 50 ms past a whole second, so the shown second holds for 950 ms.
        var now = io_mod.milliTimestamp();
        const began = now - 12_050;
        app.agent().stream = .{ .active = true, .phase = .thinking, .turn_started_ms = began - 615_000 };
        const id = app.agent().worker.compaction.begin(.automatic, 1, began);
        app.agent().worker.compaction.running(id, .summary);
        app.agent().worker.compaction.written(id, 66, now);
        activity_status.syncWaitingClock(&app.agent().stream, turn_clock.waits(false, app.agent().worker.compactionActivitySnapshot()), began);
        app.shell.render_requests.request(.footer);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const grid = app.shell.shadow_vt.?;
        // The compaction's count and its own clock replace the turn row,
        // whole even on a narrow row.
        try std.testing.expect(try coordinatorGridContains(grid.*, "• Compacting 66% (12s)"));
        try std.testing.expect(!(try coordinatorGridContains(grid.*, "Thinking")));
        try std.testing.expect(try coordinatorGridContains(grid.*, "earlier turn output"));

        // The compaction ends; syncState resumes the turn clock.
        now = io_mod.milliTimestamp();
        app.agent().worker.compaction.settle(id, .{ .outcome = .succeeded, .stage = .publication, .publication = .committed }, now);
        activity_status.syncWaitingClock(&app.agent().stream, turn_clock.waits(false, app.agent().worker.compactionActivitySnapshot()), now);
        app.shell.render_requests.request(.footer);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        // The turn goes on from the 10m15s it showed when compaction began.
        try std.testing.expect(try coordinatorGridContains(grid.*, "• Thinking (10m15s)"));
        try std.testing.expect(!(try coordinatorGridContains(grid.*, "Compacting")));
    }
}

test "core.app_render_runtime inline menus survive the VT size and resize matrix" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "inline-menu-size-matrix.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    const skills = [_]skill_runtime.Skill{
        .{ .name = "one", .description = "", .path = "/skills/one/SKILL.md", .source = .global_fx },
        .{ .name = "two", .description = "", .path = "/skills/two/SKILL.md", .source = .global_fx },
        .{ .name = "three", .description = "", .path = "/skills/three/SKILL.md", .source = .global_fx },
        .{ .name = "four", .description = "", .path = "/skills/four/SKILL.md", .source = .global_fx },
        .{ .name = "five", .description = "", .path = "/skills/five/SKILL.md", .source = .global_fx },
        .{ .name = "six", .description = "", .path = "/skills/six/SKILL.md", .source = .global_fx },
        .{ .name = "seven", .description = "", .path = "/skills/seven/SKILL.md", .source = .global_fx },
    };
    var summaries: [25]@import("../session/session_store.zig").SessionSummary = undefined;
    for (&summaries) |*summary| {
        summary.* = .{
            .id = @constCast("session-id"),
            .workspace_root = @constCast("/workspace"),
            .title = @constCast("Responsive session title"),
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .conversation_language = .literal("en"),
            .history_len = 1,
        };
    }

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 100,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    app.skills.items = @constCast(&skills);
    app.agent().session_persistence.session_picker.summaries.items = summaries[0..];
    app.agent().session_persistence.session_picker.load_state = .ready;
    app.agent().session_persistence.session_picker.has_more = true;
    for (0..25) |index| {
        const id = if (index == 24) "provider/selected-model" else "provider/model";
        try app.model_cache.menu.items.append(alloc, .{
            .id = try alloc.dupe(u8, id),
            .provider = "provider",
            .capabilities = .{},
        });
    }
    app.model_cache.menu.load_state = .ready;
    app.model_cache.menu.selected_index = 24;
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "inline menu matrix transcript\n", true);

    const MenuKind = enum { slash, skills, settings, help, sessions, models };
    const menu_cases = [_]struct {
        kind: MenuKind,
        visible_text: []const u8,
    }{
        .{ .kind = .slash, .visible_text = "/help" },
        .{ .kind = .skills, .visible_text = "one" },
        .{ .kind = .settings, .visible_text = "Status line context" },
        .{ .kind = .help, .visible_text = "/help" },
        .{ .kind = .sessions, .visible_text = "Responsive" },
        .{ .kind = .models, .visible_text = "selected-model" },
    };
    const geometries = [_]struct { cols: u16, rows: u16 }{
        .{ .cols = 40, .rows = 6 },
        .{ .cols = 60, .rows = 12 },
        .{ .cols = 100, .rows = 24 },
        .{ .cols = 140, .rows = 32 },
        .{ .cols = 220, .rows = 60 },
        .{ .cols = 60, .rows = 12 },
        .{ .cols = 100, .rows = 24 },
    };

    for (menu_cases) |menu_case| {
        app.skills.closeMenu();
        app.input_runtime.settings_menu.close();
        app.input_runtime.help_menu.close();
        app.agent().session_persistence.session_picker.active = false;
        app.model_cache.menu.active = false;
        try app.input_runtime.textReplacementState().replace(alloc, "");
        switch (menu_case.kind) {
            .slash => try app.input_runtime.textReplacementState().replace(alloc, "/"),
            .skills => app.skills.openMenu(app.input_runtime.edit_state.input.items),
            .settings => app.input_runtime.settings_menu.open(),
            .help => app.input_runtime.help_menu.open(),
            .sessions => app.agent().session_persistence.session_picker.active = true,
            .models => app.model_cache.menu.active = true,
        }

        for (geometries) |geometry| {
            app.shell.layout = .{
                .rows = geometry.rows,
                .cols = geometry.cols,
                .content_bottom = geometry.rows -| 4,
                .divider_top_row = geometry.rows -| 3,
                .input_row = geometry.rows -| 2,
            };
            app.shell.render_requests.request(.resize);
            try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

            try std.testing.expectEqual(geometry.cols, app.shell.shadow_vt.?.cols);
            try std.testing.expectEqual(geometry.rows, app.shell.shadow_vt.?.rows);
            try std.testing.expect(!app.terminal.catalogMenuScreenActive());
            try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, menu_case.visible_text));
            try std.testing.expect(app.shell.footer_viewport.geometry.top >= 1);
            try std.testing.expect(app.shell.footer_viewport.geometry.hint <= geometry.rows);
            if (geometry.rows >= 12) {
                try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "inline menu matrix transcript"));
            }
        }
    }

    app.skills.closeMenu();
    app.input_runtime.settings_menu.close();
    app.input_runtime.help_menu.close();
    app.agent().session_persistence.session_picker.active = false;
    app.model_cache.menu.active = false;
    try app.input_runtime.textReplacementState().replace(alloc, "");
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(@as(u16, 0), app.shell.extra_input_rows);
    try std.testing.expect(!(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Responsive session title")));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "inline menu matrix transcript"));

    var read_offset: u64 = 0;
    const terminal_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(terminal_bytes);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, terminal_bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, terminal_bytes, "\x1b[?1049l"));
}

test "core.app_render_runtime active setup hub stays on the inline transcript surface" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "setup-inline.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 18,
                .cols = 90,
                .content_bottom = 14,
                .divider_top_row = 15,
                .input_row = 16,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    app.auth.openPicker(alloc);
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "setup transcript stays behind\n", true);

    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Setup"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Connections"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Credential source"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "enter open"));
    try std.testing.expect(!(try coordinatorGridContains(app.shell.shadow_vt.?.*, "test-model")));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "setup transcript stays behind"));

    app.auth.closePicker(alloc);
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "setup transcript stays behind"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "test-model"));
}

test "core.app_render_runtime inline model catalog survives modal preemption and close" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "models-screen.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 14,
                .cols = 72,
                .content_bottom = 10,
                .divider_top_row = 11,
                .input_row = 12,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "current/model");
    app.model_cache.menu.active = true;
    app.model_cache.menu.load_state = .loading;
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "model catalog transcript stays behind\n", true);

    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Models   < All >"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Loading models"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "model catalog transcript stays behind"));

    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
        .id = 84,
        .label = "web_search latest model metadata",
    }));
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Would you like to allow this action?"));

    app.agent().approval_prompt.clear(alloc);
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Loading models"));

    app.model_cache.closeMenu();
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "model catalog transcript stays behind"));

    var read_offset: u64 = 0;
    const terminal_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(terminal_bytes);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, terminal_bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, terminal_bytes, "\x1b[?1049l"));
}

test "core.app_render_runtime file approval returns to the preserved inline skills menu" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "skills-file-approval.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    const skills = [_]skill_runtime.Skill{.{
        .name = "pure-core",
        .description = "Keep data transformations pure.",
        .path = "/skills/pure-core/SKILL.md",
        .source = .global_fx,
    }};
    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "after" },
    };
    const request: permission_request.PermissionRequest = .{
        .id = 44,
        .label = "write_file note.txt",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .preview = .{
                .path = "note.txt",
                .lines = &preview_lines,
                .additions = 1,
                .deletions = 0,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
    var review = try diff_mod.FileReview.init(alloc, "", "after\n");
    defer review.deinit(alloc);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 14,
                .cols = 72,
                .content_bottom = 10,
                .divider_top_row = 11,
                .input_row = 12,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.input_runtime.edit_state.input.appendSlice(alloc, "$pure");
    app.input_runtime.edit_state.cursor = app.input_runtime.edit_state.input.items.len;
    app.skills.items = @constCast(&skills);
    app.skills.openMenuAt(.dollar, .{ .start = 0, .end = app.input_runtime.edit_state.input.items.len }, app.input_runtime.edit_state.input.items);
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "transcript behind inline skills\n", true);

    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.terminal.catalogMenuScreenActive());

    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, request));
    try std.testing.expect(app.agent().approval_prompt.adoptReview(alloc, app.agent().approval_prompt.request.?.id, &review, try diff_mod.OwnedReview.init(alloc, &review)));
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.file_approval, app.terminal.alternate_screen_owner);
    try std.testing.expectEqualStrings("$pure", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("pure", app.skills.menu.query(app.input_runtime.edit_state.input.items));

    app.agent().approval_prompt.clear(alloc);
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.none, app.terminal.alternate_screen_owner);
    try std.testing.expectEqualStrings("$pure", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("pure", app.skills.menu.query(app.input_runtime.edit_state.input.items));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Skills   < All >"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "transcript behind inline skills"));

    app.skills.closeMenu();
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.none, app.terminal.alternate_screen_owner);
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "transcript behind inline skills"));
}

test "core.app_render_runtime file approval omits active pending write so prompt and reply stay visible across resize" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "file-approval-omits-pending.out",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "visibility-marker" },
    };
    const request: permission_request.PermissionRequest = .{
        .id = 88,
        .label = "write_file combining-visibility.txt",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .preview = .{
                .path = "combining-visibility.txt",
                .lines = &preview_lines,
                .additions = 1,
                .deletions = 0,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
    var review = try diff_mod.FileReview.init(alloc, "", "visibility-marker\n");
    defer review.deinit(alloc);

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 16,
                .cols = 70,
                .content_bottom = 12,
                .divider_top_row = 13,
                .input_row = 14,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "┃ Create the combining fixture\n", .unknown_raw);
    _ = try app.shell.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "w_comb" },
        .tool_name = "write_file",
        .activity_kind = .write,
        .arguments_json = "{\"path\":\"combining-visibility.txt\",\"content\":\"visibility-marker\\n\"}",
    } });
    _ = try app.shell.applyToolLifecycle(alloc, .{ .progress = .{
        .id = .{ .turn_id = 1, .call_id = "w_comb" },
        .text = "Writing combining-visibility.txt",
    } });

    // Subagent and command approvals must not hide the active session's pending file row.
    var subagent_request = request;
    subagent_request.origin = .{ .subagent = "helper" };
    try std.testing.expectEqual(
        @as(?u32, null),
        Runtime(CoordinatorTestApp).omittedPendingApprovalEntryId(&app.shell, alloc, subagent_request),
    );
    const command_request: permission_request.PermissionRequest = .{
        .id = 89,
        .label = "shell.run echo hi",
        .command = "echo hi",
    };
    try std.testing.expectEqual(
        @as(?u32, null),
        Runtime(CoordinatorTestApp).omittedPendingApprovalEntryId(&app.shell, alloc, command_request),
    );
    try std.testing.expect(
        Runtime(CoordinatorTestApp).omittedPendingApprovalEntryId(&app.shell, alloc, request) != null,
    );

    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, request));
    try std.testing.expect(app.agent().approval_prompt.adoptReview(
        alloc,
        app.agent().approval_prompt.request.?.id,
        &review,
        try diff_mod.OwnedReview.init(alloc, &review),
    ));
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    // At 70x16, omitting the active pending write keeps the prompt and review visible.
    try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.file_approval, app.terminal.alternate_screen_owner);
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Create the combining fixture"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "visibility-marker"));
    try std.testing.expect(!try coordinatorGridContains(app.shell.shadow_vt.?.*, "Writing combining-visibility.txt"));

    // With an assistant reply too, resizing to 70x18 shows prompt, reply, and approval without pending duplication.
    app.agent().approval_prompt.clear(alloc);
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "  I will write that file now.\n", .unknown_raw);
    app.shell.layout = .{
        .rows = 18,
        .cols = 70,
        .content_bottom = 14,
        .divider_top_row = 15,
        .input_row = 16,
    };
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, request));
    try std.testing.expect(app.agent().approval_prompt.adoptReview(
        alloc,
        app.agent().approval_prompt.request.?.id,
        &review,
        try diff_mod.OwnedReview.init(alloc, &review),
    ));
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "Create the combining fixture"));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "I will write that file now."));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "visibility-marker"));
    try std.testing.expect(!try coordinatorGridContains(app.shell.shadow_vt.?.*, "Writing combining-visibility.txt"));
}

test "core.app_render_runtime file approvals commit the alternate screen for each request" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "identity-only-modal.log",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    const preview_lines = [_]diff_mod.PreviewLine{
        .{
            .op = .deletion,
            .old_line = 2,
            .text = "before",
        },
        .{
            .op = .addition,
            .new_line = 2,
            .text = "after",
        },
    };
    const request_a: permission_request.PermissionRequest = .{
        .id = 41,
        .label = "file_mutation",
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
    };
    var review = try diff_mod.FileReview.init(alloc, "before\n", "after\n");
    defer review.deinit(alloc);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(
        alloc,
        request_a,
    ));
    try std.testing.expect(app.agent().approval_prompt.adoptReview(alloc, app.agent().approval_prompt.request.?.id, &review, try diff_mod.OwnedReview.init(alloc, &review)));

    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const first_len = try file.length(io_mod.getIo());
    try std.testing.expect(first_len > 0);
    try std.testing.expect(app.terminal.fileApprovalScreenActive());
    try std.testing.expect(!app.approval_screen.screen_commit.?.document_scrollable);
    try std.testing.expect(app.terminal.alternate_mouse_tracking_active);
    try std.testing.expect(approval_screen.approvalAffirmativeReadyFrom(
        &app.shell,
        app.agent().approval_prompt.projection().?,
        app.agent().approval_prompt.decision.choice_index,
        &app.approval_screen,
    ));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "after"));

    app.shell.layout.rows = 20;
    app.shell.layout.cols = 80;
    app.shell.render_requests.request(.resize);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const resized_len = try file.length(io_mod.getIo());
    try std.testing.expect(resized_len > first_len);
    try std.testing.expectEqual(@as(u16, 80), app.shell.shadow_vt.?.cols);
    try std.testing.expectEqual(@as(u16, 20), app.shell.shadow_vt.?.rows);
    try std.testing.expect(approval_screen.approvalAffirmativeReadyFrom(
        &app.shell,
        app.agent().approval_prompt.projection().?,
        app.agent().approval_prompt.decision.choice_index,
        &app.approval_screen,
    ));

    var request_b = request_a;
    request_b.id = 42;
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(
        alloc,
        request_b,
    ));
    try std.testing.expect(app.agent().approval_prompt.adoptReview(alloc, app.agent().approval_prompt.request.?.id, &review, try diff_mod.OwnedReview.init(alloc, &review)));
    app.shell.render_requests.request(.modal);
    try std.testing.expect(!approval_screen.approvalAffirmativeReadyFrom(
        &app.shell,
        app.agent().approval_prompt.projection().?,
        app.agent().approval_prompt.decision.choice_index,
        &app.approval_screen,
    ));

    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect((try file.length(io_mod.getIo())) > resized_len);
    try std.testing.expect(!app.shell.render_requests.hasPending());
    try std.testing.expect(approval_screen.approvalAffirmativeReadyFrom(
        &app.shell,
        app.agent().approval_prompt.projection().?,
        app.agent().approval_prompt.decision.choice_index,
        &app.approval_screen,
    ));
    try std.testing.expectEqual(@as(u64, 42), app.approval_screen.screen_commit.?.request_id);
    try std.testing.expect(app.terminal.fileApprovalScreenActive());
    try std.testing.expect(app.terminal.alternate_mouse_tracking_active);

    var read_offset: u64 = 0;
    const terminal_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(terminal_bytes);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049h"),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049l"),
    );
}

test "core.app_render_runtime restores file review before rendering a generic approval inline" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "file-to-generic-approval.log",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "after" },
    };
    const file_request: permission_request.PermissionRequest = .{
        .id = 41,
        .label = "file_mutation",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .preview = .{
                .path = "note.txt",
                .lines = &preview_lines,
                .additions = 1,
                .deletions = 0,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
    const generic_request: permission_request.PermissionRequest = .{
        .id = 42,
        .label = "web_search latest Zig release",
    };
    var review = try diff_mod.FileReview.init(alloc, "", "after\n");
    defer review.deinit(alloc);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, file_request));
    try std.testing.expect(app.agent().approval_prompt.adoptReview(alloc, app.agent().approval_prompt.request.?.id, &review, try diff_mod.OwnedReview.init(alloc, &review)));

    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(app.terminal.fileApprovalScreenActive());
    try std.testing.expect(app.terminal.alternate_mouse_tracking_active);

    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, generic_request));
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.fileApprovalScreenActive());
    try std.testing.expect(!app.terminal.alternate_mouse_tracking_active);
    try std.testing.expect(!app.shell.render_requests.hasReason(.external_damage));
    try std.testing.expect(try coordinatorGridContains(
        app.shell.shadow_vt.?.*,
        "Would you like to allow this action?",
    ));

    var read_offset: u64 = 0;
    const terminal_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(terminal_bytes);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049h"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049l"),
    );
}

test "a frame stopped for input before it writes keeps an inline approval shown" {
    if (comptime @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "inline-approval-input-pending.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
        .id = 42,
        .label = "web_search latest Zig release",
    }));
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(@as(u64, 42), app.approval_screen.screen_commit.?.request_id);

    const byte = [_]u8{'x'};
    try std.testing.expectEqual(@as(isize, 1), std.c.write(app.idle_input[1], &byte, 1));
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.shell.render_requests.consecutive_input_pending_aborts);
    try std.testing.expectEqual(@as(u64, 42), app.approval_screen.screen_commit.?.request_id);
}

test "core.app_render_runtime generic approval exits the full transcript screen before rendering inline" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "full-transcript-to-generic-approval.log",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "prior transcript\n", true);
    try app_lifecycle.openFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);

    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, .{
        .id = 42,
        .label = "shell.run sh -c 'printf approval'",
    }));
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
    try std.testing.expect(!app.shell.fullTranscriptActive());
    try std.testing.expect(try coordinatorGridContains(
        app.shell.shadow_vt.?.*,
        "Would you like to run the following command?",
    ));

    var read_offset: u64 = 0;
    const terminal_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(terminal_bytes);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049h"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049l"),
    );
}

test "core.app_render_runtime question prompt exits the full transcript screen before rendering inline" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "full-transcript-to-question.log",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "prior transcript\n", true);
    try app_lifecycle.openFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);

    const options = [_]types.QuestionOption{
        .{ .label = "Inspect repo state", .description = null },
        .{ .label = "Keep going", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "What should fx do next?", .options = &options },
    };
    try app.agent().question_prompt.syncFrom(alloc, &entries);

    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
    try std.testing.expect(!app.shell.fullTranscriptActive());
    try std.testing.expect(app.shell.has_committed_frame);
    try std.testing.expect(try coordinatorGridContains(
        app.shell.shadow_vt.?.*,
        "Inspect repo state",
    ));

    var read_offset: u64 = 0;
    const terminal_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(terminal_bytes);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049h"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049l"),
    );
}

test "core.app_render_runtime file approval takes over the full transcript alternate screen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "full-transcript-to-file-approval.log",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "after" },
    };
    const request: permission_request.PermissionRequest = .{
        .id = 43,
        .label = "write_file note.txt",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .preview = .{
                .path = "note.txt",
                .lines = &preview_lines,
                .additions = 1,
                .deletions = 0,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
    var review = try diff_mod.FileReview.init(alloc, "", "after\n");
    defer review.deinit(alloc);
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "prior transcript\n", true);
    try app_lifecycle.openFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, request));
    try std.testing.expect(app.agent().approval_prompt.adoptReview(alloc, app.agent().approval_prompt.request.?.id, &review, try diff_mod.OwnedReview.init(alloc, &review)));

    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
    try std.testing.expect(app.terminal.fileApprovalScreenActive());
    try std.testing.expect(!app.shell.fullTranscriptActive());
    try std.testing.expect(approval_screen.approvalAffirmativeReadyFrom(
        &app.shell,
        app.agent().approval_prompt.projection().?,
        app.agent().approval_prompt.decision.choice_index,
        &app.approval_screen,
    ));
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "after"));

    var read_offset: u64 = 0;
    const terminal_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(terminal_bytes);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049h"),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049l"),
    );
}

test "core.app_render_runtime lifecycle rewrite recovers normal buffer after file rejection" {
    const approval_input_runtime = @import("input_approval_runtime.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "lifecycle-rewrite-file-rejection.log",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);

    try app.shell.writeTranscript(alloc, &app.metrics, "setup sentinel\n", true);
    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "streaming-command" };
    _ = try app.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = lifecycle_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"stream\"}",
    } });
    try app.shell.writeTranscript(
        alloc,
        &app.metrics,
        text_utils.repeat("retained assistant history\n", 64),
        true,
    );
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const committed_before = app.shell.transcriptCommitDiagnostic();
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        committed_before.state,
    );
    try std.testing.expect((committed_before.stable_start_line orelse 0) > 0);

    try app_lifecycle.openFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try app.shell.writeTranscript(alloc, &app.metrics, "stream completed\n", true);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    _ = try app.shell.applyToolLifecyclePreservingNormalBufferAnchor(
        alloc,
        .{ .terminal = .{
            .id = lifecycle_id,
            .outcome = .{ .kind = .completed, .summary = "Streaming command completed" },
            .result = "stream completed",
        } },
    );
    const state_after_rewrite = app.shell.transcriptCommitDiagnostic().state;

    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "pending" },
    };
    const request: permission_request.PermissionRequest = .{
        .id = 72,
        .label = "write_file pending.txt",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .preview = .{
                .path = "pending.txt",
                .lines = &preview_lines,
                .additions = 1,
                .deletions = 0,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
    var review = try diff_mod.FileReview.init(alloc, "", "pending\n");
    defer review.deinit(alloc);
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, request));
    try std.testing.expect(app.agent().approval_prompt.adoptReview(alloc, app.agent().approval_prompt.request.?.id, &review, try diff_mod.OwnedReview.init(alloc, &review)));
    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(app.terminal.fileApprovalScreenActive());

    try std.testing.expect((try approval_input_runtime.ApprovalRuntime(CoordinatorTestApp).handlePermissionActionBounded(
        &app,
        (&app).agent(),
        .{ .number = 2 },
        4096,
    )) == .consumed);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expectEqual(types.ToolPermissionDecision.deny, app.agent().worker.submitted_permission.?);
    try std.testing.expect(!app.terminal.fileApprovalScreenActive());
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        state_after_rewrite,
    );
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "stream completed"));
}

test "core.app_render_runtime full transcript defers repaint until its page is ready" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "full-transcript-deferred-frame.log",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(
        alloc,
        &app.metrics,
        text_utils.repeat("historical transcript row\n", 512) ++ "FULL_ASYNC_SENTINEL\n",
        true,
    );
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try app_lifecycle.openFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!try coordinatorGridContains(
        app.shell.shadow_vt.?.*,
        "Preparing full detail",
    ));

    // A time limit, not a count of polls: on a busy machine the page-load
    // thread can stay unscheduled for a long time.
    const prepared_deadline_ms = io_mod.milliTimestamp() + 10_000;
    while (io_mod.milliTimestamp() < prepared_deadline_ms) {
        _ = try app.shell.pollFullTranscriptPageLoad();
        if (app.shell.fullTranscriptPreparedForOpen()) break;
        io_mod.sleep(std.time.ns_per_ms);
    }
    try std.testing.expect(app.shell.fullTranscriptPreparedForOpen());
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(try coordinatorGridContains(
        app.shell.shadow_vt.?.*,
        "FULL_ASYNC_SENTINEL",
    ));
}

test "core.app_render_runtime full transcript resize defers history reset until primary restoration" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "full-transcript-changed-resize-recovery.log",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);

    try app.shell.writeTranscript(
        alloc,
        &app.metrics,
        text_utils.repeat("old primary history\n", 256),
        true,
    );
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try app_lifecycle.openFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    app.shell.layout = .{
        .rows = 18,
        .cols = 72,
        .content_bottom = 14,
        .divider_top_row = 15,
        .input_row = 16,
    };
    try app.shell.requestTerminalResetAfterResize(&app.metrics, null);
    var read_offset = try file.length(io_mod.getIo());
    try app.shell.writeTranscript(
        alloc,
        &app.metrics,
        "new output while review is open\n",
        true,
    );
    // A time limit, not a count of polls: on a busy machine the page-load
    // thread can stay unscheduled for a long time.
    const prepared_deadline_ms = io_mod.milliTimestamp() + 10_000;
    while (io_mod.milliTimestamp() < prepared_deadline_ms) {
        try app.shell.prewarmFullTranscriptPage(null, null);
        _ = try app.shell.pollFullTranscriptPageLoad();
        if (app.shell.fullTranscriptPreparedForOpen()) break;
        io_mod.sleep(std.time.ns_per_ms);
    }
    try std.testing.expect(app.shell.fullTranscriptPreparedForOpen());
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const resize_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(resize_bytes);
    try std.testing.expect(app.terminal.fullTranscriptScreenActive());
    try std.testing.expect(resize_bytes.len > 0);
    try std.testing.expect(std.mem.find(u8, resize_bytes, "\x1b[3J") == null);

    try app_lifecycle.closeFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const close_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(close_bytes);

    try std.testing.expect(std.mem.find(u8, close_bytes, "\x1b[3J") != null);
    try std.testing.expect(close_bytes.len < 16 * 1024);
    try std.testing.expect(try coordinatorGridContains(
        app.shell.shadow_vt.?.*,
        "new output while review is open",
    ));
    try std.testing.expect(!app.shell.terminal_reset_pending);
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        app.shell.transcriptCommitDiagnostic().state,
    );
}

test "core.app_render_runtime exits terminal-only full transcript state before normal render" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "terminal-only-full-transcript.log",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "prior transcript\n", true);
    try app_lifecycle.openFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
    app.shell.closeFullTranscriptState();
    try std.testing.expect(app.terminal.fullTranscriptScreenActive());
    try std.testing.expect(!app.shell.fullTranscriptActive());

    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.fullTranscriptScreenActive());
    try std.testing.expect(!app.shell.fullTranscriptActive());
    try std.testing.expect(try coordinatorGridContains(
        app.shell.shadow_vt.?.*,
        "prior transcript",
    ));

    var read_offset: u64 = 0;
    const terminal_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(terminal_bytes);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049h"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_bytes, "\x1b[?1049l"),
    );
}

test "core.app_render_runtime approval screen failure denies after leaving alternate mode" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(
        std.testing.io,
        "approval-screen-failure.log",
        .{ .read = true },
    );
    defer file.close(io_mod.getIo());

    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "after" },
    };
    const request: permission_request.PermissionRequest = .{
        .id = 73,
        .label = "file_mutation",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .preview = .{
                .path = "note.txt",
                .lines = &preview_lines,
                .additions = 1,
                .deletions = 0,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{
                .rows = 24,
                .cols = 96,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, request));

    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(!app.terminal.fileApprovalScreenActive());
    try std.testing.expect(!app.agent().approval_prompt.isActive());
    try std.testing.expect(!app.shell.render_requests.hasReason(.external_damage));
    try std.testing.expectEqual(
        types.ToolPermissionDecision.deny,
        app.agent().worker.submitted_permission.?,
    );
}

/// A file of rows of characters of three bytes, each nearly as wide as a
/// 240-column terminal, so its approval screen paints over 16 KiB.
const large_approval_file = text_utils.repeat(text_utils.repeat("日本語テスト", 18) ++ "\n", 120);

fn largeApprovalRequest(id: u64) permission_request.PermissionRequest {
    return .{
        .id = id,
        .label = "file_mutation",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .preview = .{
                .path = "big.txt",
                .lines = &.{.{ .op = .addition, .new_line = 1, .text = "日本語テスト" }},
                .additions = 120,
                .deletions = 0,
                .truncated = true,
            },
            .scope = .workspace_files,
        },
    };
}

/// Opens `largeApprovalRequest(id)` with `review` as its file review.
fn openLargeApprovalRequest(app: *CoordinatorTestApp, alloc: std.mem.Allocator, id: u64, review: *const diff_mod.FileReview) !void {
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, largeApprovalRequest(id)));
    try std.testing.expect(app.agent().approval_prompt.adoptReview(alloc, id, review, try diff_mod.OwnedReview.init(alloc, review)));
}

/// An app on a 240x72 terminal with a file approval request for
/// `large_approval_file`, whose screen paints over 16 KiB.
fn initLargeApprovalTestApp(app: *CoordinatorTestApp, alloc: std.mem.Allocator, file: std.Io.File, review: *const diff_mod.FileReview) !void {
    app.* = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{ .rows = 72, .cols = 240, .content_bottom = 68, .divider_top_row = 69, .input_row = 70 },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    errdefer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    errdefer app.shell.disableShadowVt();
    try openLargeApprovalRequest(app, alloc, 91, review);
}

test "an approval screen over 16 KiB opens on an idle terminal and the request stays open" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "approval-large.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var review = try diff_mod.FileReview.init(alloc, "", large_approval_file);
    defer review.deinit(alloc);
    var app: CoordinatorTestApp = undefined;
    try initLargeApprovalTestApp(&app, alloc, file, &review);
    defer app.deinit();
    defer app.shell.disableShadowVt();
    // The approval screen keeps the main screen's grid while it is open.
    defer app_lifecycle.leaveApprovalScreen(&app.terminal, &app.shell, &app.metrics) catch {};

    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    try std.testing.expect(try file.length(std.testing.io) > 16 * 1024);
    try std.testing.expect(app.terminal.fileApprovalScreenActive());
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expectEqual(@as(usize, 0), app.shell.terminal_owed.len);
}

test "a busy terminal that takes only part of an approval screen never decides the request, and the screen paints once it reads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "approval-busy.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var review = try diff_mod.FileReview.init(alloc, "", large_approval_file);
    defer review.deinit(alloc);
    var app: CoordinatorTestApp = undefined;
    try initLargeApprovalTestApp(&app, alloc, file, &review);
    defer app.deinit();
    defer app.shell.disableShadowVt();
    // The approval screen keeps the main screen's grid while it is open.
    defer app_lifecycle.leaveApprovalScreen(&app.terminal, &app.shell, &app.metrics) catch {};
    var tty = transcript_io.TestTty{ .file = file, .budget = 4096 };
    app.shell.test_tty = &tty;

    app.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    // The paint was cut: its cleanup is owed, the request stays open, and
    // the screen waits to be painted again.
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expect(app.shell.terminal_owed.len > 0);
    try std.testing.expect(app.shell.render_requests.hasPending());

    // The terminal reads again: the cleanup goes out, then the whole screen.
    tty.budget = std.math.maxInt(usize);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.shell.terminal_owed.len);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().worker.submitted_permission == null);
    try std.testing.expect(app.approval_screen.screen_commit != null);
}

test "an approval screen larger than any one write a busy terminal takes still reaches it whole, a part each time it reads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The same screen painted at once, for the cells the terminal must end with.
    var whole_file = try tmp.dir.createFile(std.testing.io, "approval-whole.log", .{ .read = true });
    defer whole_file.close(io_mod.getIo());
    var review = try diff_mod.FileReview.init(alloc, "", large_approval_file);
    defer review.deinit(alloc);
    var whole: CoordinatorTestApp = undefined;
    try initLargeApprovalTestApp(&whole, alloc, whole_file, &review);
    defer whole.deinit();
    defer whole.shell.disableShadowVt();
    defer app_lifecycle.leaveApprovalScreen(&whole.terminal, &whole.shell, &whole.metrics) catch {};
    whole.shell.render_requests.request(.modal);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&whole, (&whole).agent());
    try std.testing.expect(whole.approval_screen.screen_commit != null);

    var file = try tmp.dir.createFile(std.testing.io, "approval-parts.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var app: CoordinatorTestApp = undefined;
    try initLargeApprovalTestApp(&app, alloc, file, &review);
    defer app.deinit();
    defer app.shell.disableShadowVt();
    defer app_lifecycle.leaveApprovalScreen(&app.terminal, &app.shell, &app.metrics) catch {};
    var tty = transcript_io.TestTty{ .file = file };
    app.shell.test_tty = &tty;

    app.shell.render_requests.request(.modal);
    var frames: usize = 0;
    while (app.approval_screen.screen_commit == null) : (frames += 1) {
        try std.testing.expect(frames < 40);
        try std.testing.expect(app.agent().approval_prompt.isActive());
        tty.budget = 6000;
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    }
    // It took several writes, and never started again from the top.
    try std.testing.expect(frames > 2);
    try std.testing.expect(try file.length(std.testing.io) < 2 * try whole_file.length(std.testing.io));
    try std.testing.expectEqual(@as(usize, 0), app.shell.screen_paint_cut.items.len);
    try std.testing.expect(app.agent().worker.submitted_permission == null);

    tty.budget = std.math.maxInt(usize);
    try app.shell.drainOwedBytes(&app.metrics);
    try std.testing.expectEqual(@as(usize, 0), app.shell.terminal_owed.len);
    const want = try readApprovalTestWire(alloc, whole_file);
    defer alloc.free(want);
    const got = try readApprovalTestWire(alloc, file);
    defer alloc.free(got);
    var want_grid = try vt_emulator.Grid.init(alloc, 240, 72);
    defer want_grid.deinit();
    try want_grid.feed(want);
    var got_grid = try vt_emulator.Grid.init(alloc, 240, 72);
    defer got_grid.deinit();
    try got_grid.feed(got);
    var want_row: std.ArrayList(u8) = .empty;
    defer want_row.deinit(alloc);
    var got_row: std.ArrayList(u8) = .empty;
    defer got_row.deinit(alloc);
    for (1..73) |row| {
        want_row.clearRetainingCapacity();
        got_row.clearRetainingCapacity();
        try want_grid.rowText(@intCast(row), &want_row);
        try got_grid.rowText(@intCast(row), &got_row);
        try std.testing.expectEqualStrings(want_row.items, got_row.items);
    }
    try std.testing.expectEqual(want_grid.cursor_visible, got_grid.cursor_visible);
}

/// What each row of a busy terminal's reply shows: East Asian
/// Wide characters, or emoji joined by ZWJ, whose width terminals disagree
/// on, so every such row is written whole.
const BusyRowKind = enum { cjk, emoji_zwj };

/// Every row a person can scroll through after `bytes`: each row a line
/// feed moved off the top of a `cols`x`rows` screen, then the screen. The
/// caller owns the rows.
fn busyTerminalScrollRows(alloc: std.mem.Allocator, cols: u16, rows: u16, bytes: []const u8) !std.ArrayList([]u8) {
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    defer grid.deinit();
    grid.defer_sync_updates = false;
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |row| alloc.free(row);
        out.deinit(alloc);
    }
    var top: std.ArrayList(u8) = .empty;
    defer top.deinit(alloc);
    for (bytes) |byte| {
        // Only a line feed, the last byte of IND, NEL or SU, or a character
        // printed past a full last column scrolls, one row at a time.
        const may_scroll = grid.pending_wrap or switch (byte) {
            '\n', 0x0b, 0x0c, 'D', 'E', 'S' => true,
            else => false,
        };
        if (may_scroll) {
            top.clearRetainingCapacity();
            try grid.rowTextTrimmed(1, &top);
        }
        var stats: vt_emulator.FeedStats = .{};
        try grid.feedWithStats(&.{byte}, &stats);
        if (stats.scroll_rows != 0 and grid.scroll_top == 1) {
            try std.testing.expect(may_scroll and stats.scroll_rows == 1);
            try out.append(alloc, try alloc.dupe(u8, top.items));
        }
    }
    var row: u16 = 1;
    while (row <= rows) : (row += 1) {
        top.clearRetainingCapacity();
        try grid.rowTextTrimmed(row, &top);
        try out.append(alloc, try alloc.dupe(u8, top.items));
    }
    return out;
}

/// Draws `lead` rows on a 240x72 terminal that takes them all, so a stable
/// commit holds content, then `rows` numbered rows of `kind` while the
/// terminal takes `budget` bytes a frame, as a busy one does. Returns the
/// frames and bytes until nothing more was due, after it checks that each
/// numbered row reached scrollback or the screen once, whole, and in order.
fn busyTerminalRows(alloc: std.mem.Allocator, lead: usize, rows: usize, kind: BusyRowKind, budget: usize) !struct { frames: usize, bytes: u64 } {
    const max_frames = 400;
    const content = switch (kind) {
        .cjk => text_utils.repeat("日本語テスト", 15),
        .emoji_zwj => text_utils.repeat("\u{1F469}\u{200D}\u{1F4BB}", 50),
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "busy-rows.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{ .rows = 72, .cols = 240, .content_bottom = 68, .divider_top_row = 69, .input_row = 70 },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    defer app.shell.disableShadowVt();
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    for (0..lead) |i| {
        var buf: [64]u8 = undefined;
        _ = try app.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "lead row {d}\n", .{i + 1}), .unknown_raw);
    }
    app.shell.render_requests.request(.transcript);
    while (app.shell.render_requests.hasPending()) try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const before = try file.length(std.testing.io);

    var tty = transcript_io.TestTty{ .file = file };
    app.shell.test_tty = &tty;
    for (1..rows + 1) |i| {
        var buf: [1024]u8 = undefined;
        _ = try app.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "row {d:0>5} {s}\n", .{ i, content }), .unknown_raw);
    }
    app.shell.render_requests.request(.transcript);
    var frames: usize = 0;
    while (app.shell.render_requests.hasPending() or app.shell.hasOwedBytes()) : (frames += 1) {
        // The frames never finish when each one sends the whole band again.
        if (frames >= max_frames) return error.TestBusyRowsNeverFinished;
        tty.budget = budget;
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    }

    const wire = try readApprovalTestWire(alloc, file);
    defer alloc.free(wire);
    var seen = try busyTerminalScrollRows(alloc, 240, 72, wire);
    defer {
        for (seen.items) |row| alloc.free(row);
        seen.deinit(alloc);
    }
    var next: usize = 1;
    for (seen.items) |row| {
        // The lead rows read "lead row N"; the numbered rows "row 0000N".
        const at = std.mem.find(u8, row, "row 0") orelse continue;
        var want_buf: [1024]u8 = undefined;
        const want = try std.mem.print(&want_buf, "row {d:0>5} {s}", .{ next, content });
        try std.testing.expectEqualStrings(want, row[at..]);
        next += 1;
    }
    try std.testing.expectEqual(rows + 1, next);
    return .{ .frames = frames, .bytes = try file.length(std.testing.io) - before };
}

test "a live frame larger than one write of a busy terminal still reaches it, a part each time it reads" {
    // 30 rows fill most of the view without leaving it: no history append,
    // about 12 KiB of painted rows for a terminal that takes 3000 bytes a
    // frame.
    const done = try busyTerminalRows(std.testing.allocator, 3, 30, .cjk, 3000);
    try std.testing.expect(done.bytes < 2 * 30 * 300);
}

test "a live reply larger than the view on a busy terminal goes to scrollback, a part each time the terminal reads" {
    // 200 rows: the frames append most of them to scrollback.
    const done = try busyTerminalRows(std.testing.allocator, 3, 200, .cjk, 3000);
    try std.testing.expect(done.bytes < 2 * 200 * 300);
}

test "a busy terminal gets a reply whose every row has emoji joined by ZWJ, a part each time it reads" {
    // Terminals disagree on how wide such emoji are, so every row is
    // written whole; a cut still never sends fx back to the first row.
    const done = try busyTerminalRows(std.testing.allocator, 3, 200, .emoji_zwj, 3000);
    try std.testing.expect(done.bytes < 2 * 200 * 600);
}

fn readApprovalTestWire(alloc: std.mem.Allocator, file: std.Io.File) ![]u8 {
    const len: usize = @intCast(try file.length(std.testing.io));
    const bytes = try alloc.alloc(u8, len);
    errdefer alloc.free(bytes);
    _ = try file.readPositionalAll(std.testing.io, bytes, 0);
    return bytes;
}

test "owed bytes go out once the terminal reads, with no frame to draw" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "idle-drain.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{ .rows = 24, .cols = 96, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    var tty = transcript_io.TestTty{ .file = file, .budget = 0 };
    app.shell.test_tty = &tty;
    app.shell.writeTerminalProgress(&app.metrics, "\x1b]9;4;0\x07");
    try std.testing.expect(app.shell.terminal_owed.len > 0);
    try std.testing.expect(app.shell.owedOutputHandle() != null);

    tty.budget = std.math.maxInt(usize);
    try std.testing.expect(!app.shell.render_requests.hasPending());
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.shell.terminal_owed.len);
    try std.testing.expect(app.shell.owedOutputHandle() == null);
    var wire: [16]u8 = undefined;
    const n = try file.readPositionalAll(std.testing.io, &wire, 0);
    try std.testing.expectEqualStrings("\x1b]9;4;0\x07", wire[0..n]);
}

test "first writable frame after a blocked write shows all pending pacer chunks in order" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "pacer-blocked-write.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
        .pacer = .{ .real = .{} },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    defer app.shell.disableShadowVt();

    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    const Callbacks = struct {
        fn emit(raw: *anyopaque, text: []const u8) anyerror!void {
            const target: *CoordinatorTestApp = @ptrCast(@alignCast(raw));
            _ = try target.shell.streamAssistantChunk(target.alloc, &target.metrics, text);
        }
        fn finish(_: *anyopaque, _: assistant_pacer.DeferredPresentation) anyerror!assistant_pacer.FinishResult {
            return .committed;
        }
    };
    const pacer = &app.pacer.real.?;
    const pacer_cb: assistant_pacer.TickCallbacks = .{
        .emit_ctx = &app,
        .emit_fn = Callbacks.emit,
        .finish_ctx = &app,
        .finish_fn = Callbacks.finish,
    };

    // Block the terminal right after a partial write, then stream multiple chunks through the pacer.
    var tty = transcript_io.TestTty{ .file = file, .budget = 12 };
    app.shell.test_tty = &tty;
    try pacer.enqueue(alloc, "first blocked line\n");
    try pacer.tick(alloc, 0, pacer_cb);
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(app.shell.hasOwedBytes());

    // While the terminal stays blocked (budget = 0), more chunks arrive and drain cleanly into the transcript.
    tty.budget = 0;
    try pacer.enqueue(alloc, "second line while busy\n");
    try pacer.enqueue(alloc, "third line while busy\n");
    try pacer.tick(alloc, 1, pacer_cb);
    try std.testing.expect(!pacer.hasPending());
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(app.shell.hasOwedBytes());

    // Once writable, draining owed bytes and painting the next writable frame shows all three lines in order.
    tty.budget = std.math.maxInt(usize);
    var frames: usize = 0;
    while (app.shell.hasOwedBytes() or app.shell.render_requests.hasPending()) : (frames += 1) {
        try std.testing.expect(frames < 4);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    }

    const wire = try readApprovalTestWire(alloc, file);
    defer alloc.free(wire);
    var rows = try busyTerminalScrollRows(alloc, 80, 24, wire);
    defer {
        for (rows.items) |row| alloc.free(row);
        rows.deinit(alloc);
    }
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    for (rows.items) |row| {
        try joined.appendSlice(alloc, row);
        try joined.append(alloc, '\n');
    }
    const pos1 = std.mem.find(u8, joined.items, "first blocked line") orelse return error.TestExpectedFirstLine;
    const pos2 = std.mem.find(u8, joined.items, "second line while busy") orelse return error.TestExpectedSecondLine;
    const pos3 = std.mem.find(u8, joined.items, "third line while busy") orelse return error.TestExpectedThirdLine;
    try std.testing.expect(pos1 < pos2 and pos2 < pos3);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, joined.items, "first blocked line"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, joined.items, "second line while busy"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, joined.items, "third line while busy"));
}

test "approval screen clear decision rebuilds first request replacements and resizes only" {
    const request_a: permission_request.PermissionRequest = .{
        .id = 10,
        .label = "web_search latest Zig release",
    };
    const request_b: permission_request.PermissionRequest = .{
        .id = 11,
        .label = "web_search latest Zig release",
    };
    const layout: types.Layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
    };
    const commit: interaction_state.ApprovalScreenCommit = .{
        .request_id = request_a.id,
        .rows = layout.rows,
        .cols = layout.cols,
        .identity_visible = false,
        .all_decision_controls_visible = false,
        .changed_or_notice_visible = false,
        .document_scrollable = false,
        .choice_index = 0,
        .choice_labels_whole = @splat(false),
    };

    try std.testing.expect(approvalScreenNeedsClear(false, request_a, layout, commit));
    try std.testing.expect(!approvalScreenNeedsClear(true, request_a, layout, commit));
    try std.testing.expect(approvalScreenNeedsClear(true, request_b, layout, commit));

    var resized = layout;
    resized.cols = 48;
    try std.testing.expect(approvalScreenNeedsClear(true, request_a, resized, commit));
    try std.testing.expect(approvalScreenNeedsClear(true, request_a, layout, null));
}

fn coordinatorRowHasText(grid: vt_emulator.Grid, row: u16) !bool {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(grid.alloc);
    try grid.rowTextTrimmed(row, &buf);
    return std.mem.trim(u8, buf.items, " \t\r\n").len > 0;
}

test "core.app_render_runtime coordinator physically scrolls preserved shell rows for wrapped transcript growth" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "coordinator-scroll.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    const layout: types.Layout = .{
        .rows = 12,
        .cols = 32,
        .content_bottom = 8,
        .divider_top_row = 9,
        .input_row = 10,
    };
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = layout,
            .owned_top_row = 8,
            .viewport_top_row = 8,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);

    var terminal = try vt_emulator.Grid.init(alloc, layout.cols, layout.rows);
    defer terminal.deinit();
    const shell_markers = "\x1b[1;1HSHELL01\nSHELL02\nSHELL03\nSHELL04\nSHELL05\nSHELL06\nSHELL07\n$ fx";
    try terminal.feed(shell_markers);
    try app.shell.shadow_vt.?.feed(shell_markers);

    var read_offset: u64 = 0;
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const initial_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(initial_bytes);
    try terminal.feed(initial_bytes);
    try std.testing.expectEqual(@as(u16, 8), app.shell.owned_top_row);

    try app.shell.writeTranscript(
        alloc,
        &app.metrics,
        "wrapped-00 wrapped-01 wrapped-02 wrapped-03 wrapped-04 wrapped-05 wrapped-06 wrapped-07 wrapped-08 wrapped-09 wrapped-10 wrapped-11 wrapped-12 WRAPPED_TAIL",
        true,
    );
    app.shell.render_requests.request(.footer);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const growth_bytes = try readCoordinatorFrameBytes(alloc, file, &read_offset);
    defer alloc.free(growth_bytes);

    var stats: vt_emulator.FeedStats = .{};
    try terminal.feedWithStats(growth_bytes, &stats);

    try std.testing.expect(stats.scrolled);
    try std.testing.expect(std.mem.find(u8, growth_bytes, "\x1b[12;1H\n") != null);
    try std.testing.expect(std.mem.find(u8, growth_bytes, "\x1b[3J") == null);
    try std.testing.expect(app.shell.owned_top_row < 8);
    try std.testing.expectEqual(app.shell.owned_top_row, app.shell.viewport_top_row);
    try std.testing.expect(!(try coordinatorGridContains(terminal, "SHELL01")));
    try std.testing.expect(try coordinatorRowHasText(terminal, 1));
    try std.testing.expect(try coordinatorGridContains(terminal, "WRAPPED_TAIL"));
    try std.testing.expect(try coordinatorGridContains(terminal, "run /login"));
}

test "an inline approval counts as shown only when its frame held the whole footer" {
    const alloc = std.testing.allocator;
    var prompt = approval_prompt.ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, .{
        .id = 9,
        .label = "shell.run touch inline-receipt",
        .command = "touch inline-receipt",
    }));
    const wide: types.Layout = .{ .rows = 24, .cols = 80, .content_bottom = 12, .divider_top_row = 13, .input_row = 14 };
    const band: render_engine.paint_plan.FrameBand = .{ .top = 13, .bottom = 24, .owner = .footer };

    const receipt = inlineApprovalReceipt(prompt.projection(), wide, true, band, 12).?;
    try std.testing.expectEqual(@as(u64, 9), receipt.request_id);
    try std.testing.expect(receipt.identity_visible);
    try std.testing.expectEqual([3]bool{ true, true, true }, receipt.choice_labels_whole);
    try std.testing.expectEqual(@as(u8, 0), receipt.choice_index);

    // A footer band shorter than the footer's own rows cut some of the panel.
    try std.testing.expect(inlineApprovalReceipt(prompt.projection(), wide, true, band, 13) == null);
    // A frame the footer was not on, such as the full transcript, showed none of it.
    try std.testing.expect(inlineApprovalReceipt(prompt.projection(), wide, false, band, 12) == null);
    try std.testing.expect(inlineApprovalReceipt(null, wide, true, band, 12) == null);

    // A narrow pane cuts the second choice's label, which states its scope.
    var narrow = wide;
    narrow.cols = 40;
    const cut = inlineApprovalReceipt(prompt.projection(), narrow, true, band, 12).?;
    try std.testing.expectEqual([3]bool{ true, false, true }, cut.choice_labels_whole);
    try std.testing.expect(!cut.all_decision_controls_visible);
}

test "the waiting row runs on a switch's clock only while no prompt waits, so the switch's time never joins a prompt's" {
    const SwitchApp = struct {
        main_agent: agents.Agent = .{},
        auth: struct {
            started_ms: ?i64 = null,

            pub fn providerPreparationStartedMs(self: *const @This()) ?i64 {
                return self.started_ms;
            }
        } = .{},
    };
    const R = Runtime(SwitchApp);
    var app: SwitchApp = .{};
    defer app.main_agent.submission.pending = null;
    try std.testing.expectEqual(@as(?turn_clock.Marks, null), R.waitingRowClock(&app, &app.main_agent));

    // The person picked a provider or a team, and its switch prepares with no prompt waiting.
    app.auth.started_ms = 5_000;
    try std.testing.expectEqual(@as(?turn_clock.Marks, .{ .started_ms = 5_000 }), R.waitingRowClock(&app, &app.main_agent));

    // A prompt typed while the switch prepares counts from its own Enter.
    app.main_agent.submission.pending = .init(.{ .turn_id = 3, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} });
    app.main_agent.submission.pending.?.startClock(9_000);
    try std.testing.expectEqual(@as(?turn_clock.Marks, .{ .started_ms = 9_000 }), R.waitingRowClock(&app, &app.main_agent));
    // While it shows a sign-in, that shows in the row's place, with no switch clock under it.
    app.main_agent.submission.pending.?.phase = .awaiting_auth;
    try std.testing.expectEqual(@as(?turn_clock.Marks, null), R.waitingRowClock(&app, &app.main_agent));

    // A turn shows its own row.
    app.main_agent.submission.pending = null;
    app.main_agent.stream.active = true;
    try std.testing.expectEqual(@as(?turn_clock.Marks, null), R.waitingRowClock(&app, &app.main_agent));
    // Once the switch ends, nothing is left of its clock.
    app.main_agent.stream.active = false;
    app.auth.started_ms = null;
    try std.testing.expectEqual(@as(?turn_clock.Marks, null), R.waitingRowClock(&app, &app.main_agent));
}

test "flushOwedTranscriptForExit still replays primary rows after closing Ctrl+O sets terminal_reset_pending" {
    const FakeExitApp = struct {
        alloc: std.mem.Allocator,
        metrics: types.Metrics = .{},
        flush_calls: usize = 0,
        terminal: shell_runtime.TerminalState = .{},
        shell: transcript_runtime.TranscriptRuntime = .{},

        fn flushFrame(self: *@This()) !void {
            self.flush_calls += 1;
            self.shell.terminal_reset_pending = false;
            self.shell.flow_unwritten = false;
            self.shell.transcript_band_dirty = false;
            self.shell.render_requests = .{};
        }
    };

    const layout: types.Layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
    };
    const R = Runtime(FakeExitApp);
    // 1. Exiting from Ctrl+O when primary rows are owed must close Ctrl+O and still flush primary rows
    // even though closeFullTranscript sets terminal_reset_pending = true.
    {
        var app: FakeExitApp = .{ .alloc = std.testing.allocator };
        defer app.shell.deinit(std.testing.allocator);
        app.shell.has_committed_frame = true;
        app.shell.layout = layout;
        app.shell.full_transcript.depth = .full;
        app.shell.flow_unwritten = true;
        app.shell.transcript_band_dirty = true;
        R.flushOwedTranscriptForExit(&app, FakeExitApp.flushFrame);
        try std.testing.expectEqual(@as(usize, 1), app.flush_calls);
        try std.testing.expect(!app.shell.fullTranscriptActive());
        try std.testing.expect(!app.shell.flow_unwritten);
    }
    // 2. On primary screen (not closing Ctrl+O), terminal_reset_pending still skips the exit replay.
    {
        var app: FakeExitApp = .{ .alloc = std.testing.allocator };
        defer app.shell.deinit(std.testing.allocator);
        app.shell.has_committed_frame = true;
        app.shell.layout = layout;
        app.shell.flow_unwritten = true;
        app.shell.terminal_reset_pending = true;
        R.flushOwedTranscriptForExit(&app, FakeExitApp.flushFrame);
        try std.testing.expectEqual(@as(usize, 0), app.flush_calls);
    }
    // 3. Exiting from Ctrl+O after a settled resize with unchanged content skips closing
    // Ctrl+O and avoids flushing a reset frame, even when deferred invalidation set
    // history_catchup_pending on the committed stable anchor.
    {
        const alloc = std.testing.allocator;
        var app: FakeExitApp = .{ .alloc = alloc };
        defer app.shell.deinit(alloc);
        app.shell.has_committed_frame = true;
        app.shell.shadow_vt_alloc = alloc;
        app.shell.layout = layout;
        app.shell.committed_frame_layout = .{ .terminal_cols = 80, .terminal_rows = 24 };
        _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "committed line\n", .unknown_raw);
        app.shell.flow_unwritten = false;
        var source = try app.shell.prepareTranscriptSource(alloc, null);
        defer source.deinit(alloc);
        try source.ensureLineIndex(alloc);
        const RetentionIdentity = @TypeOf(app.shell.committedRetentionIdentity().?);
        app.shell.transcript_commit_state = .{ .stable = blk: {
            var identity = try RetentionIdentity.capture(&app.shell, alloc, &source);
            errdefer identity.deinit(alloc);
            break :blk .{
                .selection = .{ .top_row = 1, .bottom_row = 1, .start_line = 0, .partial_skip_rows = 0, .line_count = 1 },
                .visual_offset = 0,
                .history_visual_offset = 0,
                .total_visual_rows = 1,
                .flow = try alloc.dupe(u8, source.bytes),
                .retention_identity = identity,
                .cursor_row = 2,
                .cursor_col = 1,
                .occupied_last_row = 1,
                .occupied_last_row_blank = false,
                .layout_id = 1,
                .normal_buffer_recovery_pending = false,
                .history_catchup_pending = false,
            };
        } };
        try std.testing.expect(app.shell.setTranscriptPresentationDepth(.full));
        app.shell.layout = .{ .rows = 12, .cols = 54, .content_bottom = 8, .divider_top_row = 9, .input_row = 10 };
        try app.shell.requestTerminalResetAfterResize(&app.metrics, null);
        try std.testing.expect(app.shell.historyCatchupPending());
        R.flushOwedTranscriptForExit(&app, FakeExitApp.flushFrame);
        try std.testing.expectEqual(@as(usize, 0), app.flush_calls);
        try std.testing.expect(app.shell.fullTranscriptActive());
    }
}

test "tiny terminal scrollback: flushOwedTranscriptForExit freezes provisional tail and flushes held rows on 30x8" {
    const alloc = std.testing.allocator;
    const assistant_presentation = @import("../agent/assistant_presentation.zig");
    const ExitFlushApp = struct {
        alloc: std.mem.Allocator,
        should_exit: bool = false,
        stream_active: bool = true,
        terminal: shell_runtime.TerminalState = .{},
        shell: transcript_runtime.TranscriptRuntime = .{},
        metrics: types.Metrics = .{},
        flushes: usize = 0,

        fn flushFrame(self: *@This()) !void {
            self.flushes += 1;
            const area = render_engine.frame_layout.FrameRect{ .top = 1, .bottom = self.shell.layout.content_bottom };
            var source = try self.shell.prepareTranscriptSource(self.alloc, null);
            defer source.deinit(self.alloc);
            var prepared = try self.shell.prepareTranscriptSurfacePaintFromSourceForArea(
                self.alloc,
                &self.metrics,
                &source,
                area,
            );
            defer prepared.deinit(self.alloc);
            const facts = try self.shell.prepareTranscriptScrollFactsForFrame(self.alloc, &prepared, false, false);
            const footer_top = self.shell.layout.content_bottom + 1;
            var plan = render_engine.paint_plan.PaintPlan{
                .layout = self.shell.layout,
                .viewport = prepared.selection,
                .footer = .{
                    .top = footer_top,
                    .top_divider = footer_top,
                    .banner = footer_top,
                    .banner_active = false,
                    .input_base = @min(footer_top + 1, self.shell.layout.rows),
                    .picker_divider = @min(footer_top + 2, self.shell.layout.rows),
                    .picker_start = self.shell.layout.rows,
                    .bottom_divider = @min(footer_top + 2, self.shell.layout.rows),
                    .hint = self.shell.layout.rows,
                    .total_rows = self.shell.layout.rows - footer_top + 1,
                },
                .activity = null,
                .preserved_band = render_engine.paint_plan.FrameBand.empty(.preserved_shell),
                .transcript_band = .{
                    .top = self.shell.owned_top_row,
                    .bottom = self.shell.layout.content_bottom,
                    .owner = .transcript,
                },
                .activity_band = render_engine.paint_plan.FrameBand.empty(.activity),
                .footer_band = .{
                    .top = footer_top,
                    .bottom = self.shell.layout.rows,
                    .owner = .footer,
                },
                .invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
                .footer_clean_allowed = true,
                .synchronized_update = true,
                .cursor_target = .{ .row = prepared.selection.bottom_row, .col = 1, .visible = true },
            };
            const target_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan);
            const scroll_plan = render_engine.frame_scroll_plan.merge(
                self.shell.layout.rows,
                self.shell.owned_top_row,
                0,
                facts.planned_rows,
            );
            const scroll_facts = try self.shell.prepareTranscriptScrollFactsForFrame(self.alloc, &prepared, false, false);
            const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
                self.shell.committed_frame_layout.transcript_area,
                plan.invalidation,
            );
            const resolved = try self.shell.resolveTranscriptTransitionTargetForFrame(
                self.alloc,
                &source,
                &prepared,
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
            var transition = try self.shell.sealTranscriptTransition(
                self.alloc,
                &source,
                &prepared,
                &plan,
                resolved,
            );
            defer transition.deinit(self.alloc);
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
                self.shell.consumeTranscriptTransitionWithCommit(self.alloc, &transition, transition_commit_result, transition_commit_result.scrollCommit(transition.scroll_plan));
            }
            self.shell.transcript_band_dirty = false;
            self.shell.render_requests = .{};
        }
    };

    var app = ExitFlushApp{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    app.shell.layout = .{
        .rows = 8,
        .cols = 30,
        .content_bottom = 2,
        .divider_top_row = 3,
        .input_row = 6,
    };
    app.shell.owned_top_row = 1;
    app.shell.has_committed_frame = true;

    _ = try app.shell.streamAssistantChunk(alloc, &app.metrics, "STREAM-LINE-A first\nSTREAM-LINE-B second\n");
    try app.flushFrame();

    const tail_events = try alloc.alloc(assistant_presentation.Event, 1);
    tail_events[0] = .{ .text = try alloc.dupe(u8, "STREAM-PARTIAL-MID one two three four five six seven eight nine ten WRAPTAIL") };
    const staged_id = app.shell.stageAssistantTailUpdate(alloc, .replace, &.{}, tail_events);
    app.shell.applyStagedAssistantTail(alloc, staged_id);

    // Frame 2: provisional assistant_tail grows taller than the 2-row viewport on 30x8,
    // leaving held rows above the viewport (`history_visual_offset < visual_offset`).
    try app.flushFrame();
    const before = app.shell.transcriptCommitDiagnostic();
    try std.testing.expect(before.visual_offset > before.history_visual_offset);
    try std.testing.expect(app.shell.historyCatchupPending());

    // Process exit mid-stream must freeze the provisional tail and flush every held row into scrollback.
    app.should_exit = true;
    Runtime(ExitFlushApp).flushOwedTranscriptForExit(&app, ExitFlushApp.flushFrame);

    const after = app.shell.transcriptCommitDiagnostic();
    try std.testing.expectEqual(@as(usize, 0), app.shell.assistant_tail.items.len);
    try std.testing.expectEqual(after.visual_offset, after.history_visual_offset);
    try std.testing.expect(!app.shell.historyCatchupPending());
}

test "flushOwedTranscriptForExit finishes owed history rows after a scheduling stall between frame 0 and frame 1" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "exit-ctrlo-stall.out", .{ .read = true, .truncate = true });
    defer file.close(std.testing.io);

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    defer app.shell.disableShadowVt();

    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "┃ stream then ctrl-d from ctrl-o\n", .unknown_raw);
    _ = try app.shell.streamAssistantChunk(alloc, &app.metrics, "CTRLD_LINE_01\n");
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());

    // Enter Ctrl+O, then simulate job-control suspend/resume reanchor.
    try app_lifecycle.openFullTranscript(alloc, &app.terminal, &app.shell, &app.metrics);
    try app.shell.reanchorAfterJobControlResume(&app.metrics, 20);
    app.terminal.alternate_screen_owner = .full_transcript;

    // Stream lines 2..40 while Ctrl+O stays open.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    for (2..41) |n| {
        var line_buf: [32]u8 = undefined;
        try body.appendSlice(alloc, try std.mem.print(&line_buf, "CTRLD_LINE_{d:0>2}\n", .{n}));
    }
    _ = try app.shell.streamAssistantChunk(alloc, &app.metrics, body.items);
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "  0s (↑4 ↓40)\n", .turn_summary);
    const before_exit_wire_len = try file.length(std.testing.io);

    const StallClock = struct {
        var now_ms: i64 = 1_000;
        var flushed: usize = 0;

        fn now() i64 {
            return now_ms;
        }

        fn flush(target: *CoordinatorTestApp) !void {
            try Runtime(CoordinatorTestApp).flushRequestedFrame(target, target.agent());
            flushed += 1;
            // Simulate a 300 ms OS/VM scheduling pause during Frame 0.
            if (flushed == 1) now_ms += 300;
        }
    };
    StallClock.now_ms = 1_000;
    StallClock.flushed = 0;
    app.should_exit = true;
    Runtime(CoordinatorTestApp).flushOwedTranscriptForExitWithClock(&app, StallClock.flush, StallClock.now);

    try std.testing.expect(!app.shell.flow_unwritten);
    try std.testing.expect(!app.shell.historyCatchupPending());
    const all_wire = try readApprovalTestWire(alloc, file);
    defer alloc.free(all_wire);
    const pre_exit_wire = all_wire[0..before_exit_wire_len];
    const exit_wire = all_wire[before_exit_wire_len..];
    // `CTRLD_LINE_01` was already committed on the primary screen before the
    // job-control reanchor and stays there without being duplicated on exit,
    // while `CTRLD_LINE_02..40` streamed under Ctrl+O and must all flush in
    // `exit_wire` (`RULES.md` A4; pinned by `ui/resize_tests.zig` "job-control
    // suspend and resume in a short session keeps rows readable without
    // duplicating them").
    try std.testing.expect(std.mem.find(u8, pre_exit_wire, "CTRLD_LINE_01") != null);
    try std.testing.expect(std.mem.find(u8, exit_wire, "CTRLD_LINE_01") == null);
    for (2..41) |n| {
        var needle_buf: [32]u8 = undefined;
        const needle = try std.mem.print(&needle_buf, "CTRLD_LINE_{d:0>2}", .{n});
        try std.testing.expect(std.mem.find(u8, exit_wire, needle) != null);
    }
}

test "flushOwedTranscriptForExit logs dropped owed bytes and exit_transcript_flush on stalled terminal" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "exit-stalled-drop.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "terminal,shutdown");

    const fds = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    const reader: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer reader.close(std.testing.io);
    const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = true } };
    defer writer.close(std.testing.io);

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = writer,
            .layout = .{ .rows = 80, .cols = 120, .content_bottom = 76, .divider_top_row = 77, .input_row = 78 },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    defer app.shell.disableShadowVt();
    // Commit frame 1 while the pipe has space, then fill the non-blocking pipe
    // and free one 4 KiB page (so POLLOUT is ready) before painting a >8 KiB
    // frame that writes partially and queues real owed bytes.
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    var drain_buf: [4096]u8 = undefined;
    while (std.c.read(reader.handle, &drain_buf, drain_buf.len) > 0) {}

    const filler: [1024]u8 = @splat('x');
    while (true) {
        if (std.c.write(writer.handle, &filler, filler.len) <= 0) break;
    }
    var partial_room: [4096]u8 = undefined;
    _ = std.c.read(reader.handle, &partial_room, partial_room.len);
    var chunk: std.ArrayList(u8) = .empty;
    defer chunk.deinit(alloc);
    for (0..120) |_| {
        try chunk.appendSlice(alloc, "STALLED_EXIT_TAIL_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ\n");
    }
    _ = try app.shell.streamAssistantChunk(alloc, &app.metrics, chunk.items);
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const owed_len = app.shell.totalOwedBytes();
    try std.testing.expect(owed_len > 0);

    const FastDeadlineClock = struct {
        var calls: usize = 0;
        fn now() i64 {
            calls += 1;
            // First call sets replay_deadline_ms = 1000 + 1000 = 2000;
            // second call inside drainOwedBytesUntilWithClock is already past deadline.
            return if (calls == 1) 1_000 else 2_000;
        }
        fn noopFlush(_: *CoordinatorTestApp) !void {}
    };
    FastDeadlineClock.calls = 0;
    app.should_exit = true;
    Runtime(CoordinatorTestApp).flushOwedTranscriptForExitWithClock(&app, FastDeadlineClock.noopFlush, FastDeadlineClock.now);

    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);

    var drop_buf: [64]u8 = undefined;
    const drop_needle = try std.mem.print(&drop_buf, "owed bytes dropped: deadline owed={d}", .{owed_len});
    try std.testing.expect(std.mem.find(u8, trace, drop_needle) != null);

    var flush_buf: [128]u8 = undefined;
    const flush_needle = try std.mem.print(
        &flush_buf,
        "exit_transcript_flush frames=0 flow_unwritten={} catchup={} owed_bytes={d}",
        .{ app.shell.flow_unwritten, app.shell.historyCatchupPending(), owed_len },
    );
    try std.testing.expect(std.mem.find(u8, trace, flush_needle) != null);
}

test "renderFrameAttempt clears assistant_tail_writable when should_exit is set even while stream or pacer is active" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "exit-tail-writable.out", .{ .read = true, .truncate = true });
    defer file.close(std.testing.io);

    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22 },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    defer app.shell.disableShadowVt();

    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    _ = try app.shell.streamAssistantChunk(alloc, &app.metrics, "partial reply\n");

    // While running with an active stream, assistant_tail_writable stays true.
    app.main_agent.stream.active = true;
    app.should_exit = false;
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(app.shell.notebook.transcript_release.assistant_tail_writable);

    // Once should_exit is set, even with stream.active == true, assistant_tail_writable is cleared.
    app.should_exit = true;
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.shell.notebook.transcript_release.assistant_tail_writable);

    // Same when stream is inactive but the pacer still holds pending text.
    app.main_agent.stream.active = false;
    app.pacer.pending = true;
    try std.testing.expect(app.pacer.hasPending());
    app.should_exit = false;
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(app.shell.notebook.transcript_release.assistant_tail_writable);

    app.should_exit = true;
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    try std.testing.expect(!app.shell.notebook.transcript_release.assistant_tail_writable);
}

fn testSnapshotGridRows(alloc: std.mem.Allocator, grid: *vt_emulator.Grid) ![][]u8 {
    var rows = try alloc.alloc([]u8, grid.rows);
    for (rows) |*r| r.* = &.{};
    errdefer {
        for (rows) |r| if (r.len > 0) alloc.free(r);
        alloc.free(rows);
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    for (0..grid.rows) |i| {
        buf.clearRetainingCapacity();
        try grid.rowTextTrimmed(@intCast(i + 1), &buf);
        rows[i] = try alloc.dupe(u8, buf.items);
    }
    return rows;
}

fn testFreeGridRows(alloc: std.mem.Allocator, rows: [][]u8) void {
    for (rows) |r| alloc.free(r);
    alloc.free(rows);
}

fn expectSingleSyncFrame(bytes: []const u8) !void {
    const sync_begin = "\x1b[?2026h";
    const sync_end = "\x1b[?2026l";
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, sync_begin));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, sync_end));
    try std.testing.expect(std.mem.find(u8, bytes, sync_begin).? < std.mem.find(u8, bytes, sync_end).?);
}

test "footerContext visible_stream.phase flips to working when active and pending_feedback present" {
    const alloc = std.testing.allocator;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{},
    });
    defer app.deinit();
    var upgrade_buf: [64]u8 = undefined;
    var waiting_buf: [128]u8 = undefined;
    var fb = [_][]u8{@constCast("steered")};

    const Case = struct {
        active: bool,
        pacer_pending: bool,
        has_feedback: bool,
        cancel_stops: bool,
        expected_active: bool,
        expected: @TypeOf(app.main_agent.stream.phase),
    };
    for ([_]Case{
        .{ .active = true, .pacer_pending = false, .has_feedback = true, .cancel_stops = false, .expected_active = true, .expected = .working },
        .{ .active = true, .pacer_pending = true, .has_feedback = true, .cancel_stops = false, .expected_active = true, .expected = .working },
        .{ .active = true, .pacer_pending = false, .has_feedback = false, .cancel_stops = false, .expected_active = true, .expected = .running },
        .{ .active = false, .pacer_pending = false, .has_feedback = true, .cancel_stops = false, .expected_active = false, .expected = .running },
        .{ .active = true, .pacer_pending = false, .has_feedback = true, .cancel_stops = true, .expected_active = false, .expected = .running },
    }) |c| {
        app.agent().stream.active = c.active;
        app.agent().stream.phase = .running;
        app.agent().worker.cancel_requested = c.cancel_stops;
        app.pacer.pending = c.pacer_pending;
        const steering = SteeringProjection{
            .pending_feedback = if (c.has_feedback) &fb else &.{},
        };
        const ctx = Runtime(CoordinatorTestApp).footerContext(&app, (&app).agent(), &upgrade_buf, &waiting_buf, 0, &steering);
        try std.testing.expectEqual(c.expected_active, ctx.stream.active);
        try std.testing.expectEqual(c.expected, ctx.stream.phase);
    }
}

test "pending steering card frame keeps tail row, blank gap, and working phase" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "pending-steering-card.log", .{ .read = true, .truncate = true });
    defer file.close(std.testing.io);

    const cols: u16 = 98;
    const rows: u16 = 27;
    var app = try CoordinatorTestApp.init(.{
        .alloc = alloc,
        .shell = .{
            .stdout_file = file,
            .layout = .{ .cols = cols, .rows = rows, .content_bottom = rows - 4, .divider_top_row = rows - 3, .input_row = rows - 2 },
            .owned_top_row = 1,
            .viewport_top_row = 1,
        },
    });
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test-model");
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    defer app.shell.disableShadowVt();

    var physical = try vt_emulator.Grid.init(alloc, cols, rows);
    defer physical.deinit();
    physical.defer_sync_updates = false;
    var history: std.ArrayList(u8) = .empty;
    defer history.deinit(alloc);
    var offset: u64 = 0;

    // Seed enough transcript rows so the screen is full above the pending card.
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("prior context line\n", 18), .unknown_raw);
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "ASSISTANT_INTRO_LINE_1\nASSISTANT_INTRO_LINE_2\n", .unknown_raw);
    const group_id = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    const call_id = types.ToolLifecycleId{ .turn_id = 1, .step_id = 1, .call_id = "sh-0" };
    _ = try app.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = call_id,
        .presentation_group_id = group_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 30\"}",
        .step_order = .{ .step_id = 1, .ordinal = 0 },
    } });

    const steer_msg =
        "STEER_LINE_01\nSTEER_LINE_02\nSTEER_LINE_03\nSTEER_LINE_04\n" ++
        "STEER_LINE_05\nSTEER_LINE_06\nSTEER_LINE_07\nSTEER_LINE_08\n" ++
        "STEER_LINE_09\nSTEER_LINE_10\nSTEER_LINE_11\nSTEER_LINE_12\n";
    app.agent().stream.active = true;
    app.agent().stream.phase = .running;
    app.agent().worker.steering_messages = &.{steer_msg};
    app.agent().worker.waits_for_boundary = true;

    // Frame 1: Running row + ┋ queued banner.
    app.shell.render_requests.request(.first_frame);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const f1_bytes = try readCoordinatorFrameBytes(alloc, file, &offset);
    defer alloc.free(f1_bytes);
    try feedRewritePublicationFrame(alloc, &physical, &history, f1_bytes);
    for (0..3) |_| _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expect(try coordinatorGridContains(physical, "Running"));
    try std.testing.expect(try coordinatorGridContains(physical, "┋"));

    // Rewrite ● Running -> ● Still running, settle onto the anchor so source_compatible == true,
    // and ensure normal_buffer_recovery_pending == true (as after command output consolidation).
    _ = try app.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = call_id,
        .outcome = .{ .kind = .completed, .summary = "Still running sleep 30" },
        .result_memory = .{},
    } });
    for (0..3) |_| _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expect(try coordinatorGridContains(physical, "● Still running"));
    try std.testing.expectEqual(
        app.shell.transcript_commit_state.stable.visual_offset,
        app.shell.transcript_commit_state.stable.history_visual_offset,
    );
    app.shell.transcript_commit_state.stable.normal_buffer_recovery_pending = true;
    // Leave shadow_vt with stale `● Running` so `stableViewShown == false` is exercised on Frame 2.
    const still_row = (try findGridRow(alloc, app.shell.shadow_vt.?, "● Still running")) orelse return error.TestUnexpectedResult;
    var stale_seq_buf: [64]u8 = undefined;
    const stale_seq = try std.mem.print(&stale_seq_buf, "\x1b[{d};1H● Running sleep 30\x1b[K", .{still_row});
    try app.shell.shadow_vt.?.feed(stale_seq);
    try std.testing.expect(try coordinatorGridContains(app.shell.shadow_vt.?.*, "● Running sleep 30"));
    const frame1_rows = try testSnapshotGridRows(alloc, &physical);
    defer testFreeGridRows(alloc, frame1_rows);

    // Move message into undrained pending_feedback, leave stream.active=true, phase=.running.
    app.agent().worker.steering_messages = &.{};
    app.agent().worker.waits_for_boundary = false;
    app.agent().worker.pending_feedback = &.{steer_msg};
    app.agent().stream.active = true;
    app.agent().stream.phase = .running;

    // Frame 2: single complete synchronized frame.
    app.shell.render_requests.request(.transcript);
    try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
    const f2_bytes = try readCoordinatorFrameBytes(alloc, file, &offset);
    defer alloc.free(f2_bytes);
    try expectSingleSyncFrame(f2_bytes);
    try feedRewritePublicationFrame(alloc, &physical, &history, f2_bytes);
    const frame2_rows = try testSnapshotGridRows(alloc, &physical);
    defer testFreeGridRows(alloc, frame2_rows);

    const frame2_dump = try rewritePublicationText(alloc, &physical, "");
    defer alloc.free(frame2_dump);
    errdefer std.debug.print("FRAME 2:\n{s}\n", .{frame2_dump});

    try std.testing.expect(try coordinatorGridContains(physical, "● Still running"));
    const card_row = (try findGridRow(alloc, &physical, "┃ STEER_LINE_01")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(card_row > 1);
    var above_buf: std.ArrayList(u8) = .empty;
    defer above_buf.deinit(alloc);
    try physical.rowTextTrimmed(card_row - 1, &above_buf);
    try std.testing.expectEqual(@as(usize, 0), above_buf.items.len);

    // Live row must read Working (not Running).
    var saw_working = false;
    var saw_live_running = false;
    for (frame2_rows) |r| {
        if (std.mem.startsWith(u8, r, "• Working") or std.mem.startsWith(u8, r, "  Working")) saw_working = true;
        if (std.mem.startsWith(u8, r, "• Running") or std.mem.startsWith(u8, r, "  Running")) saw_live_running = true;
    }
    try std.testing.expect(saw_working);
    try std.testing.expect(!saw_live_running);

    // Frame 3: drain/append user turn, clear pending_feedback, set phase=.working.
    app.agent().worker.pending_feedback = &.{};
    app.agent().stream.phase = .working;
    const owned_msg = try alloc.dupe(u8, steer_msg);
    defer alloc.free(owned_msg);
    _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = owned_msg }, true, &.{});
    _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    const frame3_rows = try testSnapshotGridRows(alloc, &physical);
    defer testFreeGridRows(alloc, frame3_rows);
    const frame3_dump = try rewritePublicationText(alloc, &physical, "");
    defer alloc.free(frame3_dump);
    errdefer std.debug.print("FRAME 3:\n{s}\n", .{frame3_dump});

    // No transcript row visible in both Frame 1 and Frame 3 disappeared in Frame 2.
    for (frame1_rows) |r1| {
        if (r1.len == 0 or std.mem.startsWith(u8, r1, "┋") or std.mem.startsWith(u8, r1, "• ") or std.mem.startsWith(u8, r1, "  ")) continue;
        var in_f3 = false;
        for (frame3_rows) |r3| {
            if (std.mem.eql(u8, r1, r3)) {
                in_f3 = true;
                break;
            }
        }
        if (!in_f3) continue;
        var in_f2 = false;
        for (frame2_rows) |r2| {
            if (std.mem.eql(u8, r1, r2)) {
                in_f2 = true;
                break;
            }
        }
        try std.testing.expect(in_f2);
    }
    // Frame 2 transcript matches Frame 3, and Frame 3 catches up history_visual_offset.
    const f3_card = (try findGridRow(alloc, &physical, "┃ STEER_LINE_01")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(card_row, f3_card);
    for (0..@min(frame2_rows.len, frame3_rows.len)) |idx| {
        if (idx + 1 <= f3_card) {
            try std.testing.expectEqualStrings(frame3_rows[idx], frame2_rows[idx]);
        }
    }
    for (0..3) |_| _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
    try std.testing.expectEqual(
        app.shell.transcript_commit_state.stable.visual_offset,
        app.shell.transcript_commit_state.stable.history_visual_offset,
    );
    try std.testing.expect(!app.shell.transcript_commit_state.stable.history_catchup_pending);
}

test "pending card wire frame fuzz keeps blank separator across widths and flows" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5a17_b002);
    const rng = prng.random();
    const fixed_widths = [_]u16{ 27, 40, 98, 160 };
    const FlowKind = enum { steer_feedback, permission_feedback, esc_cancel_queued, finished_tool_prompt };
    const flows = [_]FlowKind{ .steer_feedback, .permission_feedback, .esc_cancel_queued, .finished_tool_prompt };

    for (0..64) |trial| {
        const cols: u16 = if (trial < fixed_widths.len) fixed_widths[trial] else rng.intRangeAtMost(u16, 27, 160);
        const rows: u16 = rng.intRangeAtMost(u16, 16, 30);
        const kind = flows[trial % flows.len];
        const paste_lines = rng.intRangeAtMost(usize, 1, 10);
        const trailing_nl = rng.boolean();
        const prior_lines = rng.intRangeAtMost(usize, 2, 22);

        var msg_buf: std.ArrayList(u8) = .empty;
        defer msg_buf.deinit(alloc);
        for (0..paste_lines) |i| {
            var lb: [32]u8 = undefined;
            try msg_buf.appendSlice(alloc, try std.mem.print(&lb, "FZ_MSG_{d:0>2}", .{i + 1}));
            if (i + 1 < paste_lines or trailing_nl) try msg_buf.append(alloc, '\n');
        }

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var file = try tmp.dir.createFile(std.testing.io, "pending-fuzz.log", .{ .read = true, .truncate = true });
        defer file.close(std.testing.io);

        var app = try CoordinatorTestApp.init(.{
            .alloc = alloc,
            .shell = .{
                .stdout_file = file,
                .layout = .{ .cols = cols, .rows = rows, .content_bottom = rows - 4, .divider_top_row = rows - 3, .input_row = rows - 2 },
                .owned_top_row = 1,
                .viewport_top_row = 1,
            },
        });
        defer app.deinit();
        try app.selected_model.appendSlice(alloc, "test-model");
        try app.shell.initBacking(alloc);
        try app.shell.enableShadowVt(alloc);
        defer app.shell.disableShadowVt();

        var physical = try vt_emulator.Grid.init(alloc, cols, rows);
        defer physical.deinit();
        physical.defer_sync_updates = false;
        var history: std.ArrayList(u8) = .empty;
        defer history.deinit(alloc);
        var offset: u64 = 0;

        for (0..prior_lines) |i| {
            var pb: [32]u8 = undefined;
            _ = try app.shell.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&pb, "CTX_{d:0>2}\n", .{i}), .unknown_raw);
        }
        const lid = types.ToolLifecycleId{ .turn_id = 1, .step_id = 1, .call_id = "fz-sh" };
        _ = try app.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = lid,
            .presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 1 },
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\"}",
            .step_order = .{ .step_id = 1, .ordinal = 0 },
        } });

        app.agent().stream.active = true;
        app.agent().stream.phase = .running;
        if (kind == .steer_feedback) {
            app.agent().worker.steering_messages = &.{msg_buf.items};
            app.agent().worker.waits_for_boundary = true;
        }

        app.shell.render_requests.request(.first_frame);
        try Runtime(CoordinatorTestApp).flushRequestedFrame(&app, (&app).agent());
        const b0 = try readCoordinatorFrameBytes(alloc, file, &offset);
        defer alloc.free(b0);
        try feedRewritePublicationFrame(alloc, &physical, &history, b0);
        for (0..3) |_| _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);

        switch (kind) {
            .steer_feedback => {
                _ = try app.shell.applyToolLifecycle(alloc, .{ .terminal = .{
                    .id = lid,
                    .outcome = .{ .kind = .completed, .summary = "Still running echo hi" },
                    .result_memory = .{},
                } });
            },
            .permission_feedback => {
                _ = try app.shell.applyToolLifecycle(alloc, .{ .terminal = .{
                    .id = lid,
                    .outcome = .{ .kind = .failed, .summary = "Denied echo hi" },
                    .result_memory = .{},
                } });
            },
            .esc_cancel_queued => {
                _ = try app.shell.applyToolLifecycle(alloc, .{ .terminal = .{
                    .id = lid,
                    .outcome = .{ .kind = .cancelled, .summary = "Cancelled echo hi" },
                    .result_memory = .{},
                } });
                _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "Cancelled by user\n", .unknown_raw);
            },
            .finished_tool_prompt => {
                _ = try app.shell.applyToolLifecycle(alloc, .{ .terminal = .{
                    .id = lid,
                    .outcome = .{ .kind = .completed, .summary = "Ran echo hi" },
                    .result_memory = .{ .command_process_presentation = .{ .exit_code = 0 } },
                } });
            },
        }
        for (0..3) |_| _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
        if (app.shell.transcript_commit_state == .stable) {
            app.shell.transcript_commit_state.stable.normal_buffer_recovery_pending = rng.boolean() or trial < 16;
        }
        const before_rows = try testSnapshotGridRows(alloc, &physical);
        defer testFreeGridRows(alloc, before_rows);

        app.agent().worker.steering_messages = &.{};
        app.agent().worker.waits_for_boundary = false;
        switch (kind) {
            .steer_feedback, .permission_feedback => {
                app.agent().worker.pending_feedback = &.{msg_buf.items};
                app.agent().stream.active = true;
                app.agent().stream.phase = .running;
            },
            .esc_cancel_queued => {
                app.agent().worker.steering_messages = &.{msg_buf.items};
                app.agent().stream.active = true;
                app.agent().stream.phase = .thinking;
            },
            .finished_tool_prompt => {
                app.agent().stream.active = false;
                app.agent().submission.pending = .{ .draft = .{
                    .turn_id = 2,
                    .prompt = try alloc.dupe(u8, msg_buf.items),
                    .images = &.{},
                    .skill_display_spans = &.{},
                } };
            },
        }

        _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
        const mid_rows = try testSnapshotGridRows(alloc, &physical);
        defer testFreeGridRows(alloc, mid_rows);
        const mid_dump = try rewritePublicationText(alloc, &physical, "");
        defer alloc.free(mid_dump);
        errdefer std.debug.print("wire fuzz trial={d} kind={t} {d}x{d} lines={d}\nMID:\n{s}\n", .{ trial, kind, cols, rows, paste_lines, mid_dump });

        const content_bottom = rows - 4;
        const needed_card_rows = paste_lines + @intFromBool(trailing_nl);
        const card_row_opt = try findGridRow(alloc, &physical, "┃ FZ_MSG_01");
        if (needed_card_rows + 5 <= content_bottom) {
            try std.testing.expect(card_row_opt != null);
        }
        if (card_row_opt) |card_row| {
            // Only verify blank gap when transcript rows precede the card.
            if (card_row > 1) {
                var has_transcript_above = false;
                for (0..card_row - 1) |ri| {
                    if (mid_rows[ri].len > 0) {
                        has_transcript_above = true;
                        break;
                    }
                }
                if (has_transcript_above) {
                    try std.testing.expectEqual(@as(usize, 0), mid_rows[card_row - 2].len);
                }
            }
        }
        if (kind == .steer_feedback or kind == .permission_feedback) {
            var saw_mid_working = false;
            var saw_mid_running = false;
            for (mid_rows) |rm| {
                if (std.mem.startsWith(u8, rm, "• Working") or std.mem.startsWith(u8, rm, "  Working")) saw_mid_working = true;
                if (std.mem.startsWith(u8, rm, "• Running") or std.mem.startsWith(u8, rm, "  Running")) saw_mid_running = true;
            }
            try std.testing.expect(saw_mid_working);
            try std.testing.expect(!saw_mid_running);
        }

        // Adopt into canonical transcript.
        app.agent().worker.pending_feedback = &.{};
        app.agent().worker.steering_messages = &.{};
        if (app.agent().submission.pending) |*p| p.phase = .adopted;
        app.agent().stream.phase = .working;
        const owned = try alloc.dupe(u8, msg_buf.items);
        defer alloc.free(owned);
        _ = try app.shell.writeUserPromptCard(alloc, &app.metrics, .{ .text = owned }, true, &.{});
        _ = try flushRebasedPublicationFrame(&app, file, &physical, &history, &offset);
        const after_rows = try testSnapshotGridRows(alloc, &physical);
        defer testFreeGridRows(alloc, after_rows);

        for (before_rows) |rb| {
            if (rb.len == 0 or std.mem.startsWith(u8, rb, "┋") or std.mem.startsWith(u8, rb, "• ") or std.mem.startsWith(u8, rb, "  ")) continue;
            var in_after = false;
            for (after_rows) |ra| {
                if (std.mem.eql(u8, rb, ra)) {
                    in_after = true;
                    break;
                }
            }
            if (!in_after) continue;
            var in_mid = false;
            for (mid_rows) |rm| {
                if (std.mem.eql(u8, rb, rm)) {
                    in_mid = true;
                    break;
                }
            }
            try std.testing.expect(in_mid);
        }
    }
}
