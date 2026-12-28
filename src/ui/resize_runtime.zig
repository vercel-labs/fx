const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../core/shared/debug_trace.zig");
const diagnostics = @import("../core/workspace/diagnostics.zig");
const io_mod = @import("../core/shared/io.zig");
const record_tape = @import("../core/workspace/record_tape.zig");
const types = @import("../core/shared/types.zig");
const transcript_runtime = @import("transcript/runtime.zig");
const transcript_io = @import("transcript/io.zig");
const cursor_probe = @import("terminal/cursor_probe.zig");
const ui_terminal = @import("terminal/terminal.zig");
const paint_plan = @import("render_engine/paint_plan.zig");

const Layout = types.Layout;
const Metrics = types.Metrics;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const ResizeObservation = transcript_runtime.ResizeObservation;
const ResizeObservationPhase = transcript_runtime.ResizeObservationPhase;
const ResizeObservationResult = transcript_runtime.ResizeObservationResult;

pub const CursorPosition = cursor_probe.Position;

pub const FrameCommit = enum {
    none,
    light,
    reset,
};

pub const supports_resize_signal = switch (builtin.target.os.tag) {
    .linux,
    .plan9,
    .illumos,
    .netbsd,
    .openbsd,
    .haiku,
    .macos,
    .ios,
    .watchos,
    .tvos,
    .visionos,
    .dragonfly,
    .freebsd,
    .serenity,
    => true,
    else => false,
};

pub const ResizeApprovalInterlock = struct {
    const resize_pending_bit: u8 = 1 << 0;
    const affirmative_claimed_bit: u8 = 1 << 1;
    const clear_resize_pending_mask: u8 = ~resize_pending_bit;
    const clear_affirmative_claimed_mask: u8 = ~affirmative_claimed_bit;

    // The signal handler only sets resize_pending_bit; event-loop code owns all clears.
    state: std.atomic.Value(u8) = .init(0),

    pub fn noteResizeSignal(self: *ResizeApprovalInterlock) void {
        _ = self.state.fetchOr(resize_pending_bit, .monotonic);
    }

    pub fn takeResizePending(self: *ResizeApprovalInterlock) bool {
        const previous = self.state.fetchAnd(
            clear_resize_pending_mask,
            .acq_rel,
        );
        return previous & resize_pending_bit != 0;
    }

    pub fn claimAffirmative(self: *ResizeApprovalInterlock) bool {
        return self.state.cmpxchgStrong(
            0,
            affirmative_claimed_bit,
            .acq_rel,
            .acquire,
        ) == null;
    }

    pub fn releaseAffirmative(self: *ResizeApprovalInterlock) void {
        const previous = self.state.fetchAnd(
            clear_affirmative_claimed_mask,
            .release,
        );
        std.debug.assert(previous & affirmative_claimed_bit != 0);
    }

    pub fn resizePending(self: *const ResizeApprovalInterlock) bool {
        return self.state.load(.acquire) & resize_pending_bit != 0;
    }

    fn affirmativeClaimed(self: *const ResizeApprovalInterlock) bool {
        return self.state.load(.acquire) & affirmative_claimed_bit != 0;
    }
};

pub const RedrawMode = enum {
    resize_light,
    replay_viewport,
    reanchor_top,
};

test "resize pending wins before an affirmative claim" {
    var interlock = ResizeApprovalInterlock{};

    interlock.noteResizeSignal();

    try std.testing.expect(!interlock.claimAffirmative());
    try std.testing.expect(interlock.resizePending());
    try std.testing.expect(interlock.takeResizePending());
    try std.testing.expect(!interlock.resizePending());
}

test "affirmative claim preserves a later resize through release" {
    var interlock = ResizeApprovalInterlock{};

    try std.testing.expect(interlock.claimAffirmative());
    try std.testing.expect(interlock.affirmativeClaimed());
    interlock.noteResizeSignal();
    interlock.releaseAffirmative();

    try std.testing.expect(!interlock.affirmativeClaimed());
    try std.testing.expect(interlock.resizePending());
    try std.testing.expect(interlock.takeResizePending());
}

fn measuredCursorRowDelta(expected_row: u32, actual_row: u16) i32 {
    const expected: i64 = @intCast(expected_row);
    const actual: i64 = actual_row;
    return @intCast(std.math.clamp(
        expected - actual,
        @as(i64, std.math.minInt(i32)),
        @as(i64, std.math.maxInt(i32)),
    ));
}

fn expectedResizeCursorRow(shell: *const TranscriptRuntime, new_layout: Layout) ?u32 {
    if (shell.owned_top_row != 1 or
        (new_layout.cols == shell.layout.cols and new_layout.rows == shell.layout.rows))
    {
        return null;
    }
    return shell.estimatedReflowedCursorRow(new_layout.cols);
}

pub fn requestRedraw(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    mode: RedrawMode,
) !void {
    diagnostics.recordRenderEvent(
        .redraw,
        "mode={s} terminal={d}x{d} owned_top={d} viewport_top={d} content_bottom={d} cursor={d},{d}",
        .{ @tagName(mode), shell.layout.cols, shell.layout.rows, shell.owned_top_row, shell.viewport_top_row, shell.layout.content_bottom, shell.cursor_row, shell.cursor_col },
    );
    debug_trace.logf("resize", "request_redraw mode={s} layout={d}x{d} viewport_top={d} content_bottom={d} cursor={d},{d}", .{ @tagName(mode), shell.layout.cols, shell.layout.rows, shell.viewport_top_row, shell.layout.content_bottom, shell.cursor_row, shell.cursor_col });
    switch (mode) {
        .resize_light, .replay_viewport => {
            if (shell.cursor_row > shell.layout.content_bottom) {
                shell.cursor_row = shell.layout.content_bottom;
            }
            shell.viewport_clear_pending = true;
            shell.markTranscriptDirty();
            if (mode == .replay_viewport) {
                shell.reserveVisibleViewportRows(shell.min_visible_viewport_rows);
            }
            shell.footer_viewport.invalidateAfterExternalClear();
            try recordOwnedBandInvalidation(shell, .resize);
        },
        .reanchor_top => try reanchorTopForFrame(shell, metrics),
    }
    shell.render_requests.request(.footer);
}

fn reanchorTopForFrame(shell: *TranscriptRuntime, metrics: *Metrics) !void {
    metrics.full_redraws += 1;
    shell.cursor_row = shell.owned_top_row;
    shell.cursor_col = 1;
    shell.viewport_top_row = shell.owned_top_row;
    shell.pending_scroll_compact = false;
    shell.invalidateTranscriptAnchor("reanchor_top_frame");
    shell.markTranscriptDirty();
    shell.footer_viewport.invalidateAfterExternalClear();
    try recordOwnedBandInvalidation(shell, .viewport_reanchor);
    debug_trace.logf(
        "frame_plan",
        "reanchor_top_frame_deferred owned_top={d} rows={d}",
        .{ shell.owned_top_row, shell.layout.rows },
    );
}

fn terminalInputWaiting(terminal: anytype) bool {
    const Terminal = switch (@typeInfo(@TypeOf(terminal))) {
        .pointer => |pointer| pointer.child,
        else => @TypeOf(terminal),
    };
    if (comptime !@hasDecl(Terminal, "inputWaiting")) return false;
    return terminal.inputWaiting();
}

pub fn collectResizeFacts(
    terminal: anytype,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    probe: *cursor_probe.Parser,
    resize_interlock: *ResizeApprovalInterlock,
    footer_rows: u16,
    debounce_ms: i64,
    cursor_probe_allowed: bool,
) !void {
    const now = io_mod.milliTimestamp();

    if (supports_resize_signal) {
        if (cursor_probe_allowed) resumeResizeCursorProbeAfterPaste(probe, now);
        // A reply that waits unread was only read late, so a due deadline
        // waits while terminal bytes wait.
        const probe_result: cursor_probe.PollResult = if (probe.due(now) and terminalInputWaiting(terminal)) .none else probe.poll(now);
        switch (probe_result) {
            .none => {},
            .probe_timed_out => {
                debug_trace.logf("resize", "cursor_measure_failed err=Timeout", .{});
                finishPendingResizeProbe(shell, null);
            },
            .late_window_expired => {
                debug_trace.logf("resize", "cursor_measure_late_window_expired", .{});
            },
        }

        _ = admitResizeSignal(
            shell,
            resize_interlock,
            now,
            debounce_ms,
            "facts",
        );

        if (resizeObservationAwaiting(shell.pending_resize_observation)) {
            if (probe.isWaiting()) return;
            finishPendingResizeProbe(shell, null);
        }

        if (shell.render_requests.resize_dirty) {
            if (queuedObservationMatchesDeadline(shell)) {
                if (now < shell.render_requests.resize_apply_after_ms) return;
                try settlePendingResize(
                    terminal,
                    shell,
                    metrics,
                    probe,
                    footer_rows,
                    debounce_ms,
                    cursor_probe_allowed,
                    now,
                );
                return;
            }
            if (cursor_probe_allowed and !probe.canBegin()) return;
            try observeDirtyResize(
                terminal,
                shell,
                metrics,
                probe,
                footer_rows,
                cursor_probe_allowed,
                now,
            );
            return;
        }
        if (!shell.render_requests.pending_settled_width_reflow or
            now < shell.render_requests.resize_apply_after_ms)
        {
            return;
        }
        try settlePendingResize(
            terminal,
            shell,
            metrics,
            probe,
            footer_rows,
            debounce_ms,
            cursor_probe_allowed,
            now,
        );
        return;
    }

    try applyPolledLayout(terminal, shell, metrics, footer_rows);
}

/// Without resize signals (Windows, wasm), the loop reads the terminal's
/// size each pass, and a new or unreadable size reaches fx here. A new size
/// goes on the tape, as every live size change does
/// (`applyResizeWithLayoutResolved`).
fn applyPolledLayout(terminal: anytype, shell: *TranscriptRuntime, metrics: *Metrics, footer_rows: u16) !void {
    const next_layout = readTerminalLayout(terminal, shell, footer_rows) catch |err| {
        try handleInvalidResize(shell, err);
        return;
    };
    const size_changed = next_layout.rows != shell.layout.rows or next_layout.cols != shell.layout.cols;
    if (!size_changed and !shell.terminal_dimensions_invalid) return;

    if (size_changed) record_tape.recordResize(next_layout.cols, next_layout.rows);
    shell.layout = next_layout;
    shell.terminal_dimensions_invalid = false;
    try recordOwnedBandInvalidation(shell, .resize);
    metrics.debounced_resizes += 1;
    try requestRedraw(shell, metrics, .replay_viewport);
}

/// The terminal may no longer have the size fx painted at: a resize signal
/// came, or a read found another size or none (`readTerminalLayout`). The
/// kept start of a cut paint holds bytes for the old size, so it is dropped
/// here, and the paint starts again: once per signal or read, never per loop
/// pass (`tests/tla/resize_runtime/ResizeLifecycle.tla` CutValid,
/// SettlesAfterBurst). Every way a size reaches fx comes here, and nothing
/// else drops the kept paint for a resize.
fn terminalGeometryMayHaveChanged(shell: *TranscriptRuntime) void {
    shell.forgetScreenPaintCut(.resize);
}

/// Reads the terminal's size for the resize lifecycle. Every read of it goes
/// through here, so one that finds a size other than fx's layout, or none,
/// drops the kept paint even when no signal announced the change.
fn readTerminalLayout(terminal: anytype, shell: *TranscriptRuntime, footer_rows: u16) !Layout {
    const next_layout = terminal.queryLayout(footer_rows) catch |err| {
        terminalGeometryMayHaveChanged(shell);
        return err;
    };
    if (next_layout.rows != shell.layout.rows or next_layout.cols != shell.layout.cols) {
        terminalGeometryMayHaveChanged(shell);
    }
    return next_layout;
}

pub fn admitResizeSignal(
    shell: *TranscriptRuntime,
    resize_interlock: *ResizeApprovalInterlock,
    now_ms: i64,
    debounce_ms: i64,
    source: []const u8,
) bool {
    if (!supports_resize_signal or !resize_interlock.takeResizePending()) return false;
    // fx cannot tell a signal at the same size from a bounce to another size
    // and back that it reads once, so every signal counts as a new size.
    terminalGeometryMayHaveChanged(shell);
    shell.render_requests.observeResizeSignal(now_ms, debounce_ms);
    debug_trace.logf(
        "frame_schedule",
        "resize_block begin source={s} apply_after_ms={d} pending_reason_count={d}",
        .{
            source,
            shell.render_requests.resize_apply_after_ms,
            shell.render_requests.pendingReasonCount(),
        },
    );
    return true;
}

pub fn lifecycleIdle(shell: anytype) bool {
    return !shell.render_requests.resizeLifecyclePending() and
        shell.pending_resize_observation == null and
        !shell.terminal_dimensions_invalid;
}

pub fn blocksFrameCommit(shell: anytype) bool {
    return shell.render_requests.blocksFrameCommit() or
        resizeObservationAwaiting(shell.pending_resize_observation) or
        resizeLightCommitted(shell.pending_resize_observation);
}

fn resizeLightReady(shell: anytype) bool {
    const observation = shell.pending_resize_observation orelse return false;
    return observation.phase == .live and
        !resizeObservationAwaiting(observation) and
        shell.render_requests.pending_settled_width_reflow and
        !shell.terminal_reset_pending;
}

/// A settled resize requested its reset, which has not committed yet. It
/// stays queued until `acknowledgeFrameCommit(.reset)`, and every branch
/// that asks whether a reset is queued reads it here.
fn settledResetQueued(shell: anytype) bool {
    const observation = shell.pending_resize_observation orelse return false;
    return observation.phase == .reset_queued and shell.terminal_reset_pending;
}

/// A settled reflow is still owed (`pending_settled_width_reflow`, set by
/// the light frame) or its reset is queued.
fn settledReflowOutstanding(shell: anytype) bool {
    return shell.render_requests.pending_settled_width_reflow or settledResetQueued(shell);
}

pub fn pendingFrameCommit(shell: anytype, resize_reason: bool) FrameCommit {
    if (settledResetQueued(shell)) return .reset;
    if (resize_reason and resizeLightReady(shell)) return .light;
    return .none;
}

pub fn acknowledgeFrameCommit(shell: anytype, commit: FrameCommit) void {
    switch (commit) {
        .none => {},
        .light => {
            const observation = shell.pending_resize_observation orelse return;
            if (observation.phase != .live) return;
            shell.pending_resize_observation.?.phase = .settle_pending;
        },
        .reset => {
            const observation = shell.pending_resize_observation orelse return;
            if (observation.phase != .reset_queued) return;
            shell.pending_resize_observation = null;
            shell.resize_history_row_delta = null;
            shell.render_requests.acknowledgeSettledResizeCommit();
            debug_trace.logf("resize", "settled_reset_committed", .{});
        },
    }
}

fn resizeObservationAwaiting(observation: ?ResizeObservation) bool {
    const pending = observation orelse return false;
    return switch (pending.result) {
        .awaiting => true,
        .measured, .unavailable => false,
    };
}

fn resizeLightCommitted(observation: ?ResizeObservation) bool {
    const pending = observation orelse return false;
    return pending.phase == .settle_pending;
}

fn queuedObservationMatchesDeadline(shell: *const TranscriptRuntime) bool {
    const observation = shell.pending_resize_observation orelse return false;
    return settledResetQueued(shell) and
        observation.apply_after_ms == shell.render_requests.resize_apply_after_ms;
}

fn observeDirtyResize(
    terminal: anytype,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    probe: *cursor_probe.Parser,
    footer_rows: u16,
    cursor_probe_allowed: bool,
    now_ms: i64,
) !void {
    const next_layout = readTerminalLayout(terminal, shell, footer_rows) catch |err| {
        try handleInvalidResize(shell, err);
        if (!settledReflowOutstanding(shell)) {
            shell.pending_resize_observation = null;
        } else if (shell.pending_resize_observation) |*observation| {
            observation.result = .unavailable;
            observation.apply_after_ms = shell.render_requests.resize_apply_after_ms;
        }
        shell.render_requests.completeResizeGeometry(false);
        logResizeBlockEnd(shell);
        return;
    };

    const recovering_invalid_dimensions = shell.terminal_dimensions_invalid;
    const size_changed = next_layout.rows != shell.layout.rows or
        next_layout.cols != shell.layout.cols;
    if (!size_changed and !settledReflowOutstanding(shell)) {
        // A signal means the terminal had another size, even when fx reads
        // its own size again: the terminal can go there and back before fx
        // reads it, and reflow or scroll the screen meanwhile. Ghostty moves
        // the top rows into history when the rows shrink and adds blank rows
        // at the bottom when they grow back. So the screen owes the settled
        // replay a new size owes (`tests/tla/resize_runtime/ResizeLifecycle.tla`
        // RepaintsAfterBurst).
        shell.render_requests.oweSettledReplay();
    }
    if (!size_changed and recovering_invalid_dimensions) {
        // The recovery settles the resize, and the read ends here.
        try applyResizeWithLayoutResolved(shell, metrics, next_layout, true, null);
        shell.render_requests.completeResizeGeometry(false);
        logResizeBlockEnd(shell);
        return;
    }
    // Read where it decides, after nothing above changed it
    // (`tests/tla/resize_runtime/ResizeLifecycle.tla` NoStuck).
    const queued_reset = settledResetQueued(shell);

    if (!size_changed) {
        const phase: ResizeObservationPhase = if (queued_reset)
            .reset_queued
        else if (resizeLightCommitted(shell.pending_resize_observation))
            .settle_pending
        else
            .live;
        shell.pending_resize_observation = .{
            .layout = next_layout,
            .apply_after_ms = shell.render_requests.resize_apply_after_ms,
            .expected_row = null,
            .result = .unavailable,
            .phase = phase,
        };
        if (queued_reset) return;
        shell.render_requests.completeResizeGeometry(false);
        logResizeBlockEnd(shell);
        return;
    }

    const phase: ResizeObservationPhase = if (queued_reset) .reset_queued else .live;
    try prepareResizeObservation(
        terminal,
        shell,
        probe,
        next_layout,
        phase,
        cursor_probe_allowed,
        now_ms,
    );
    if (queued_reset) return;

    try applyResizeWithLayoutResolved(shell, metrics, next_layout, false, null);
    logResizeBlockEnd(shell);
}

fn prepareResizeObservation(
    terminal: anytype,
    shell: *TranscriptRuntime,
    probe: *cursor_probe.Parser,
    next_layout: Layout,
    phase: ResizeObservationPhase,
    cursor_probe_allowed: bool,
    now_ms: i64,
) !void {
    if (phase == .live) shell.resize_history_row_delta = null;
    const expected_row = expectedResizeCursorRow(shell, next_layout);
    var result: ResizeObservationResult = .unavailable;
    if (cursor_probe_allowed and expected_row != null and next_layout.cols >= cursor_probe.confirmation_tag_column and probe.canBegin()) {
        const protocol = resizeCursorProbeProtocol();
        const deadline_ms = addMillis(now_ms, cursor_probe.response_idle_timeout_ms);
        try probe.begin(protocol, deadline_ms);
        terminal.requestResizeCursorPosition(protocol) catch |err| {
            probe.cancel();
            debug_trace.logf("resize", "cursor_measure_failed err={s}", .{@errorName(err)});
            shell.pending_resize_observation = .{
                .layout = next_layout,
                .apply_after_ms = shell.render_requests.resize_apply_after_ms,
                .expected_row = expected_row,
                .result = .unavailable,
                .phase = phase,
            };
            return;
        };
        result = .awaiting;
        debug_trace.logf(
            "resize",
            "cursor_measure_requested protocol={s} expected_reflow_row={d} apply_after_ms={d} deadline_ms={d} phase={s}",
            .{
                @tagName(protocol),
                expected_row.?,
                shell.render_requests.resize_apply_after_ms,
                deadline_ms,
                @tagName(phase),
            },
        );
    } else if (expected_row != null and next_layout.cols < cursor_probe.confirmation_tag_column) {
        debug_trace.logf(
            "resize",
            "cursor_measure_skipped reason=terminal_too_narrow cols={d}",
            .{next_layout.cols},
        );
    }
    shell.pending_resize_observation = .{
        .layout = next_layout,
        .apply_after_ms = shell.render_requests.resize_apply_after_ms,
        .expected_row = expected_row,
        .result = result,
        .phase = phase,
    };
}

fn settlePendingResize(
    terminal: anytype,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    probe: *cursor_probe.Parser,
    footer_rows: u16,
    debounce_ms: i64,
    cursor_probe_allowed: bool,
    now_ms: i64,
) !void {
    const observation = shell.pending_resize_observation orelse ResizeObservation{
        .layout = shell.layout,
        .apply_after_ms = shell.render_requests.resize_apply_after_ms,
        .expected_row = null,
        .result = .unavailable,
        .phase = .live,
    };
    if (resizeObservationAwaiting(observation)) return;

    const next_layout = readTerminalLayout(terminal, shell, footer_rows) catch |err| {
        try handleInvalidResize(shell, err);
        shell.render_requests.completeResizeGeometry(false);
        logResizeBlockEnd(shell);
        return;
    };
    if (next_layout.rows != observation.layout.rows or
        next_layout.cols != observation.layout.cols)
    {
        shell.render_requests.observeResizeSignal(now_ms, debounce_ms);
        const phase: ResizeObservationPhase = if (settledResetQueued(shell))
            .reset_queued
        else
            .live;
        try prepareResizeObservation(
            terminal,
            shell,
            probe,
            next_layout,
            phase,
            cursor_probe_allowed,
            now_ms,
        );
        if (phase == .reset_queued) return;
        try applyResizeWithLayoutResolved(shell, metrics, next_layout, false, null);
        logResizeBlockEnd(shell);
        return;
    }

    const history_row_delta: ?i32 = switch (observation.result) {
        .measured => |delta| delta,
        .awaiting, .unavailable => null,
    };
    // `applyResizeWithLayoutResolved` queues the reset and marks the
    // observation, so it can tell a first settle from one that rebases.
    shell.pending_resize_observation = observation;
    try applyResizeWithLayoutResolved(
        shell,
        metrics,
        next_layout,
        true,
        history_row_delta,
    );
    shell.render_requests.completeResizeGeometry(false);
    logResizeBlockEnd(shell);
}

pub fn completeResizeCursorProbe(
    shell: *TranscriptRuntime,
    position: CursorPosition,
) void {
    finishPendingResizeProbe(shell, position);
}

pub fn cancelResizeCursorProbe(shell: *TranscriptRuntime) void {
    if (resizeObservationAwaiting(shell.pending_resize_observation)) finishPendingResizeProbe(shell, null);
}

pub fn suspendResizeCursorProbeForPaste(probe: *cursor_probe.Parser) void {
    if (!probe.suspendForPaste()) return;
    debug_trace.logf("resize", "cursor_measure_paused reason=paste_start", .{});
}

pub fn resumeResizeCursorProbeAfterPaste(probe: *cursor_probe.Parser, now_ms: i64) void {
    if (!probe.resumeAfterPaste(now_ms)) return;
    debug_trace.logf("resize", "cursor_measure_resumed reason=paste_end", .{});
}

fn finishPendingResizeProbe(
    shell: *TranscriptRuntime,
    position: ?CursorPosition,
) void {
    const observation = shell.pending_resize_observation orelse {
        debug_trace.logf("resize", "cursor_measure_orphan_response", .{});
        return;
    };
    if (!resizeObservationAwaiting(observation)) {
        debug_trace.logf("resize", "cursor_measure_orphan_response", .{});
        return;
    }

    if (shell.render_requests.resize_apply_after_ms != observation.apply_after_ms) {
        shell.pending_resize_observation.?.result = .unavailable;
        shell.pending_resize_observation.?.apply_after_ms =
            shell.render_requests.resize_apply_after_ms;
        debug_trace.logf(
            "resize",
            "cursor_measure_stale probe_apply_after_ms={d} current_apply_after_ms={d}",
            .{
                observation.apply_after_ms,
                shell.render_requests.resize_apply_after_ms,
            },
        );
        return;
    }

    const row_delta = if (position) |actual|
        if (observation.expected_row) |expected_row|
            measuredCursorRowDelta(expected_row, actual.row)
        else
            null
    else
        null;
    shell.pending_resize_observation.?.result = if (row_delta) |delta|
        .{ .measured = delta }
    else
        .unavailable;
    shell.resize_history_row_delta = row_delta;
    debug_trace.logf(
        "resize",
        "cursor_measure expected_reflow_row={d} actual_row={d} actual_col={d} history_row_delta={d} valid={s}",
        .{
            observation.expected_row orelse 0,
            if (position) |actual| actual.row else 0,
            if (position) |actual| actual.col else 0,
            row_delta orelse 0,
            if (row_delta != null) "true" else "false",
        },
    );
}

fn logResizeBlockEnd(shell: *const TranscriptRuntime) void {
    debug_trace.logf(
        "frame_schedule",
        "resize_block end pending_reason_count={d} invalidations={d}",
        .{
            shell.render_requests.pendingReasonCount(),
            shell.render_requests.pendingInvalidations().len,
        },
    );
}

fn addMillis(now_ms: i64, duration_ms: i64) i64 {
    return std.math.add(i64, now_ms, duration_ms) catch std.math.maxInt(i64);
}

fn resizeCursorProbeProtocol() cursor_probe.Protocol {
    return if (io_mod.getenv("TMUX") != null) .ansi_tagged else .private;
}

fn handleInvalidResize(shell: *TranscriptRuntime, err: anyerror) !void {
    if (!ui_terminal.isInvalidLayoutError(err)) return err;
    if (!shell.has_committed_frame) return err;
    shell.terminal_dimensions_invalid = true;
    try recordOwnedBandInvalidation(shell, .resize);
    shell.footer_viewport.invalidateAfterExternalClear();
    debug_trace.logf(
        "resize",
        "invalid_dimensions err={s} prior_layout={d}x{d} owned_top={d} pending_invalidations={d}",
        .{ @errorName(err), shell.layout.cols, shell.layout.rows, shell.owned_top_row, shell.render_requests.pendingInvalidations().len },
    );
}

fn recordOwnedBandInvalidation(
    shell: *TranscriptRuntime,
    reason: paint_plan.FrameInvalidationReason,
) !void {
    if (shell.layout.rows == 0) return;
    var top = shell.owned_top_row;
    if (top == 0 or top > shell.layout.rows) top = 1;
    try shell.recordFrameInvalidation(.{
        .reason = reason,
        .top = top,
        .bottom = shell.layout.rows,
    });
}

/// Resize-path worker that is pure in terms of I/O (no fd access, no
/// ioctl). Tests drive this directly with a constructed `Layout` so
/// the resize decision tree can be exercised deterministically.
pub fn applyResizeWithLayout(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    new_layout: Layout,
    settled: bool,
) !void {
    return applyResizeWithLayoutResolved(shell, metrics, new_layout, settled, null);
}

fn applyResizeWithLayoutResolved(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    new_layout: Layout,
    settled: bool,
    history_row_delta: ?i32,
) !void {
    const size_changed = new_layout.rows != shell.layout.rows or new_layout.cols != shell.layout.cols;
    const recovering_invalid_dimensions = shell.terminal_dimensions_invalid;
    if (size_changed) record_tape.recordResize(new_layout.cols, new_layout.rows);
    const reset_queued = settledResetQueued(shell);
    const picked_mode = resizeModeForSignalPass(
        shell.layout,
        new_layout,
        settledReflowOutstanding(shell) or recovering_invalid_dimensions,
        settled,
    );

    debug_trace.logf("resize", "apply old={d}x{d} new={d}x{d} size_changed={s} settled={s} pending_width_reflow={s} mode={s}", .{
        shell.layout.cols,                                                           shell.layout.rows,
        new_layout.cols,                                                             new_layout.rows,
        if (size_changed) "true" else "false",                                       if (settled) "true" else "false",
        if (shell.render_requests.pending_settled_width_reflow) "true" else "false", if (picked_mode) |m| @tagName(m) else "null",
    });

    const mode = picked_mode orelse return;
    diagnostics.recordRenderEvent(
        .resize,
        "old={d}x{d} new={d}x{d} settled={} mode={s} history_delta={any} pending_reflow={} invalid_dimensions={}",
        .{ shell.layout.cols, shell.layout.rows, new_layout.cols, new_layout.rows, settled, @tagName(mode), history_row_delta, shell.render_requests.pending_settled_width_reflow, recovering_invalid_dimensions },
    );
    const needs_owned_band_invalidation = size_changed or recovering_invalid_dimensions;

    if (!settled) {
        // .resize_light is the only unsettled mode, so the size changed here.
        std.debug.assert(size_changed);
        shell.layout = new_layout;
        shell.terminal_dimensions_invalid = false;
        try recordOwnedBandInvalidation(shell, .resize);
        metrics.debounced_resizes += 1;
        shell.render_requests.completeResizeGeometry(true);
        // Shadow-grid reconciliation is part of the next frame commit.
        // Resizing the shadow here would make it describe terminal
        // reflow that has not yet been committed.
        try requestRedraw(shell, metrics, mode);
        return;
    }

    if (needs_owned_band_invalidation) {
        shell.layout = new_layout;
        shell.terminal_dimensions_invalid = false;
        try recordOwnedBandInvalidation(shell, .resize);
    }
    metrics.debounced_resizes += 1;

    if (shell.render_requests.pending_settled_width_reflow or reset_queued) {
        if (shell.pending_resize_observation) |*observation| {
            observation.phase = .reset_queued;
        } else {
            shell.pending_resize_observation = .{
                .layout = new_layout,
                .apply_after_ms = shell.render_requests.resize_apply_after_ms,
                .expected_row = null,
                .result = if (history_row_delta) |delta|
                    .{ .measured = delta }
                else
                    .unavailable,
                .phase = .reset_queued,
            };
        }
    }
    if (reset_queued) {
        // One resize requests one reset: a resize that settles
        // again before its reset commits, at a new size or the same one,
        // moves that reset to its geometry and delta instead of requesting
        // another, which would drop a cut paint the reset kept.
        try shell.rebaseTerminalResetAfterResize(metrics, history_row_delta);
        debug_trace.logf("resize", "queued_reset_rebased layout={d}x{d}", .{ new_layout.cols, new_layout.rows });
    } else if (shell.render_requests.pending_settled_width_reflow or size_changed) {
        try shell.requestTerminalResetAfterResize(metrics, history_row_delta);
    }
    // The queued reset carries the reflow until its commit, so no later
    // loop pass settles it again.
    shell.render_requests.handSettledReflowToReset();
    try requestRedraw(shell, metrics, mode);
}

fn resizeModeForSignalPass(old_layout: Layout, new_layout: Layout, pending_replay: bool, settled: bool) ?RedrawMode {
    const size_changed = new_layout.rows != old_layout.rows or new_layout.cols != old_layout.cols;
    if (!settled) {
        return if (size_changed) .resize_light else null;
    }

    const should_replay = pending_replay or size_changed;
    if (!should_replay) return null;
    return .replay_viewport;
}

fn launchTestLayout() Layout {
    return .{
        .rows = 24,
        .cols = 120,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    };
}

const InputWaitingTerminal = struct {
    waiting: bool,

    pub fn inputWaiting(self: InputWaitingTerminal) bool {
        return self.waiting;
    }

    fn queryLayout(_: InputWaitingTerminal, _: u16) !Layout {
        return error.TestUnexpectedLayoutQuery;
    }

    fn requestResizeCursorPosition(_: InputWaitingTerminal, _: cursor_probe.Protocol) !void {
        return error.TestUnexpectedCursorProbe;
    }
};

test "a resize cursor probe whose reply waits unread does not time out" {
    if (!supports_resize_signal) return error.SkipZigTest;
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    shell.layout = launchTestLayout();
    shell.pending_resize_observation = .{
        .layout = launchTestLayout(),
        .apply_after_ms = 0,
        .expected_row = 13,
        .result = .awaiting,
        .phase = .live,
    };
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    try probe.begin(.ansi_tagged, 1);
    var resize_interlock = ResizeApprovalInterlock{};

    try collectResizeFacts(InputWaitingTerminal{ .waiting = true }, &shell, &metrics, &probe, &resize_interlock, 2, 0, true);
    try std.testing.expect(probe.mode == .waiting);
    try std.testing.expect(resizeObservationAwaiting(shell.pending_resize_observation));

    try collectResizeFacts(InputWaitingTerminal{ .waiting = false }, &shell, &metrics, &probe, &resize_interlock, 2, 0, true);
    try std.testing.expect(probe.mode != .waiting);
}

const InvalidLayoutTerminal = struct {
    fn queryLayout(_: InvalidLayoutTerminal, _: u16) !Layout {
        return error.UnableToReadTerminalSize;
    }

    fn requestResizeCursorPosition(_: InvalidLayoutTerminal, _: cursor_probe.Protocol) !void {
        return error.TestResizeCursorPositionUnavailable;
    }
};

const LiveResizeTerminal = struct {
    layout: Layout,

    fn queryLayout(self: LiveResizeTerminal, _: u16) !Layout {
        return self.layout;
    }

    fn requestResizeCursorPosition(_: LiveResizeTerminal, _: cursor_probe.Protocol) !void {
        return error.TestUnexpectedCursorProbe;
    }
};

const ProbeOrderingTerminal = struct {
    layout: Layout,
    shell: *TranscriptRuntime,
    requested: *bool,
    layout_cols_at_request: *u16,

    fn queryLayout(self: ProbeOrderingTerminal, _: u16) !Layout {
        return self.layout;
    }

    fn requestResizeCursorPosition(
        self: ProbeOrderingTerminal,
        _: cursor_probe.Protocol,
    ) !void {
        self.requested.* = true;
        self.layout_cols_at_request.* = self.shell.layout.cols;
    }
};

test "changed live resize requests cursor position before applying geometry" {
    const alloc = std.testing.allocator;
    const next_layout: Layout = .{
        .rows = 40,
        .cols = 100,
        .content_bottom = 36,
        .divider_top_row = 37,
        .input_row = 38,
        .divider_bottom_row = 39,
        .hint_row = 40,
    };
    var shell = TranscriptRuntime{
        .layout = launchTestLayout(),
        .owned_top_row = 1,
        .has_committed_frame = true,
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);
    var requested = false;
    var layout_cols_at_request: u16 = 0;
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var resize_interlock = ResizeApprovalInterlock{};
    resize_interlock.noteResizeSignal();

    try collectResizeFacts(
        ProbeOrderingTerminal{
            .layout = next_layout,
            .shell = &shell,
            .requested = &requested,
            .layout_cols_at_request = &layout_cols_at_request,
        },
        &shell,
        &metrics,
        &probe,
        &resize_interlock,
        4,
        80,
        true,
    );

    try std.testing.expect(requested);
    try std.testing.expectEqual(@as(u16, 120), layout_cols_at_request);
    try std.testing.expectEqual(next_layout, shell.layout);
    try std.testing.expect(probe.interceptsInput());
    try std.testing.expect(blocksFrameCommit(&shell));
}

test "signal fact pass applies changed geometry before the settle deadline" {
    const next_layout: Layout = .{
        .rows = 40,
        .cols = 120,
        .content_bottom = 36,
        .divider_top_row = 37,
        .input_row = 38,
        .divider_bottom_row = 39,
        .hint_row = 40,
    };
    var shell = TranscriptRuntime{
        .layout = launchTestLayout(),
        .owned_top_row = 2,
        .has_committed_frame = true,
    };
    defer shell.deinit(std.testing.allocator);
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var resize_interlock = ResizeApprovalInterlock{};
    resize_interlock.noteResizeSignal();

    try collectResizeFacts(
        LiveResizeTerminal{ .layout = next_layout },
        &shell,
        &metrics,
        &probe,
        &resize_interlock,
        4,
        80,
        true,
    );

    try std.testing.expectEqual(next_layout, shell.layout);
    try std.testing.expect(!shell.render_requests.resize_dirty);
    try std.testing.expect(shell.render_requests.pending_settled_width_reflow);
    try std.testing.expect(shell.render_requests.hasReason(.resize));
}

test "committed light phase blocks intervening frames until reset is queued" {
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    shell.render_requests.completeResizeGeometry(true);
    shell.pending_resize_observation = .{
        .layout = launchTestLayout(),
        .apply_after_ms = 100,
        .expected_row = 13,
        .result = .{ .measured = 3 },
        .phase = .live,
    };

    try std.testing.expectEqual(FrameCommit.light, pendingFrameCommit(&shell, true));
    try std.testing.expect(!blocksFrameCommit(&shell));

    acknowledgeFrameCommit(&shell, .light);

    try std.testing.expectEqual(
        ResizeObservationPhase.settle_pending,
        shell.pending_resize_observation.?.phase,
    );
    try std.testing.expect(blocksFrameCommit(&shell));

    shell.pending_resize_observation.?.phase = .reset_queued;
    shell.terminal_reset_pending = true;
    shell.render_requests.handSettledReflowToReset();
    try std.testing.expect(!blocksFrameCommit(&shell));
}

test "pre-paint cursor delta survives live apply until reset commit" {
    const alloc = std.testing.allocator;
    const next_layout: Layout = .{
        .rows = 40,
        .cols = 100,
        .content_bottom = 36,
        .divider_top_row = 37,
        .input_row = 38,
        .divider_bottom_row = 39,
        .hint_row = 40,
    };
    var shell = TranscriptRuntime{
        .layout = launchTestLayout(),
        .owned_top_row = 1,
        .has_committed_frame = true,
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);
    shell.shadow_vt.?.cursor_row = 12;
    var requested = false;
    var layout_cols_at_request: u16 = 0;
    const terminal = ProbeOrderingTerminal{
        .layout = next_layout,
        .shell = &shell,
        .requested = &requested,
        .layout_cols_at_request = &layout_cols_at_request,
    };
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var resize_interlock = ResizeApprovalInterlock{};
    resize_interlock.noteResizeSignal();

    try collectResizeFacts(
        terminal,
        &shell,
        &metrics,
        &probe,
        &resize_interlock,
        4,
        0,
        true,
    );
    const expected_row = shell.pending_resize_observation.?.expected_row.?;
    try std.testing.expect(expected_row > 3);
    const actual_row: u16 = @intCast(expected_row - 3);
    probe.cancel();
    completeResizeCursorProbe(&shell, .{ .row = actual_row, .col = 1 });
    try std.testing.expect(!blocksFrameCommit(&shell));

    try std.testing.expectEqual(
        @as(i32, 3),
        shell.pending_resize_observation.?.result.measured,
    );
    try std.testing.expectEqual(@as(?i32, 3), shell.resize_history_row_delta);

    try collectResizeFacts(
        terminal,
        &shell,
        &metrics,
        &probe,
        &resize_interlock,
        4,
        0,
        true,
    );

    try std.testing.expect(shell.terminal_reset_pending);
    try std.testing.expectEqual(
        transcript_runtime.ResizeObservationPhase.reset_queued,
        shell.pending_resize_observation.?.phase,
    );
    try std.testing.expectEqual(@as(?i32, 3), shell.resize_history_row_delta);
    // The queued reset carries the settled reflow now.
    try std.testing.expect(!shell.render_requests.pending_settled_width_reflow);

    try std.testing.expectEqual(FrameCommit.reset, pendingFrameCommit(&shell, true));
    acknowledgeFrameCommit(&shell, .reset);

    try std.testing.expectEqual(@as(?ResizeObservation, null), shell.pending_resize_observation);
    try std.testing.expectEqual(@as(?i32, null), shell.resize_history_row_delta);
    try std.testing.expect(!shell.render_requests.resizeLifecyclePending());
}

test "one settled resize requests one reset, however many loop passes come before its commit" {
    const alloc = std.testing.allocator;
    const next_layout: Layout = .{
        .rows = 40,
        .cols = 100,
        .content_bottom = 36,
        .divider_top_row = 37,
        .input_row = 38,
        .divider_bottom_row = 39,
        .hint_row = 40,
    };
    var shell = TranscriptRuntime{
        .layout = launchTestLayout(),
        .owned_top_row = 1,
        .has_committed_frame = true,
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);
    shell.shadow_vt.?.cursor_row = 12;
    var requested = false;
    var layout_cols_at_request: u16 = 0;
    const terminal = ProbeOrderingTerminal{
        .layout = next_layout,
        .shell = &shell,
        .requested = &requested,
        .layout_cols_at_request = &layout_cols_at_request,
    };
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var resize_interlock = ResizeApprovalInterlock{};
    resize_interlock.noteResizeSignal();

    try collectResizeFacts(terminal, &shell, &metrics, &probe, &resize_interlock, 4, 0, true);
    const expected_row = shell.pending_resize_observation.?.expected_row.?;
    probe.cancel();
    completeResizeCursorProbe(&shell, .{ .row = @intCast(expected_row - 3), .col = 1 });
    try collectResizeFacts(terminal, &shell, &metrics, &probe, &resize_interlock, 4, 0, true);
    try std.testing.expect(shell.terminal_reset_pending);
    const resizes = metrics.debounced_resizes;

    // A frame the busy terminal cut keeps its start, as a large approval
    // screen does, and commits nothing, so the reset waits. The loop passes
    // that follow request no new reset, which would drop it again.
    const kept = "\x1b[?25l\x1b[1;1Hrow one";
    try shell.screen_paint_cut.appendSlice(alloc, kept);
    for (0..3) |_| {
        try collectResizeFacts(terminal, &shell, &metrics, &probe, &resize_interlock, 4, 0, true);
    }
    try std.testing.expectEqualStrings(kept, shell.screen_paint_cut.items);
    try std.testing.expectEqual(resizes, metrics.debounced_resizes);
    try std.testing.expectEqual(FrameCommit.reset, pendingFrameCommit(&shell, true));
    acknowledgeFrameCommit(&shell, .reset);
    try std.testing.expect(lifecycleIdle(&shell));
}

/// A settled resize from 120x24 to 100x40 whose one reset is queued, while
/// a frame the busy terminal cut keeps its start, as a large approval
/// screen does. The queued reset's deadline is older than the next signal.
const QueuedResetTest = struct {
    shell: TranscriptRuntime,
    metrics: Metrics = .{},
    probe: cursor_probe.Parser = .{},
    interlock: ResizeApprovalInterlock = .{},
    requested: bool = false,
    cols_at_request: u16 = 0,

    const kept = "\x1b[?25l\x1b[1;1Hrow one";
    const queued_layout: Layout = .{
        .rows = 40,
        .cols = 100,
        .content_bottom = 36,
        .divider_top_row = 37,
        .input_row = 38,
        .divider_bottom_row = 39,
        .hint_row = 40,
    };
    const other_layout: Layout = .{
        .rows = 38,
        .cols = 96,
        .content_bottom = 34,
        .divider_top_row = 35,
        .input_row = 36,
        .divider_bottom_row = 37,
        .hint_row = 38,
    };

    fn init(self: *QueuedResetTest, alloc: std.mem.Allocator) !void {
        diagnostics.resetForTest();
        self.* = .{ .shell = .{ .layout = launchTestLayout(), .owned_top_row = 1, .has_committed_frame = true } };
        try self.shell.enableShadowVt(alloc);
        self.shell.shadow_vt.?.cursor_row = 12;
        const terminal = ProbeOrderingTerminal{
            .layout = queued_layout,
            .shell = &self.shell,
            .requested = &self.requested,
            .layout_cols_at_request = &self.cols_at_request,
        };
        self.interlock.noteResizeSignal();
        try self.pass(terminal);
        const expected_row = self.shell.pending_resize_observation.?.expected_row.?;
        self.probe.cancel();
        completeResizeCursorProbe(&self.shell, .{ .row = @intCast(expected_row - 3), .col = 1 });
        try self.pass(terminal);
        try std.testing.expect(settledResetQueued(&self.shell));
        try std.testing.expectEqual(@as(?i32, 3), self.shell.resize_history_row_delta);
        try self.shell.screen_paint_cut.appendSlice(alloc, kept);
        self.shell.pending_resize_observation.?.apply_after_ms = 1;
        self.shell.render_requests.resize_apply_after_ms = 1;
    }

    /// Every terminal reset requested since `init` began.
    fn resetRequests() usize {
        var events: [diagnostics.render_ring_capacity]diagnostics.RenderEvent = undefined;
        var resets: usize = 0;
        for (events[0..diagnostics.snapshotRenderEvents(&events)]) |event| {
            if (event.kind == .reset) resets += 1;
        }
        return resets;
    }

    fn pass(self: *QueuedResetTest, terminal: anytype) !void {
        try collectResizeFacts(terminal, &self.shell, &self.metrics, &self.probe, &self.interlock, 4, 0, true);
        // No light frame is ever ready while the reset is queued.
        try std.testing.expect(pendingFrameCommit(&self.shell, true) != .light);
    }

    /// A resize signal, and the loop pass that reads it. The signal drops
    /// the kept start of the cut paint, whatever size it brings.
    fn signal(self: *QueuedResetTest, terminal: anytype) !void {
        self.interlock.noteResizeSignal();
        try self.pass(terminal);
        try std.testing.expectEqual(@as(usize, 0), self.shell.screen_paint_cut.items.len);
    }

    /// The paint starts again once the resize no longer blocks frames, as
    /// only then does a paint go out (`beginAttempt`), and the busy terminal
    /// cuts it again: the reset it waits behind must not drop this start.
    fn cutAgain(self: *QueuedResetTest, alloc: std.mem.Allocator) !void {
        try std.testing.expect(!self.shell.render_requests.blocksFrameCommit());
        try self.shell.screen_paint_cut.appendSlice(alloc, kept);
    }

    /// The reset queued first is still the only one requested: the start of
    /// the paint cut since the resize settled is whole, and one commit ends
    /// the resize.
    fn expectOneQueuedReset(self: *QueuedResetTest) !void {
        try std.testing.expectEqual(@as(usize, 1), resetRequests());
        try std.testing.expectEqualStrings(kept, self.shell.screen_paint_cut.items);
        try std.testing.expectEqual(FrameCommit.reset, pendingFrameCommit(&self.shell, true));
        acknowledgeFrameCommit(&self.shell, .reset);
        try std.testing.expect(lifecycleIdle(&self.shell));
    }
};

test "a duplicate same-size resize signal keeps the queued reset, and a later resize paints no light frame over it" {
    const alloc = std.testing.allocator;
    var t: QueuedResetTest = undefined;
    try t.init(alloc);
    defer t.shell.deinit(alloc);

    try t.signal(LiveResizeTerminal{ .layout = QueuedResetTest.queued_layout });
    try t.pass(LiveResizeTerminal{ .layout = QueuedResetTest.queued_layout });
    try std.testing.expect(settledResetQueued(&t.shell));

    try t.signal(LiveResizeTerminal{ .layout = QueuedResetTest.other_layout });
    try std.testing.expectEqual(QueuedResetTest.queued_layout, t.shell.layout);
    try t.pass(LiveResizeTerminal{ .layout = QueuedResetTest.other_layout });
    try std.testing.expectEqual(QueuedResetTest.other_layout, t.shell.layout);
    try t.cutAgain(alloc);
    try t.pass(LiveResizeTerminal{ .layout = QueuedResetTest.other_layout });
    try t.expectOneQueuedReset();
}

test "a terminal size that cannot be read while a reset is queued keeps that reset" {
    const alloc = std.testing.allocator;
    var t: QueuedResetTest = undefined;
    try t.init(alloc);
    defer t.shell.deinit(alloc);

    try t.signal(InvalidLayoutTerminal{});
    try std.testing.expect(settledResetQueued(&t.shell));

    try t.signal(LiveResizeTerminal{ .layout = QueuedResetTest.queued_layout });
    try std.testing.expect(!t.shell.terminal_dimensions_invalid);
    // The recovery settled the resize: nothing is left to read.
    try std.testing.expect(!t.shell.render_requests.resize_dirty);
    try t.cutAgain(alloc);
    try t.pass(LiveResizeTerminal{ .layout = QueuedResetTest.queued_layout });
    try t.expectOneQueuedReset();
}

test "a resize out and back while a reset is queued rebases it, with no stale history delta" {
    const alloc = std.testing.allocator;
    var t: QueuedResetTest = undefined;
    try t.init(alloc);
    defer t.shell.deinit(alloc);

    try t.signal(LiveResizeTerminal{ .layout = QueuedResetTest.other_layout });
    try std.testing.expectEqual(QueuedResetTest.queued_layout, t.shell.layout);
    try t.signal(LiveResizeTerminal{ .layout = QueuedResetTest.queued_layout });
    try t.pass(LiveResizeTerminal{ .layout = QueuedResetTest.queued_layout });
    try t.cutAgain(alloc);
    try t.pass(LiveResizeTerminal{ .layout = QueuedResetTest.queued_layout });

    try std.testing.expectEqual(QueuedResetTest.queued_layout, t.shell.layout);
    // The rows the first resize measured no longer describe the screen.
    try std.testing.expectEqual(@as(?i32, null), t.shell.resize_history_row_delta);
    try std.testing.expect(!t.shell.render_requests.resize_dirty);
    try t.expectOneQueuedReset();
}

test "a new size while a reset is queued moves that reset to it, and requests no second one" {
    const alloc = std.testing.allocator;
    var t: QueuedResetTest = undefined;
    try t.init(alloc);
    defer t.shell.deinit(alloc);

    try t.signal(LiveResizeTerminal{ .layout = QueuedResetTest.other_layout });
    try t.pass(LiveResizeTerminal{ .layout = QueuedResetTest.other_layout });
    try t.cutAgain(alloc);
    try t.pass(LiveResizeTerminal{ .layout = QueuedResetTest.other_layout });

    try std.testing.expectEqual(QueuedResetTest.other_layout, t.shell.layout);
    try std.testing.expect(t.shell.terminal_reset_pending);
    try std.testing.expect(!t.shell.render_requests.pending_settled_width_reflow);
    try t.expectOneQueuedReset();
}

test "a live resize that recovers from an unreadable size at the same size commits its one reset, and the lifecycle ends" {
    if (!supports_resize_signal) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var shell = TranscriptRuntime{ .layout = launchTestLayout(), .owned_top_row = 1, .has_committed_frame = true };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var interlock = ResizeApprovalInterlock{};
    const resized = QueuedResetTest.queued_layout;

    interlock.noteResizeSignal();
    try collectResizeFacts(LiveResizeTerminal{ .layout = resized }, &shell, &metrics, &probe, &interlock, 4, 0, true);
    try std.testing.expect(shell.render_requests.pending_settled_width_reflow);
    interlock.noteResizeSignal();
    try collectResizeFacts(InvalidLayoutTerminal{}, &shell, &metrics, &probe, &interlock, 4, 0, true);
    try std.testing.expect(shell.terminal_dimensions_invalid);
    interlock.noteResizeSignal();
    try collectResizeFacts(LiveResizeTerminal{ .layout = resized }, &shell, &metrics, &probe, &interlock, 4, 0, true);

    // The recovery settled the resize and queued its reset; its commit ends
    // the lifecycle, so an approval can be answered again.
    try std.testing.expect(settledResetQueued(&shell));
    try std.testing.expectEqual(FrameCommit.reset, pendingFrameCommit(&shell, true));
    acknowledgeFrameCommit(&shell, .reset);
    try std.testing.expect(lifecycleIdle(&shell));
}

test "every resize signal drops the kept start of a cut paint, even one that brings the size it was painted at back" {
    if (!supports_resize_signal) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var shell = TranscriptRuntime{ .layout = launchTestLayout(), .owned_top_row = 1, .has_committed_frame = true };
    defer shell.deinit(alloc);
    var interlock = ResizeApprovalInterlock{};
    const kept = QueuedResetTest.kept;

    // A signal at the size the paint was cut at: fx cannot tell it from a
    // bounce to another size and back that it reads once.
    try shell.screen_paint_cut.appendSlice(alloc, kept);
    interlock.noteResizeSignal();
    try std.testing.expect(admitResizeSignal(&shell, &interlock, 0, 0, "test"));
    try std.testing.expectEqual(@as(usize, 0), shell.screen_paint_cut.items.len);

    // Loop passes with no signal keep it.
    try shell.screen_paint_cut.appendSlice(alloc, kept);
    try std.testing.expect(!admitResizeSignal(&shell, &interlock, 0, 0, "test"));
    try std.testing.expectEqualStrings(kept, shell.screen_paint_cut.items);
}

test "a resize signal that finds fx's own size again still replays the screen with one reset" {
    if (!supports_resize_signal) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    var shell = TranscriptRuntime{ .layout = launchTestLayout(), .owned_top_row = 1, .has_committed_frame = true };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var interlock = ResizeApprovalInterlock{};
    const same_size = LiveResizeTerminal{ .layout = launchTestLayout() };

    // The terminal went to another size and back before fx read it, as a
    // hidden terminal tab can, and may have scrolled the screen there.
    interlock.noteResizeSignal();
    try collectResizeFacts(same_size, &shell, &metrics, &probe, &interlock, 4, 0, true);
    try collectResizeFacts(same_size, &shell, &metrics, &probe, &interlock, 4, 0, true);

    try std.testing.expectEqual(launchTestLayout(), shell.layout);
    try std.testing.expectEqual(@as(usize, 1), QueuedResetTest.resetRequests());
    try std.testing.expectEqual(FrameCommit.reset, pendingFrameCommit(&shell, true));
    acknowledgeFrameCommit(&shell, .reset);
    try std.testing.expect(lifecycleIdle(&shell));
}

test "a recovery from an unreadable size at fx's own size replays the screen with one reset" {
    if (!supports_resize_signal) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    var shell = TranscriptRuntime{ .layout = launchTestLayout(), .owned_top_row = 1, .has_committed_frame = true };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var interlock = ResizeApprovalInterlock{};

    interlock.noteResizeSignal();
    try collectResizeFacts(InvalidLayoutTerminal{}, &shell, &metrics, &probe, &interlock, 4, 0, true);
    try std.testing.expect(shell.terminal_dimensions_invalid);
    interlock.noteResizeSignal();
    try collectResizeFacts(LiveResizeTerminal{ .layout = launchTestLayout() }, &shell, &metrics, &probe, &interlock, 4, 0, true);

    try std.testing.expect(!shell.terminal_dimensions_invalid);
    try std.testing.expectEqual(@as(usize, 1), QueuedResetTest.resetRequests());
    try std.testing.expectEqual(FrameCommit.reset, pendingFrameCommit(&shell, true));
    acknowledgeFrameCommit(&shell, .reset);
    try std.testing.expect(lifecycleIdle(&shell));
}

/// A terminal that reports a window size, which becomes a layout as the real
/// size read makes it (`ui_terminal.queryLayout`).
const WindowSizeTerminal = struct {
    cols: u16,
    rows: u16,

    fn queryLayout(self: WindowSizeTerminal, footer_rows: u16) !Layout {
        return ui_terminal.layoutFromSize(self.rows, self.cols, footer_rows);
    }

    fn requestResizeCursorPosition(_: WindowSizeTerminal, _: cursor_probe.Protocol) !void {
        return error.TestResizeCursorPositionUnavailable;
    }
};

test "a size read on a host with no resize signal records each new size on the tape" {
    // Windows and wasm read the terminal's size each loop pass, and a new
    // size there reaches an FX_RECORD tape as well as fx's layout, so
    // `fx replay` draws the frames after it at the new size. As with a
    // resume, a size fx already has, or one it refuses, records nothing.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const tape_path = try std.Io.Dir.path.join(alloc, &.{ dir, "polled.fxtape" });
    defer alloc.free(tape_path);
    record_tape.shutdown();
    defer record_tape.shutdown();
    try record_tape.configure(alloc, tape_path, 120, 24, "vtest");

    var shell = TranscriptRuntime{ .layout = launchTestLayout(), .owned_top_row = 1, .has_committed_frame = true };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    const footer_rows: u16 = 4;
    try applyPolledLayout(WindowSizeTerminal{ .cols = 120, .rows = 24 }, &shell, &metrics, footer_rows);
    try applyPolledLayout(WindowSizeTerminal{ .cols = 100, .rows = 40 }, &shell, &metrics, footer_rows);
    try std.testing.expectEqual(try ui_terminal.layoutFromSize(40, 100, footer_rows), shell.layout);
    try applyPolledLayout(WindowSizeTerminal{ .cols = 4, .rows = std.math.maxInt(u16) }, &shell, &metrics, footer_rows);
    try std.testing.expect(shell.terminal_dimensions_invalid);
    try applyPolledLayout(WindowSizeTerminal{ .cols = 100, .rows = 40 }, &shell, &metrics, footer_rows);
    try std.testing.expect(!shell.terminal_dimensions_invalid);
    try applyPolledLayout(WindowSizeTerminal{ .cols = 90, .rows = 30 }, &shell, &metrics, footer_rows);
    record_tape.shutdown();

    var tape = try tmp.dir.openFile(io_mod.getIo(), "polled.fxtape", .{});
    defer tape.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &tape, 4096);
    defer alloc.free(bytes);
    var parser = try record_tape.Parser.init(bytes);
    for ([_][2]u16{ .{ 100, 40 }, .{ 90, 30 } }) |size| {
        errdefer std.debug.print("expected a resize to {d}x{d}\n", .{ size[0], size[1] });
        const frame = (try parser.next()) orelse return error.TestExpectedResizeFrame;
        try std.testing.expectEqual(record_tape.Kind.resize, frame.kind);
        try std.testing.expectEqual(@as(usize, 4), frame.payload.len);
        try std.testing.expectEqual(size[0], std.mem.readInt(u16, frame.payload[0..2], .little));
        try std.testing.expectEqual(size[1], std.mem.readInt(u16, frame.payload[2..4], .little));
    }
    try std.testing.expect((try parser.next()) == null);
}

// A terminal can grow past the cells fx's grids hold
// (`contracts.max_render_cells`). The next frame builds a grid at fx's layout
// (`terminal_diff.cloneAuthoritativeShadow`), so a layout past the cap would end
// fx with `error.InvalidGridSize`, and a resize must never end fx (RULES S6).
test "a live resize past the render cell cap keeps a layout the frame grids can hold" {
    if (!supports_resize_signal) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const contracts = @import("../core/terminal/contracts.zig");
    const vt_emulator = @import("../core/terminal/engine.zig");
    var shell = TranscriptRuntime{ .layout = launchTestLayout(), .owned_top_row = 1, .has_committed_frame = true };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var interlock = ResizeApprovalInterlock{};

    // 65,535 x 5 is 327,675 cells, past the 262,144 the grids hold.
    const oversized = WindowSizeTerminal{ .cols = std.math.maxInt(u16), .rows = 5 };
    try std.testing.expect(@as(usize, oversized.cols) * oversized.rows > contracts.max_render_cells);
    interlock.noteResizeSignal();
    try collectResizeFacts(oversized, &shell, &metrics, &probe, &interlock, 4, 0, true);

    // The grid the next frame builds at fx's layout, as the shadow's resize
    // in `cloneAuthoritativeShadow` does.
    var grid = try vt_emulator.Grid.init(alloc, shell.layout.cols, shell.layout.rows);
    grid.deinit();
    try std.testing.expect(@as(usize, shell.layout.cols) * shell.layout.rows <= contracts.max_render_cells);
}

// 4 x 65,535 is 262,140 cells, inside the cap, but a frame at 65,535
// rows panics with an integer overflow. After a live resize in the main view,
// the frame's row loop overflows (`frame_surface.FrameSurface.initFromShadow`,
// `while (row <= surface.rows) : (row += 1)`); with Ctrl+O open, and at launch,
// the frame's layout overflows first (`frame_layout.rectFromTopHeight`,
// `top + height_rows - 1`).
test "a live resize to 65,535 rows keeps a layout the frame's row loops can count past" {
    if (!supports_resize_signal) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var shell = TranscriptRuntime{ .layout = launchTestLayout(), .owned_top_row = 1, .has_committed_frame = true };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var interlock = ResizeApprovalInterlock{};

    interlock.noteResizeSignal();
    try collectResizeFacts(WindowSizeTerminal{ .cols = 4, .rows = std.math.maxInt(u16) }, &shell, &metrics, &probe, &interlock, 4, 0, true);

    try std.testing.expect(shell.layout.rows < std.math.maxInt(u16));
}

test "a live resize past the render cell cap holds frames at the last layout, and a size that fits paints again" {
    if (!supports_resize_signal) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    var shell = TranscriptRuntime{ .layout = launchTestLayout(), .owned_top_row = 1, .has_committed_frame = true };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var interlock = ResizeApprovalInterlock{};

    interlock.noteResizeSignal();
    try collectResizeFacts(WindowSizeTerminal{ .cols = std.math.maxInt(u16), .rows = 5 }, &shell, &metrics, &probe, &interlock, 4, 0, true);
    // As for a terminal too short: no frame until a size fits.
    try std.testing.expect(shell.terminal_dimensions_invalid);
    try std.testing.expectEqual(launchTestLayout(), shell.layout);

    const fits = WindowSizeTerminal{ .cols = 120, .rows = 30 };
    interlock.noteResizeSignal();
    try collectResizeFacts(fits, &shell, &metrics, &probe, &interlock, 4, 0, true);
    try std.testing.expect(!shell.terminal_dimensions_invalid);
    try std.testing.expectEqual(try fits.queryLayout(4), shell.layout);
    try std.testing.expectEqual(FrameCommit.light, pendingFrameCommit(&shell, true));
    acknowledgeFrameCommit(&shell, .light);

    // The settle queues the one reset that repaints the screen at the new size.
    try collectResizeFacts(fits, &shell, &metrics, &probe, &interlock, 4, 0, true);
    try std.testing.expectEqual(@as(usize, 1), QueuedResetTest.resetRequests());
    try std.testing.expectEqual(FrameCommit.reset, pendingFrameCommit(&shell, true));
    acknowledgeFrameCommit(&shell, .reset);
    try std.testing.expect(lifecycleIdle(&shell));
}

/// A live resize whose light frame is applied, so the settle still reads the
/// size, and an approval paint a busy terminal cut at the new size, as a
/// large approval screen is.
const SettleReadTest = struct {
    shell: TranscriptRuntime,
    tmp: std.testing.TmpDir,
    file: std.Io.File,
    tty: transcript_io.TestTty,
    metrics: Metrics,
    probe: cursor_probe.Parser,
    interlock: ResizeApprovalInterlock,
    paint: []u8,

    fn init(self: *SettleReadTest, alloc: std.mem.Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.file = try self.tmp.dir.createFile(std.testing.io, "settle-read.log", .{ .read = true });
        self.tty = .{ .file = self.file };
        self.shell = .{ .layout = launchTestLayout(), .owned_top_row = 1, .has_committed_frame = true, .stdout_file = self.file };
        self.shell.test_tty = &self.tty;
        self.metrics = .{};
        self.probe = .{};
        self.interlock = .{};
        self.paint = try settleReadPaint(alloc);

        self.interlock.noteResizeSignal();
        try self.pass(LiveResizeTerminal{ .layout = QueuedResetTest.queued_layout });
        try std.testing.expect(self.shell.render_requests.pending_settled_width_reflow);
        try std.testing.expect(!self.shell.render_requests.blocksFrameCommit());
        self.tty.budget = 1000;
        try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.cut, try self.shell.writeScreenFrame(alloc, &self.metrics, self.paint));
        try std.testing.expect(self.shell.screen_paint_cut.items.len > 0);
    }

    fn deinit(self: *SettleReadTest, alloc: std.mem.Allocator) void {
        alloc.free(self.paint);
        self.shell.deinit(alloc);
        self.file.close(io_mod.getIo());
        self.tmp.cleanup();
    }

    /// A loop pass with no resize signal.
    fn pass(self: *SettleReadTest, terminal: anytype) !void {
        try collectResizeFacts(terminal, &self.shell, &self.metrics, &self.probe, &self.interlock, 4, 0, true);
    }

    /// The terminal reads again: fx writes the paint whole, from its first
    /// byte, never only the rows after the ones it cut at the old size.
    fn expectPaintWhole(self: *SettleReadTest, alloc: std.mem.Allocator) !void {
        const before: usize = @intCast(try self.file.length(std.testing.io));
        self.tty.budget = std.math.maxInt(usize);
        try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.complete, try self.shell.writeScreenFrame(alloc, &self.metrics, self.paint));
        const after: usize = @intCast(try self.file.length(std.testing.io));
        const wire = try alloc.alloc(u8, after - before);
        defer alloc.free(wire);
        _ = try self.file.readPositionalAll(std.testing.io, wire, before);
        try std.testing.expect(std.mem.endsWith(u8, wire, self.paint));
    }
};

fn settleReadPaint(alloc: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("\x1b[?25l\x1b[H\x1b[2J");
    for (1..41) |row| {
        // Each row ends with the style reset, as `approval_screen.paint`
        // writes it, so the next row is a place a cut paint can go on from.
        try out.writer.print("\x1b[{d};1H\x1b[0m\x1b[K row {d} ", .{ row, row });
        try out.writer.splatByteAll('x', 90);
        try out.writer.writeAll("\x1b[0m");
    }
    return out.toOwnedSlice();
}

test "a new size the settle reads with no resize signal drops the kept start of a cut paint" {
    if (!supports_resize_signal) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var t: SettleReadTest = undefined;
    try t.init(alloc);
    defer t.deinit(alloc);

    // The terminal changed size, and no signal said so: the settle's read is
    // the first fx learns of it (`tests/tla/resize_runtime/ResizeLifecycle.tla`
    // CutValid, `current-drift`).
    try t.pass(LiveResizeTerminal{ .layout = QueuedResetTest.other_layout });
    try std.testing.expectEqual(QueuedResetTest.other_layout, t.shell.layout);
    try std.testing.expectEqual(@as(usize, 0), t.shell.screen_paint_cut.items.len);
    try t.expectPaintWhole(alloc);
}

test "a size the settle cannot read with no resize signal drops the kept start of a cut paint" {
    if (!supports_resize_signal) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var t: SettleReadTest = undefined;
    try t.init(alloc);
    defer t.deinit(alloc);

    try t.pass(InvalidLayoutTerminal{});
    try std.testing.expect(t.shell.terminal_dimensions_invalid);
    try std.testing.expectEqual(@as(usize, 0), t.shell.screen_paint_cut.items.len);
    try t.expectPaintWhole(alloc);
}

test "new signal rebases a queued reset without committing an intermediate light frame" {
    const alloc = std.testing.allocator;
    const old_layout = launchTestLayout();
    const next_layout: Layout = .{
        .rows = 40,
        .cols = 100,
        .content_bottom = 36,
        .divider_top_row = 37,
        .input_row = 38,
        .divider_bottom_row = 39,
        .hint_row = 40,
    };
    var shell = TranscriptRuntime{
        .layout = old_layout,
        .owned_top_row = 1,
        .has_committed_frame = true,
        .terminal_reset_pending = true,
        .resize_history_row_delta = 7,
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);
    shell.shadow_vt.?.cursor_row = 12;
    // The settle that queued this reset handed it the owed reflow.
    shell.render_requests.resize_apply_after_ms = 1;
    shell.pending_resize_observation = .{
        .layout = old_layout,
        .apply_after_ms = 1,
        .expected_row = 20,
        .result = .{ .measured = 7 },
        .phase = .reset_queued,
    };
    var requested = false;
    var layout_cols_at_request: u16 = 0;
    const terminal = ProbeOrderingTerminal{
        .layout = next_layout,
        .shell = &shell,
        .requested = &requested,
        .layout_cols_at_request = &layout_cols_at_request,
    };
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var resize_interlock = ResizeApprovalInterlock{};
    resize_interlock.noteResizeSignal();

    try collectResizeFacts(
        terminal,
        &shell,
        &metrics,
        &probe,
        &resize_interlock,
        4,
        0,
        true,
    );

    try std.testing.expect(requested);
    try std.testing.expectEqual(old_layout, shell.layout);
    try std.testing.expectEqual(@as(?i32, 7), shell.resize_history_row_delta);
    try std.testing.expectEqual(@as(usize, 0), metrics.debounced_resizes);
    try std.testing.expect(shell.render_requests.blocksFrameCommit());
    try std.testing.expectEqual(next_layout, shell.pending_resize_observation.?.layout);
    try std.testing.expectEqual(
        ResizeObservationPhase.reset_queued,
        shell.pending_resize_observation.?.phase,
    );

    const expected_row = shell.pending_resize_observation.?.expected_row.?;
    try std.testing.expect(expected_row > 3);
    probe.cancel();
    completeResizeCursorProbe(
        &shell,
        .{ .row = @intCast(expected_row - 3), .col = 1 },
    );
    try collectResizeFacts(
        terminal,
        &shell,
        &metrics,
        &probe,
        &resize_interlock,
        4,
        0,
        true,
    );

    try std.testing.expectEqual(next_layout, shell.layout);
    try std.testing.expectEqual(@as(?i32, 3), shell.resize_history_row_delta);
    try std.testing.expectEqual(@as(usize, 1), metrics.debounced_resizes);
    try std.testing.expect(shell.terminal_reset_pending);
    try std.testing.expect(!shell.render_requests.blocksFrameCommit());
    // The queued reset carries the settled reflow now.
    try std.testing.expect(!shell.render_requests.pending_settled_width_reflow);
}

test "matching resize cursor probe retains pre-paint delta after live apply" {
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    shell.layout = .{
        .rows = 24,
        .cols = 120,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    };
    const next_layout: Layout = .{
        .rows = 20,
        .cols = 80,
        .content_bottom = 16,
        .divider_top_row = 17,
        .input_row = 18,
        .divider_bottom_row = 19,
        .hint_row = 20,
    };
    shell.layout = next_layout;
    shell.render_requests.resize_apply_after_ms = 100;
    shell.render_requests.completeResizeGeometry(true);
    shell.pending_resize_observation = .{
        .layout = next_layout,
        .apply_after_ms = 100,
        .expected_row = 13,
        .result = .awaiting,
        .phase = .live,
    };

    completeResizeCursorProbe(&shell, .{ .row = 10, .col = 1 });

    try std.testing.expectEqual(next_layout, shell.layout);
    try std.testing.expect(!shell.render_requests.blocksFrameCommit());
    try std.testing.expectEqual(
        @as(i32, 3),
        shell.pending_resize_observation.?.result.measured,
    );
    try std.testing.expectEqual(@as(?i32, 3), shell.resize_history_row_delta);
    try std.testing.expect(shell.render_requests.pending_settled_width_reflow);
}

test "paste pauses an active resize cursor probe with its layout pending" {
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    shell.layout = .{
        .rows = 24,
        .cols = 120,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    };
    const next_layout: Layout = .{
        .rows = 20,
        .cols = 80,
        .content_bottom = 16,
        .divider_top_row = 17,
        .input_row = 18,
        .divider_bottom_row = 19,
        .hint_row = 20,
    };
    shell.render_requests.observeResizeSignal(100, 0);
    shell.pending_resize_observation = .{
        .layout = next_layout,
        .apply_after_ms = 100,
        .expected_row = 13,
        .result = .awaiting,
        .phase = .live,
    };

    var probe = cursor_probe.Parser{};
    try probe.begin(.ansi_tagged, 200);
    suspendResizeCursorProbeForPaste(&probe);

    try std.testing.expectEqual(@as(u16, 120), shell.layout.cols);
    try std.testing.expect(shell.render_requests.blocksFrameCommit());
    try std.testing.expectEqual(next_layout, shell.pending_resize_observation.?.layout);
    try std.testing.expect(probe.interceptsInput());
}

test "stale resize cursor probe does not apply an obsolete layout" {
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    const original_layout: Layout = .{
        .rows = 24,
        .cols = 120,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    };
    shell.layout = original_layout;
    shell.render_requests.observeResizeSignal(100, 0);
    shell.pending_resize_observation = .{
        .layout = .{
            .rows = 20,
            .cols = 80,
            .content_bottom = 16,
            .divider_top_row = 17,
            .input_row = 18,
            .divider_bottom_row = 19,
            .hint_row = 20,
        },
        .apply_after_ms = 100,
        .expected_row = 13,
        .result = .awaiting,
        .phase = .live,
    };
    shell.render_requests.observeResizeSignal(150, 0);

    completeResizeCursorProbe(&shell, .{ .row = 10, .col = 1 });

    try std.testing.expectEqual(original_layout, shell.layout);
    try std.testing.expect(shell.render_requests.blocksFrameCommit());
    try std.testing.expectEqual(
        ResizeObservationResult.unavailable,
        shell.pending_resize_observation.?.result,
    );
}

test "measured cursor displacement reports rows entering and leaving history" {
    try std.testing.expectEqual(@as(i32, 8), measuredCursorRowDelta(28, 20));
    try std.testing.expectEqual(@as(i32, -8), measuredCursorRowDelta(20, 28));
}

test "request owner triggers deferred resize after debounce" {
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    shell.render_requests.observeResizeSignal(100, 80);

    try std.testing.expect(shell.render_requests.blocksFrameCommit());
    try std.testing.expect(!shell.render_requests.shouldApplyDeferredResize(179));
    try std.testing.expect(shell.render_requests.shouldApplyDeferredResize(180));
    shell.render_requests.completeResizeGeometry(false);
    try std.testing.expect(!shell.render_requests.blocksFrameCommit());
}

test "signal resize mode stays light during live resize" {
    const old_layout: Layout = .{
        .rows = 24,
        .cols = 120,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    };
    const new_layout: Layout = .{
        .rows = 24,
        .cols = 100,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    };

    try std.testing.expectEqual(RedrawMode.resize_light, resizeModeForSignalPass(old_layout, new_layout, false, false).?);
}

test "signal resize mode replays on settled width repair" {
    const old_layout: Layout = .{
        .rows = 24,
        .cols = 120,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    };
    const settled_layout: Layout = .{
        .rows = 24,
        .cols = 120,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    };

    try std.testing.expectEqual(RedrawMode.replay_viewport, resizeModeForSignalPass(old_layout, settled_layout, true, true).?);
}

test "invalid resize query after committed frame records state without painting" {
    var shell = TranscriptRuntime{
        .layout = launchTestLayout(),
        .owned_top_row = 5,
        .has_committed_frame = true,
    };
    defer shell.deinit(std.testing.allocator);
    shell.footer_viewport.has_frame = true;

    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var resize_interlock = ResizeApprovalInterlock{};
    resize_interlock.noteResizeSignal();
    try collectResizeFacts(
        InvalidLayoutTerminal{},
        &shell,
        &metrics,
        &probe,
        &resize_interlock,
        4,
        80,
        true,
    );

    try std.testing.expect(shell.terminal_dimensions_invalid);
    try std.testing.expect(shell.footer_viewport.externally_invalidated);
    try std.testing.expect(shell.render_requests.hasReason(.resize));
}

test "TerminalTooLarge after committed frame records resize invalidation and recovers same layout" {
    var shell = TranscriptRuntime{
        .layout = launchTestLayout(),
        .owned_top_row = 5,
        .has_committed_frame = true,
    };
    defer shell.deinit(std.testing.allocator);
    shell.footer_viewport.has_frame = true;

    try handleInvalidResize(&shell, error.TerminalTooLarge);

    try std.testing.expect(shell.terminal_dimensions_invalid);
    try std.testing.expect(shell.has_committed_frame);
    try std.testing.expect(shell.footer_viewport.externally_invalidated);
    const pending = shell.render_requests.pendingInvalidations();
    try std.testing.expectEqual(@as(u8, 1), pending.len);
    try std.testing.expectEqual(paint_plan.FrameInvalidationReason.resize, pending.ranges()[0].reason);
    try std.testing.expectEqual(@as(u16, 5), pending.ranges()[0].top);
    try std.testing.expectEqual(@as(u16, 24), pending.ranges()[0].bottom);

    const recovered_layout = launchTestLayout();
    var metrics = Metrics{};
    try applyResizeWithLayout(
        &shell,
        &metrics,
        recovered_layout,
        true,
    );

    try std.testing.expect(!shell.terminal_dimensions_invalid);
    try std.testing.expect(shell.has_committed_frame);
    try std.testing.expectEqual(@as(u16, 120), shell.layout.cols);
    try std.testing.expect(shell.render_requests.hasReason(.footer));
    try std.testing.expect(!shell.terminal_reset_pending);
}

test "invalid resize before committed frame preserves startup error path" {
    var shell = TranscriptRuntime{
        .layout = launchTestLayout(),
        .owned_top_row = 5,
    };
    defer shell.deinit(std.testing.allocator);

    try std.testing.expectError(error.UnableToReadTerminalSize, handleInvalidResize(&shell, error.UnableToReadTerminalSize));
    try std.testing.expect(!shell.terminal_dimensions_invalid);
    try std.testing.expect(shell.render_requests.pendingInvalidations().isEmpty());
}

const CountingResizeTerminal = struct {
    layout: Layout,
    requests: *usize,

    fn queryLayout(self: CountingResizeTerminal, _: u16) !Layout {
        return self.layout;
    }

    fn requestResizeCursorPosition(self: CountingResizeTerminal, _: cursor_probe.Protocol) !void {
        self.requests.* += 1;
    }
};

fn makeResizeTestLayout(cols: u16, rows: u16) Layout {
    return .{
        .rows = rows,
        .cols = cols,
        .content_bottom = rows - 4,
        .divider_top_row = rows - 3,
        .input_row = rows - 2,
        .divider_bottom_row = rows - 1,
        .hint_row = rows,
    };
}

test "resize with cursor probe disallowed or busy applies unavailable geometry with zero probes" {
    const alloc = std.testing.allocator;
    var shell = TranscriptRuntime{
        .layout = launchTestLayout(),
        .owned_top_row = 1,
        .has_committed_frame = true,
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var interlock = ResizeApprovalInterlock{};
    var requests: usize = 0;

    // 1. Live resize while cursor_probe_allowed == false (e.g. API-key entry open).
    const second = makeResizeTestLayout(100, 30);
    interlock.noteResizeSignal();
    try collectResizeFacts(CountingResizeTerminal{ .layout = second, .requests = &requests }, &shell, &metrics, &probe, &interlock, 4, 0, false);
    try std.testing.expectEqual(@as(usize, 0), requests);
    try std.testing.expectEqual(second, shell.layout);
    try std.testing.expect(!shell.render_requests.resize_dirty);
    try std.testing.expectEqual(ResizeObservationResult.unavailable, shell.pending_resize_observation.?.result);
    try std.testing.expect(!probe.interceptsInput());

    // 2. Settle-time size change while cursor_probe_allowed == false.
    const third = makeResizeTestLayout(90, 28);
    try collectResizeFacts(CountingResizeTerminal{ .layout = third, .requests = &requests }, &shell, &metrics, &probe, &interlock, 4, 0, false);
    try std.testing.expectEqual(@as(usize, 0), requests);
    try std.testing.expectEqual(third, shell.layout);
    try std.testing.expect(!shell.render_requests.resize_dirty);
    try std.testing.expectEqual(ResizeObservationResult.unavailable, shell.pending_resize_observation.?.result);

    // 3. Live resize while shared parser cannot begin (.discarding_late):
    // when cursor_probe_allowed == true, wait for the bounded late window (so
    // stopped-terminal resize probes still emit cursor_measure_* once idle);
    // when cursor_probe_allowed == false, apply immediately with zero probes.
    const now = io_mod.milliTimestamp();
    try probe.begin(.private, io_mod.addMillis(now, 100));
    _ = probe.expire(now);
    try std.testing.expect(!probe.canBegin());
    const fourth = makeResizeTestLayout(110, 32);
    interlock.noteResizeSignal();
    try collectResizeFacts(CountingResizeTerminal{ .layout = fourth, .requests = &requests }, &shell, &metrics, &probe, &interlock, 4, 0, true);
    try std.testing.expectEqual(@as(usize, 0), requests);
    try std.testing.expect(shell.render_requests.resize_dirty);
    try collectResizeFacts(CountingResizeTerminal{ .layout = fourth, .requests = &requests }, &shell, &metrics, &probe, &interlock, 4, 0, false);
    try std.testing.expectEqual(@as(usize, 0), requests);
    try std.testing.expectEqual(fourth, shell.layout);
    try std.testing.expect(!shell.render_requests.resize_dirty);
    try std.testing.expectEqual(ResizeObservationResult.unavailable, shell.pending_resize_observation.?.result);
}

test "resize awaiting observation stays paused for paste and heals on idle or discarding late probe" {
    const alloc = std.testing.allocator;
    const next_layout = makeResizeTestLayout(100, 30);
    var shell = TranscriptRuntime{
        .layout = next_layout,
        .owned_top_row = 1,
        .has_committed_frame = true,
    };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var interlock = ResizeApprovalInterlock{};
    var requests: usize = 0;
    const terminal = CountingResizeTerminal{ .layout = next_layout, .requests = &requests };
    const now = io_mod.milliTimestamp();
    const future = io_mod.addMillis(now, 10_000);
    shell.render_requests.resize_apply_after_ms = future;
    shell.pending_resize_observation = .{
        .layout = next_layout,
        .apply_after_ms = future,
        .expected_row = 13,
        .result = .awaiting,
        .phase = .live,
    };

    // Paused for bracketed paste: must stay .awaiting.
    try probe.begin(.private, future);
    suspendResizeCursorProbeForPaste(&probe);
    try collectResizeFacts(terminal, &shell, &metrics, &probe, &interlock, 4, 80, false);
    try std.testing.expect(resizeObservationAwaiting(shell.pending_resize_observation));

    // Raw cancel leaves probe .idle: collectResizeFacts heals .awaiting -> .unavailable.
    probe.cancel();
    try collectResizeFacts(terminal, &shell, &metrics, &probe, &interlock, 4, 80, true);
    try std.testing.expect(!resizeObservationAwaiting(shell.pending_resize_observation));
    try std.testing.expectEqual(ResizeObservationResult.unavailable, shell.pending_resize_observation.?.result);

    // Probe in .discarding_late (not waiting): collectResizeFacts also heals .awaiting -> .unavailable.
    shell.pending_resize_observation.?.result = .awaiting;
    try probe.begin(.private, future);
    _ = probe.expire(now);
    probe.deadline_ms = future;
    try collectResizeFacts(terminal, &shell, &metrics, &probe, &interlock, 4, 80, true);
    try std.testing.expect(!resizeObservationAwaiting(shell.pending_resize_observation));
    try std.testing.expectEqual(ResizeObservationResult.unavailable, shell.pending_resize_observation.?.result);
    try std.testing.expectEqual(@as(usize, 0), requests);
}

const resize_probe_lifecycle_input_bytes = 256;

fn fuzzResizeProbeLifecycle(_: void, smith: *std.testing.Smith) !void {
    if (comptime !supports_resize_signal) return;
    var input: [resize_probe_lifecycle_input_bytes]u8 = undefined;
    const len: usize = smith.slice(&input);
    const alloc = std.testing.allocator;
    const sizes = [_][2]u16{
        .{ 120, 24 },
        .{ 100, 30 },
        .{ 90, 28 },
        .{ 80, 20 },
        .{ 110, 32 },
        .{ 60, 16 },
    };
    var shell = TranscriptRuntime{
        .layout = makeResizeTestLayout(sizes[0][0], sizes[0][1]),
        .owned_top_row = 1,
        .has_committed_frame = true,
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);
    var metrics = Metrics{};
    var probe = cursor_probe.Parser{};
    var interlock = ResizeApprovalInterlock{};
    var requests: usize = 0;
    var terminal = CountingResizeTerminal{ .layout = shell.layout, .requests = &requests };
    var api_key_open = false;
    var paste_active = false;
    var size_idx: usize = 0;

    for (input[0..len]) |b| {
        const now = io_mod.milliTimestamp();
        switch (b & 7) {
            0 => {
                size_idx = (size_idx + 1 + ((b >> 3) % (sizes.len - 1))) % sizes.len;
                terminal.layout = makeResizeTestLayout(sizes[size_idx][0], sizes[size_idx][1]);
                interlock.noteResizeSignal();
            },
            1 => {
                api_key_open = !api_key_open;
                if (api_key_open) probe.cancel();
            },
            2 => {
                paste_active = !paste_active;
                if (paste_active) {
                    suspendResizeCursorProbeForPaste(&probe);
                } else {
                    resumeResizeCursorProbeAfterPaste(&probe, now);
                }
            },
            3 => {
                if (probe.canBegin()) {
                    try probe.begin(.ansi_tagged, io_mod.addMillis(now, 400));
                } else {
                    probe.cancel();
                }
            },
            4 => {
                if ((b & 8) != 0) {
                    _ = probe.expire(now);
                } else {
                    _ = probe.poll(io_mod.addMillis(now, 10_000));
                }
            },
            5 => {
                if (probe.mode == .waiting) {
                    completeResizeCursorProbe(&shell, .{ .row = 2, .col = 1 });
                    probe.cancel();
                }
            },
            6 => {
                const commit = pendingFrameCommit(&shell, shell.render_requests.hasReason(.resize));
                if (commit == .reset) shell.terminal_reset_pending = false;
                acknowledgeFrameCommit(&shell, commit);
            },
            7 => {
                const allowed = !paste_active and !api_key_open;
                const can_begin_before = probe.canBegin();
                const req_before = requests;
                try collectResizeFacts(terminal, &shell, &metrics, &probe, &interlock, 4, 0, allowed);
                if (!allowed or !can_begin_before) {
                    try std.testing.expectEqual(req_before, requests);
                }
                const waiting = probe.mode == .waiting or probe.mode == .waiting_for_paste_end;
                if (!waiting) {
                    try std.testing.expect(!resizeObservationAwaiting(shell.pending_resize_observation));
                }
                if (!resizeObservationAwaiting(shell.pending_resize_observation) and !settledResetQueued(&shell) and !(allowed and !probe.canBegin())) {
                    try std.testing.expect(!shell.render_requests.resize_dirty);
                }
            },
            else => unreachable,
        }
    }
    // Final drain: close paste, expire waiting/late probes, commit reset, and confirm no stuck latch.
    if (paste_active) {
        paste_active = false;
        resumeResizeCursorProbeAfterPaste(&probe, io_mod.milliTimestamp());
    }
    if (!probe.canBegin()) probe.cancel();
    for (0..4) |_| {
        try collectResizeFacts(terminal, &shell, &metrics, &probe, &interlock, 4, 0, !api_key_open);
        const commit = pendingFrameCommit(&shell, shell.render_requests.hasReason(.resize));
        if (commit == .reset) shell.terminal_reset_pending = false;
        acknowledgeFrameCommit(&shell, commit);
        if (probe.mode == .waiting) probe.cancel();
    }
    try std.testing.expect(!resizeObservationAwaiting(shell.pending_resize_observation));
    try std.testing.expect(!shell.render_requests.resize_dirty);
}

test "resize probe lifecycle never orphans awaiting observation or stalls resize_dirty on fuzzed steps" {
    try std.testing.fuzz({}, fuzzResizeProbeLifecycle, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            // Open API key, resize, collect facts (must not stall resize_dirty or emit probes).
            "\x01\x00\x07",
            // Resize, collect facts (arms probe), cancel probe (open API key), collect facts (must heal .awaiting).
            "\x00\x07\x01\x07",
            // External probe begins, expires to .discarding_late, resize, collect facts, toggle paste.
            "\x03\x0c\x00\x07\x02\x00\x07\x02\x07",
        }) ++ @import("fuzz_corpus").resize_probe_lifecycle.*),
    });
}

test "every saved input of the resize_probe_lifecycle fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").resize_probe_lifecycle, resize_probe_lifecycle_input_bytes);
}
