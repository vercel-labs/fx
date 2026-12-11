const std = @import("std");
const assistant_presentation = @import("../core/agent/assistant_presentation.zig");
const diff_mod = @import("../core/output/diff.zig");
const types = @import("../core/shared/types.zig");
const io_mod = @import("../core/shared/io.zig");
const render_engine = @import("render_engine.zig");
const render_request = @import("render_request.zig");
const shared_theme = @import("../core/shared/theme.zig");
const themes = @import("../core/themes/themes.zig");
const shell_runtime = @import("shell_runtime.zig");
const test_pty = @import("../core/shared/test_pty.zig");
const shimmer_runtime = @import("transcript/shimmer_runtime.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const transcript_painter = @import("transcript/painter.zig");
const transcript_runtime = @import("transcript/runtime.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tooling_presentation = @import("../core/tooling/tool_presentation.zig");
const ui_render = @import("render.zig");
const ui_terminal = @import("terminal/terminal.zig");
const terminal_hangup = @import("../core/shared/terminal_hangup.zig");
const signal_disposition = @import("../core/shared/signal_disposition.zig");
const job_stop = @import("../core/shared/job_stop.zig");
const activity_status = @import("../core/output/activity_status.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

const restore_terminal_sequence = "\x1b[0m\x1b]8;;\x1b\\\x1b[?25h\x1b[?7h\n";
const prepare_terminal_sequence = "\x1b[0m\x1b]8;;\x1b\\\x1b[?7l";
/// The transient row under the answer: hidden, or the turn's word while its
/// model works or thinks, as the TUI says it (R1.4).
const ActivityRow = enum { hidden, working, thinking };
/// Autowrap is on only while an outside prompt prints; see `beginOutsidePrompt`.
const outside_prompt_terminal_sequence = "\x1b[?7h";

/// What fx ask gives the terminal back when a signal ends or stops it, as
/// its normal end does: read in signal context, so atomic. The presentation
/// publishes it after each write, from what the shadow says the terminal
/// holds, and widens it to the theme's colors while a frame goes out
/// (`tests/tla/theme/TerminalColors.tla` GivesBack).
const giveback = struct {
    var prepared = std.atomic.Value(bool).init(false);
    var colors = std.atomic.Value(u8).init(0);
    /// A SIGCONT ended a suspend; the next push starts a new live area.
    var resumed = std.atomic.Value(bool).init(false);
    /// While `suspendHandler` is installed: the action it replaced, and the
    /// forecast for the stop it raises. The forecast is read at the install,
    /// before any raise; the handler cannot trace, so `restartAfterResume`
    /// traces it after the resume. Install and uninstall set and clear it
    /// whole.
    const SuspendInstall = struct {
        old_action: std.posix.Sigaction,
        stop_forecast: ?job_stop.StopDiscard,
    };
    var suspend_install: ?SuspendInstall = null;

    const foreground_bit: u8 = 1;
    const background_bit: u8 = 2;
    const handles_suspend = shell_runtime.supports_resize_signal;
    fn actionOf(handler: ?std.posix.Sigaction.handler_fn) std.posix.Sigaction {
        return .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
    }

    fn bits(foreground: bool, background: bool) u8 {
        return (if (foreground) foreground_bit else 0) | (if (background) background_bit else 0);
    }

    fn sequence(held: u8) []const u8 {
        return switch (@as(u2, @truncate(held))) {
            inline else => |b| comptime ui_terminal.themeColorsResetSequence(b & foreground_bit != 0, b & background_bit != 0) ++ restore_terminal_sequence,
        };
    }

    fn installSuspend() void {
        if (comptime !handles_suspend) return;
        if (suspend_install != null) return;
        // A parent that starts fx with SIGTSTP ignored, as `trap '' TSTP`
        // does, expects fx not to stop.
        const action = actionOf(suspendHandler);
        const old_action = signal_disposition.installUnlessIgnored(std.posix.SIG.TSTP, &action) orelse return;
        suspend_install = .{ .old_action = old_action, .stop_forecast = job_stop.forecastAtDefaultStop() };
    }

    fn uninstallSuspend() void {
        if (comptime !handles_suspend) return;
        const install = suspend_install orelse return;
        std.posix.sigaction(std.posix.SIG.TSTP, &install.old_action, null);
        suspend_install = null;
    }

    /// The forecast for the stop the installed handler raises; null when it
    /// is not installed.
    fn stopForecast() ?job_stop.StopDiscard {
        const install = suspend_install orelse return null;
        return install.stop_forecast;
    }

    /// Gives the terminal back, stops fx as SIGTSTP does, and after SIGCONT
    /// takes the next suspend again. Async-signal-safe: atomics, write(2),
    /// sigaction(2), sigprocmask(2), and raise(3).
    fn suspendHandler(_: std.posix.SIG) callconv(.c) void {
        giveBackTerminal();
        const default_action = actionOf(std.posix.SIG.DFL);
        std.posix.sigaction(std.posix.SIG.TSTP, &default_action, null);
        var unblock = std.posix.sigemptyset();
        std.posix.sigaddset(&unblock, std.posix.SIG.TSTP);
        std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unblock, null);
        _ = std.c.raise(std.posix.SIG.TSTP);
        const action = actionOf(suspendHandler);
        std.posix.sigaction(std.posix.SIG.TSTP, &action, null);
        resumed.store(true, .release);
    }
};

/// Gives the terminal back what fx ask's presentation set: its text color
/// and background, autowrap, and the cursor. A close signal's last step and
/// the suspend call it. Async-signal-safe: atomic loads and one write(2).
pub fn giveBackTerminal() void {
    if (!giveback.prepared.load(.acquire)) return;
    const bytes = giveback.sequence(giveback.colors.load(.acquire));
    // Signal context cannot recover from a failed write.
    _ = std.c.write(std.posix.STDOUT_FILENO, bytes.ptr, bytes.len);
}

/// The tools and workspace a started command's row is read against
/// (`TranscriptRuntime.nameStartedCommand`). Borrowed from `fx ask`'s run.
pub const CommandRows = struct {
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    /// The run's terminal sessions, for the row of a call that acts on one.
    sessions: tooling_presentation.LiveSessions,
};

/// The theme colors a terminal holds, as OSC 10 and 11 gave them.
const HeldColors = struct {
    foreground: ?u24 = null,
    background: ?u24 = null,
};

pub const Runtime = struct {
    alloc: Allocator,
    shell: TranscriptRuntime,
    metrics: Metrics = .{},
    no_color: bool,
    activity_row: ActivityRow = .working,
    terminal_prepared: bool = false,
    finished: bool = false,
    /// True once `deinit` has run. The value stays in its owner's frame, so the owner's teardown can still read it.
    freed: bool = false,
    /// True once an outside prompt has restarted this presentation. Tool events
    /// for calls that started before the prompt have no row here; see `pushToolLifecycle`.
    restarted_below_prompt: bool = false,
    pending_error: ?anyerror = null,
    /// Why the startup probe showed fx's own colors in place of the
    /// configured theme, for the caller's first notice.
    theme_notice: ThemeNotice = .{},
    /// What names a started command's row as the TUI does (R1.4); `fx ask`
    /// sets it once its tools are known. Null leaves core's status line.
    command_rows: ?CommandRows = null,
    /// True while a command's request prompt owns the screen
    /// (`beginRequestPrompt`): pushes go on into the live area, which is drawn
    /// below the prompt once it ends.
    request_prompt_open: bool = false,
    /// Taken by every push, so only one thread writes the live area at a time.
    /// `beginOutsidePrompt` takes it too and keeps it until `endOutsidePrompt`,
    /// so pushes from other threads wait while a prompt owns the screen.
    mutex: std.Io.Mutex = .init,

    pub fn init(
        alloc: Allocator,
        header: ui_render.AskHeader,
        no_color: bool,
    ) !Runtime {
        const raw_layout = try ui_terminal.queryLayout(std.posix.STDOUT_FILENO, 0);
        const layout = zeroFooterLayout(raw_layout);
        var terminal = shell_runtime.TerminalState{};
        var theme_notice: ThemeNotice = .{};
        const cursor = probeTerminal(&terminal, layout, no_color, .startup, &theme_notice);
        var runtime = try initConfigured(
            alloc,
            header,
            no_color,
            std.Io.File.stdout(),
            layout,
            cursor,
            shell_runtime.detectSyncUpdatesEnabled(alloc),
        );
        runtime.theme_notice = theme_notice;
        return runtime;
    }

    /// Why `fx ask` shows fx's own colors in place of the configured theme,
    /// or null when the theme shows.
    pub fn themeNotice(self: *const Runtime) ?[]const u8 {
        return self.theme_notice.text();
    }

    /// For tests in other modules: a presentation on `stdout_file` with a fixed layout, with no terminal probe.
    pub fn initConfiguredForTest(
        alloc: Allocator,
        header: ui_render.AskHeader,
        no_color: bool,
        stdout_file: std.Io.File,
        layout: types.Layout,
        cursor: shell_runtime.CursorPosition,
        sync_updates_enabled: bool,
    ) !Runtime {
        return initConfigured(alloc, header, no_color, stdout_file, layout, cursor, sync_updates_enabled);
    }

    fn initConfigured(
        alloc: Allocator,
        header: ui_render.AskHeader,
        no_color: bool,
        stdout_file: std.Io.File,
        layout: types.Layout,
        cursor: shell_runtime.CursorPosition,
        sync_updates_enabled: bool,
    ) !Runtime {
        var self = try initBare(alloc, no_color, stdout_file, layout, cursor, sync_updates_enabled, .{});
        errdefer self.deinit();
        self.activity_row = .working;

        const banner = try ui_render.askHeaderMessage(alloc, header);
        defer alloc.free(banner);
        try self.shell.writeTranscriptClassified(
            alloc,
            &self.metrics,
            banner,
            true,
            .welcome,
        );
        try self.render();
        return self;
    }

    /// A presentation whose live area starts at `cursor`, with no transcript
    /// yet, on a terminal that holds `held`.
    fn initBare(
        alloc: Allocator,
        no_color: bool,
        stdout_file: std.Io.File,
        layout: types.Layout,
        cursor: shell_runtime.CursorPosition,
        sync_updates_enabled: bool,
        held: HeldColors,
    ) !Runtime {
        var self = Runtime{
            .alloc = alloc,
            .shell = .{
                .stdout_file = stdout_file,
                .sync_updates_enabled = sync_updates_enabled,
                .history_reset_uses_ris = shell_runtime.detectHistoryResetUsesRis(alloc),
                .layout = layout,
                .notebook = .{ .transcript_release = .{ .policy = .append_only } },
            },
            .no_color = no_color,
            .activity_row = .hidden,
        };
        errdefer self.deinit();

        try self.shell.initBacking(alloc);
        try self.shell.enableShadowVt(alloc);
        // Before the first write, which publishes the shadow's colors to the
        // signal paths (`tests/tla/theme/TerminalColors.tla` GivesBack).
        self.shell.shadow_vt.?.default_foreground = held.foreground;
        self.shell.shadow_vt.?.default_background = held.background;
        self.shell.setCommandOutputRenderPolicy(.{
            .code_highlight_theme = if (ui_render.is_light) .light else .dark,
        });
        const start = shell_runtime.normalizeStartCursor(layout, cursor);
        self.shell.shadow_vt.?.cursor_row = start.row;
        self.shell.shadow_vt.?.cursor_col = start.col;
        self.shell.cursor_row = start.row;
        self.shell.cursor_col = start.col;

        self.terminal_prepared = true;
        try self.writeTerminalBytes(prepare_terminal_sequence);
        if (self.shell.stdout_file.handle == std.posix.STDOUT_FILENO) {
            giveback.prepared.store(true, .release);
            giveback.installSuspend();
        }
        try self.shell.initViewport(&self.metrics, start.row);
        return self;
    }

    pub fn deinit(self: *Runtime) void {
        if (!self.finished) {
            if (self.activity_row != .hidden and self.pending_error == null) {
                self.activity_row = .hidden;
                // Best-effort clear on teardown; stdout may already be closed.
                self.render() catch {};
            }
            // Best-effort restore on teardown; stdout may already be closed.
            self.restoreTerminal() catch {};
        }
        self.shell.deinit(self.alloc);
        self.finished = true;
        self.freed = true;
    }

    pub fn semanticSink(self: *Runtime) @import("../core/agent/agent_runtime.zig").SemanticPresentationSink {
        return .{
            .ctx = self,
            .table = pushTable,
            .code_block = pushCodeBlock,
            .thematic_rule = pushThematicRule,
            .assistant_tail = pushAssistantTail,
        };
    }

    /// Shows the turn's word while its model works or thinks. Text and tool
    /// rows show themselves, so the row hides for them.
    pub fn showTurnPhase(self: *Runtime, phase: types.TurnPhase) !void {
        const row: ActivityRow = switch (phase) {
            .working => .working,
            .thinking => .thinking,
            .generating, .running, .waiting_for_subagent => .hidden,
        };
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (self.finished) return;
        if (self.activity_row == row) return;
        self.activity_row = row;
        self.render() catch |err| return self.failWith(err);
    }

    /// The open tail is applied at once: `fx ask` writes committed text without a pacer.
    fn pushAssistantTail(raw: *anyopaque, alloc: std.mem.Allocator, events: []assistant_presentation.Event) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        // On an error `events` stays the caller's, as `SemanticPresentationSink.assistant_tail` says.
        try self.checkPendingError();
        const id = self.shell.stageAssistantTail(alloc, events);
        self.shell.applyStagedAssistantTail(self.alloc, id);
        self.render() catch |err| self.rememberFailure(err);
    }

    pub fn pushText(self: *Runtime, text: []const u8) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (text.len > 0) self.activity_row = .hidden;
        _ = self.shell.streamAssistantChunk(self.alloc, &self.metrics, text) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    pub fn pushToolLifecycle(self: *Runtime, event: types.ToolLifecycleEvent) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.activity_row = .hidden;
        _ = self.shell.applyToolLifecycle(self.alloc, event) catch |err| {
            if (err != error.UnknownToolLifecycleIdentity or !self.restarted_below_prompt) return self.failWith(err);
            debug_trace.logf("ask", "tool event for a call that started above the prompt has no row here", .{});
            return;
        };
        if (self.command_rows) |rows| switch (event) {
            .authoritative_started => |started| self.shell.nameStartedCommand(self.alloc, rows.registry, rows.workspace_root, rows.sessions, started),
            else => {},
        };
        self.render() catch |err| return self.failWith(err);
        switch (event) {
            .turn_finished => self.shell.finishLifecycleBatch(self.alloc) catch |err| return self.failWith(err),
            else => {},
        }
    }

    /// Marks where the turn ended, as the TUI's turn summary line does, so
    /// the row of a failure the turn ended on says why (R1.4). `fx ask`
    /// shows no turn summary, so the mark paints nothing.
    fn markTurnEnd(self: *Runtime) !void {
        const bytes = try self.alloc.dupe(u8, "\n");
        errdefer self.alloc.free(bytes);
        const entry_id = try self.shell.appendRawBytesEntryClassifiedAt(self.alloc, bytes, .turn_summary, io_mod.milliTimestamp());
        _ = self.shell.hideEntryInline(entry_id);
    }

    pub fn pushDiffBlock(self: *Runtime, payload: diff_mod.DiffEntryPayload) !void {
        defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.activity_row = .hidden;
        _ = self.shell.appendRawTranscriptEntryClassified(
            self.alloc,
            payload.preview,
            .diff_block,
        ) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    pub fn pushNotice(self: *Runtime, notice: types.SemanticNotice) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (notice.visibility != .full_only) self.activity_row = .hidden;
        _ = self.shell.appendSemanticNotice(self.alloc, notice) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    pub fn finish(self: *Runtime) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (self.finished) return;
        // `fx ask` ends its commands' requests, and so their prompts, before
        // it finishes; a prompt still open here loses the rows pushed since.
        if (self.request_prompt_open) debug_trace.logf("ask", "the presentation finished while a request prompt was open; the rows pushed since it began are dropped", .{});
        self.activity_row = .hidden;
        self.markTurnEnd() catch |err| return self.failWith(err);
        try self.render();
        try self.restoreTerminal();
        self.finished = true;
    }

    fn pushTable(raw: *anyopaque, table: assistant_presentation.TablePayload) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.activity_row = .hidden;
        _ = self.shell.appendAssistantTableOwned(self.alloc, table) catch |err| return self.failWith(err);
        self.render() catch |err| {
            self.rememberFailure(err);
        };
    }

    fn pushCodeBlock(raw: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.activity_row = .hidden;
        _ = self.shell.appendAssistantCodeBlockOwned(self.alloc, block) catch |err| return self.failWith(err);
        self.render() catch |err| {
            self.rememberFailure(err);
        };
    }

    fn pushThematicRule(raw: *anyopaque) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.activity_row = .hidden;
        _ = self.shell.appendAssistantThematicRule(self.alloc) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    fn lock(self: *Runtime) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (giveback.resumed.swap(false, .acq_rel)) self.restartAfterResume();
    }

    /// After a suspend the shell wrote below fx's rows and the terminal has
    /// its own colors, so fx starts a new live area below the cursor, as
    /// after an outside prompt, whose next frame sets the theme's colors
    /// again (`tests/tla/theme/TerminalColors.tla` Shows).
    fn restartAfterResume(self: *Runtime) void {
        // A request prompt's end finds the cursor and starts the area anyway.
        if (self.finished or !self.terminal_prepared or self.request_prompt_open) return;
        const layout = self.shell.layout;
        var terminal = shell_runtime.TerminalState{};
        const cursor = probeTerminal(&terminal, layout, self.no_color, .after_outside_prompt, null);
        if (giveback.stopForecast()) |reason| job_stop.trace("ask", reason);
        debug_trace.logf("ask", "presentation restarts below the shell after a suspend cursor={d},{d}", .{ cursor.row, cursor.col });
        self.restartBelow(layout, cursor, .{}) catch |err| self.rememberFailure(err);
    }

    /// The default text color and background the shadow says the terminal
    /// holds.
    fn heldColors(self: *const Runtime) HeldColors {
        const shadow = self.shell.shadow_vt orelse return .{};
        return .{ .foreground = shadow.default_foreground, .background = shadow.default_background };
    }

    /// Records for the signal paths what the terminal may hold: what the
    /// shadow says, and with `writing` the theme's colors too, since a frame
    /// that goes out now can set them before the shadow knows.
    fn publishColors(self: *const Runtime, writing: bool) void {
        if (self.shell.stdout_file.handle != std.posix.STDOUT_FILENO) return;
        const shadow = self.shell.shadow_vt orelse return;
        var held = giveback.bits(shadow.default_foreground != null, shadow.default_background != null);
        if (writing) held |= giveback.bits(
            render_engine.terminal_diff.themeForeground() != null,
            render_engine.terminal_diff.themeBackground() != null,
        );
        giveback.colors.store(held, .release);
    }

    fn unlock(self: *Runtime) void {
        self.mutex.unlock(io_mod.getIo());
    }

    fn checkPendingError(self: *Runtime) !void {
        if (self.pending_error) |err| return err;
    }

    fn rememberFailure(self: *Runtime, err: anyerror) void {
        if (self.pending_error == null) self.pending_error = err;
    }

    /// Records `err` as the pending failure and returns it unchanged.
    fn failWith(self: *Runtime, err: anytype) @TypeOf(err) {
        self.rememberFailure(err);
        return err;
    }

    /// Draws rows that are still pending.
    fn renderPending(self: *Runtime) !void {
        if (!self.shell.render_requests.hasPending()) return;
        try self.render();
    }
    fn render(self: *Runtime) !void {
        if (!self.shell.render_requests.hasPending()) self.shell.render_requests.request(.transcript);
        // The request stays pending for the draw at the prompt's end.
        if (self.request_prompt_open) return;
        var attempt = (try self.shell.render_requests.beginAttempt()) orelse return;
        defer attempt.deinit();

        var source = try self.shell.prepareTranscriptSource(self.alloc, null);
        defer source.deinit(self.alloc);
        // A presentation restarted below a prompt can hold only rows that paint
        // nothing, such as a marker entry, until a push adds visible rows. Keep the
        // request pending for that push instead of asking the renderer for a paint.
        if (source.preview.natural_visual_rows == 0) {
            attempt.restore();
            return;
        }
        var prepared: ?transcript_painter.PreparedTranscriptSurfacePaint = null;
        defer if (prepared) |*paint| paint.deinit(self.alloc);
        var resolved_target: ?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget = null;
        var invalidations = attempt.snapshot.invalidations;
        self.shell.normalizeFrameInvalidations(&invalidations);

        const activity_state: render_engine.frame_layout.ActivityState = if (self.activity_row != .hidden)
            .{ .thinking = .{
                .gap_above_activity = self.shell.transientAssistantGapRows(),
            } }
        else
            .none;

        var solve_context = SolveContext{
            .runtime = self,
            .source = &source,
            .prepared = &prepared,
            .resolved_target = &resolved_target,
            .invalidations = invalidations,
        };
        const fixed = try render_engine.frame_fixed_point.solve(
            SolveContext,
            &solve_context,
            .{
                .terminal = self.shell.layout,
                .owned_top = self.shell.owned_top_row,
                .footer = .{ .natural_rows = 0, .min_rows = 0, .max_rows = 0 },
                .transcript = source.preview,
                .activity = activity_state,
                .prior = self.shell.committed_frame_layout,
            },
            SolveContext.prepareCandidate,
            SolveContext.resolveCandidate,
        );
        const paint = if (prepared) |*value| value else return error.MissingTranscriptPaint;
        const target = resolved_target orelse return error.MissingResolvedTranscriptTarget;

        const activity_placement: render_engine.activity_overlay.ActivityPlacement = if (self.activity_row != .hidden)
            if (fixed.layout.activity_row) |row|
                .{ .transient_row = .{
                    .row = row,
                    .row_count = @max(fixed.layout.activity_rows, 1),
                    .gap_above_rows = activity_state.thinking.gap_above_activity,
                } }
            else
                .none
        else
            .none;

        var plan = fixed.layout.toPaintPlan(.{
            .footer_rows = zeroFooterRows(self.shell.layout.rows),
            .viewport = target.selection(),
            .activity = activity_placement,
            .invalidation = invalidations,
            .synchronized_update = self.shell.sync_updates_enabled,
            .cursor_target = .{
                .row = activity_placement.row() orelse target.cursorRow(),
                .col = if (activity_placement.row() != null) 1 else target.cursorCol(),
                .visible = self.activity_row == .hidden,
            },
            .preserve_scrollback = !self.shell.pending_scroll_compact,
            .reset_terminal = false,
        });
        var transition = try self.shell.sealTranscriptTransition(
            self.alloc,
            &source,
            paint,
            &plan,
            target,
        );
        defer transition.deinit(self.alloc);
        var paint_context = PaintContext{ .runtime = self, .prepared = paint };
        const transcript_body: render_engine.frame_builder.TranscriptBodyDisposition = switch (transition.body_disposition) {
            .paint => .paint,
            .retain_committed => |retained| .{ .retain = retained },
        };
        self.publishColors(true);
        defer self.publishColors(false);
        const result = try render_engine.frame_builder.buildAndFlushFrame(
            self.alloc,
            &self.shell,
            &self.metrics,
            .{
                .plan = plan,
                .transcript_body = transcript_body,
                .scroll_plan = fixed.scroll_plan,
                .document_append = transition.document_append,
                .proven_clear_floor = transition.clear_floor,
                .body_painter = .{ .ctx = &paint_context, .paint = PaintContext.paint },
                .activity_painter = if (activity_placement != .none)
                    .{ .ctx = &paint_context, .paint = PaintContext.paintActivity }
                else
                    null,
                .presentation = if (self.no_color) .neutral else .styled,
            },
        );

        self.shell.consumeFrameScrollCommit(self.alloc, fixed.scroll_plan, result, &transition);
        if (!result.is_committed()) {
            attempt.restore();
            return error.FrameCommitFailed;
        }
        self.shell.has_committed_frame = true;
        self.shell.terminal_reset_pending = false;
        self.shell.transcript_band_dirty = false;
        attempt.commit(0, render_request.animation_interval_ms, false);
    }

    fn writeTerminalBytes(self: *Runtime, bytes: []const u8) !void {
        self.shell.stdout_file.writeStreamingAll(io_mod.getIo(), bytes) catch |err| {
            if (terminal_hangup.terminalGone(self.shell.stdout_file.handle, err)) return error.TerminalHungUp;
            return err;
        };
        self.metrics.ansi_bytes += bytes.len;
        if (self.shell.shadow_vt) |shadow| try shadow.feed(bytes);
        self.publishColors(false);
    }

    fn restoreTerminal(self: *Runtime) !void {
        if (!self.terminal_prepared) return;
        self.terminal_prepared = false;
        // A theme's default text color and background go back to the
        // terminal's own; the shadow records what the frames gave it.
        if (self.shell.shadow_vt) |shadow| {
            try self.writeTerminalBytes(ui_terminal.themeColorsResetSequence(shadow.default_foreground != null, shadow.default_background != null));
        }
        try self.writeTerminalBytes(restore_terminal_sequence);
        if (self.shell.stdout_file.handle == std.posix.STDOUT_FILENO) {
            giveback.prepared.store(false, .release);
            giveback.uninstallSuspend();
        }
    }

    /// Called before a prompt writes below the presentation. Pending rows are
    /// drawn first, so the screen is complete. Autowrap is on while the prompt
    /// prints, so a long prompt line wraps instead of overwriting its last column.
    /// On success the lock stays held until `endOutsidePrompt`, so no other
    /// thread can write while the prompt owns the screen.
    pub fn beginOutsidePrompt(self: *Runtime) !void {
        self.lock();
        errdefer self.unlock();
        try self.checkPendingError();
        // `fx ask` lets one prompt at a time own the rows below (`cli_prompt_mutex`).
        if (self.request_prompt_open) debug_trace.logf("ask", "an outside prompt began while a request prompt was open; the rows pushed since it began are dropped at its end", .{});
        if (self.finished or !self.terminal_prepared) return;
        if (self.activity_row != .hidden) {
            self.activity_row = .hidden;
            self.render() catch |err| return self.failWith(err);
        } else {
            self.renderPending() catch |err| return self.failWith(err);
        }
        // The presentation's last row can end mid-line, so the prompt starts on a fresh row.
        if (self.shell.shadow_vt.?.cursor_col > 1) self.writeTerminalBytes("\r\n") catch |err| return self.failWith(err);
        self.writeTerminalBytes(outside_prompt_terminal_sequence) catch |err| return self.failWith(err);
    }

    /// Called after a prompt has read its answers. The rows the prompt wrote
    /// stay as they are: the presentation starts a new live area below the
    /// cursor, so it never paints over them. Releases the lock that
    /// `beginOutsidePrompt` took.
    pub fn endOutsidePrompt(self: *Runtime) void {
        defer self.unlock();
        if (self.finished or !self.terminal_prepared) return;
        // The presentation never saw the rows the prompt wrote or the echoed answer,
        // so the cursor comes from the terminal. The layout is the one the presentation
        // last drew with: a resize during the prompt is applied at the next draw.
        const layout = self.shell.layout;
        var terminal = shell_runtime.TerminalState{};
        const cursor = probeTerminal(&terminal, layout, self.no_color, .after_outside_prompt, null);
        debug_trace.logf("ask", "presentation restarts below an outside prompt cursor={d},{d} layout={d}x{d}", .{ cursor.row, cursor.col, layout.rows, layout.cols });
        // The terminal keeps the text color and background the old area gave
        // it, so the new area gives them back at fx ask's end and on a signal.
        self.restartBelow(layout, cursor, self.heldColors()) catch |err| self.rememberFailure(err);
    }

    /// Called before the prompt of a command's request, which another thread
    /// than the run's asks, writes below the presentation. As with
    /// `beginOutsidePrompt`, pending rows are drawn first and autowrap is on
    /// while the prompt prints. The lock is not kept: the run goes on while
    /// the person reads the prompt, so its end can end the prompt
    /// (`mcp_call_bridge.agentEnded`). Its pushes go to a new live area,
    /// drawn below the prompt once `endRequestPrompt` finds the cursor.
    pub fn beginRequestPrompt(self: *Runtime) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (self.finished or !self.terminal_prepared or self.request_prompt_open) return;
        if (self.activity_row != .hidden) {
            self.activity_row = .hidden;
            self.render() catch |err| return self.failWith(err);
        } else {
            self.renderPending() catch |err| return self.failWith(err);
        }
        if (self.shell.shadow_vt.?.cursor_col > 1) self.writeTerminalBytes("\r\n") catch |err| return self.failWith(err);
        const layout = self.shell.layout;
        const cursor: shell_runtime.CursorPosition = .{ .row = self.shell.shadow_vt.?.cursor_row, .col = 1 };
        self.restartBelow(layout, cursor, self.heldColors()) catch |err| return self.failWith(err);
        // After the new area's own prepare, which turns autowrap off.
        self.writeTerminalBytes(outside_prompt_terminal_sequence) catch |err| return self.failWith(err);
        self.request_prompt_open = true;
    }

    /// Called after a command's request prompt has read its answer or was
    /// cancelled. The live area that the pushes since `beginRequestPrompt`
    /// went to starts below the cursor, which comes from the terminal, and
    /// is drawn.
    pub fn endRequestPrompt(self: *Runtime) void {
        self.lock();
        defer self.unlock();
        if (!self.request_prompt_open) return;
        self.request_prompt_open = false;
        if (self.finished or !self.terminal_prepared) return;
        const layout = self.shell.layout;
        var terminal = shell_runtime.TerminalState{};
        const cursor = probeTerminal(&terminal, layout, self.no_color, .after_outside_prompt, null);
        debug_trace.logf("ask", "presentation starts below a request prompt cursor={d},{d} layout={d}x{d}", .{ cursor.row, cursor.col, layout.rows, layout.cols });
        self.anchorAt(layout, cursor) catch |err| return self.rememberFailure(err);
        self.renderPending() catch |err| self.rememberFailure(err);
    }

    /// Moves a live area that has drawn nothing yet to `cursor`.
    fn anchorAt(self: *Runtime, layout: types.Layout, cursor: shell_runtime.CursorPosition) !void {
        const start = shell_runtime.normalizeStartCursor(layout, cursor);
        self.shell.shadow_vt.?.cursor_row = start.row;
        self.shell.shadow_vt.?.cursor_col = start.col;
        self.shell.cursor_row = start.row;
        self.shell.cursor_col = start.col;
        try self.writeTerminalBytes(prepare_terminal_sequence);
        try self.shell.initViewport(&self.metrics, start.row);
    }

    /// Replaces the finished live area with an empty one at `cursor`, on a
    /// terminal that holds `held`. The old transcript is dropped, not
    /// repainted: its rows are already on screen above. Only the live area
    /// changes. The lock, the pending error and the shared flags stay as they
    /// are, so the caller's lock still covers the new area.
    fn restartBelow(self: *Runtime, layout: types.Layout, cursor: shell_runtime.CursorPosition, held: HeldColors) !void {
        const next = try initBare(self.alloc, self.no_color, self.shell.stdout_file, layout, cursor, self.shell.sync_updates_enabled, held);
        self.shell.deinit(self.alloc);
        self.shell = next.shell;
        self.metrics = next.metrics;
        self.restarted_below_prompt = true;
    }
};

const SolveContext = struct {
    runtime: *Runtime,
    source: *transcript_runtime.TranscriptPreparationSource,
    prepared: *?transcript_painter.PreparedTranscriptSurfacePaint,
    resolved_target: *?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget,
    invalidations: render_engine.paint_plan.FrameInvalidationSet,
    scroll_facts: ?transcript_runtime.TranscriptScrollFacts = null,

    fn prepareCandidate(
        self: *SolveContext,
        candidate: render_engine.frame_layout.FrameLayout,
    ) !render_engine.frame_fixed_point.CandidatePreparation {
        if (self.prepared.*) |*paint| {
            paint.deinit(self.runtime.alloc);
            self.prepared.* = null;
        }
        self.resolved_target.* = null;
        self.scroll_facts = null;
        if (candidate.transcript_area.isEmpty()) return .{
            .inline_advance_rows = 0,
            .occupied_transcript_rows = 0,
        };
        self.prepared.* = try self.runtime.shell.prepareTranscriptSurfacePaintFromSourceForArea(
            self.runtime.alloc,
            &self.runtime.metrics,
            self.source,
            candidate.transcript_area,
        );
        const paint = &self.prepared.*.?;
        const scroll_facts = try self.runtime.shell.prepareTranscriptScrollFactsForFrame(
            self.runtime.alloc,
            paint,
            false,
            false,
        );
        self.scroll_facts = scroll_facts;
        const occupied_transcript_rows = if (paint.selection.last_visible_row >= candidate.transcript_area.top)
            paint.selection.last_visible_row - candidate.transcript_area.top + 1
        else
            0;
        return .{
            .inline_advance_rows = scroll_facts.planned_rows,
            .occupied_transcript_rows = occupied_transcript_rows,
        };
    }

    fn resolveCandidate(
        self: *SolveContext,
        candidate: render_engine.frame_layout.FrameLayout,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
    ) !render_engine.frame_fixed_point.CandidateResolution {
        if (candidate.transcript_area.isEmpty()) return .{ .occupied_transcript_rows = 0 };
        const paint = if (self.prepared.*) |*value| value else return error.MissingTranscriptPaint;
        const scroll_facts = self.scroll_facts orelse return error.MissingTranscriptScrollFacts;
        const target_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(candidate);
        const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
            self.runtime.shell.committed_frame_layout.transcript_area,
            self.invalidations,
        );
        const target = try self.runtime.shell.resolveTranscriptTransitionTargetForFrame(
            self.runtime.alloc,
            self.source,
            paint,
            target_layout,
            scroll_plan,
            scroll_facts,
            destructive_invalidation,
            false,
        );
        self.resolved_target.* = target;
        return .{ .occupied_transcript_rows = target.occupiedTranscriptRows() };
    }
};

const PaintContext = struct {
    runtime: *Runtime,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,

    fn paint(raw: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) !void {
        const self: *PaintContext = @ptrCast(@alignCast(raw));
        if (surface.plan.transcript_band.isEmpty()) return;
        _ = try self.runtime.shell.paintPreparedTranscriptIntoSurface(
            self.runtime.alloc,
            surface,
            self.prepared,
        );
    }

    fn paintActivity(raw: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) !void {
        const self: *PaintContext = @ptrCast(@alignCast(raw));
        if (surface.plan.activity_band.isEmpty()) return;
        const phase: types.TurnPhase = switch (self.runtime.activity_row) {
            .hidden => return,
            .working => .working,
            .thinking => .thinking,
        };
        _ = try shimmer_runtime.paintActivityIntoSurface(surface, .{
            .label = activity_status.markedTurnPhaseLabel(phase),
            .shimmer_pos = 0,
            .style = .live,
            .thinking_blink = .lit,
        });
    }
};

/// Why the terminal is probed. Startup also sets the theme. A probe after an
/// outside prompt only reads the cursor: the theme is already set, and the
/// prompt must not change it.
const TerminalProbe = enum { startup, after_outside_prompt };

/// The one terminal probe: raw mode on stdin, then the cursor position. Without
/// an answer from the terminal, the last row of `layout` is used.
fn probeTerminal(
    terminal: *shell_runtime.TerminalState,
    layout: types.Layout,
    no_color: bool,
    probe: TerminalProbe,
    theme_notice: ?*ThemeNotice,
) shell_runtime.CursorPosition {
    const fallback = shell_runtime.CursorPosition{ .row = layout.rows, .col = 1 };
    const sets_theme = probe == .startup;
    // A light/dark pin was applied before presentation setup; leave it alone.
    const theme_locked = ui_render.themeInputLocked();
    if (sets_theme and !theme_locked) {
        const fallback_light = if (no_color) false else ui_render.explicitThemeOverride() orelse false;
        ui_render.initTheme(fallback_light, null);
    }
    if (std.c.isatty(std.posix.STDIN_FILENO) == 0) return fallback;
    terminal.captureOriginalTermios() catch return fallback;
    terminal.enableRawMode() catch return fallback;
    defer terminal.disableRawMode();

    if (sets_theme and !no_color and !theme_locked) {
        const theme = ui_render.detectTheme(std.heap.c_allocator, terminal, null);
        if (shared_theme.sourceName()) |name| {
            // Custom themes resolve after detection picks the variant, same
            // rule as the interactive shell.
            var theme_source: themes.Source = .{};
            defer theme_source.deinit(std.heap.c_allocator);
            const resolved = theme_source.resolve(std.heap.c_allocator, std.heap.c_allocator, name, theme.light, .{ .truecolor = ui_render.truecolorIsEnabled() }) catch null;
            if (if (resolved) |result| result.loaded() else null) |custom| {
                ui_render.applyTheme(custom, theme.rgb);
                shared_theme.noteSourceShown(true);
            } else {
                ui_render.initTheme(theme.light, theme.rgb);
                shared_theme.noteSourceShown(false);
            }
            if (resolved) |*result| if (theme_notice) |out| out.write(name, result);
        } else {
            ui_render.initTheme(theme.light, theme.rgb);
        }
    }
    return terminal.queryCursorPosition() catch fallback;
}

/// The notice that says why `fx ask` shows fx's own colors in place of the
/// configured theme, held by value so the probe needs no allocator.
pub const ThemeNotice = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    fn write(self: *ThemeNotice, name: []const u8, resolved: *const themes.Resolved) void {
        const origin: themes.Origin = if (themes.envOverride() != null) .env else .settings;
        var writer: std.Io.Writer = .fixed(&self.buf);
        const wrote = themes.writeFallbackNotice(&writer, origin, name, resolved, null) catch |err| {
            // The notice only explains the colors; the reply still prints.
            debug_trace.logf("theme", "ask_theme_notice_dropped err={s}", .{@errorName(err)});
            return;
        };
        self.len = if (wrote) writer.buffered().len else 0;
    }

    fn text(self: *const ThemeNotice) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }
};

fn zeroFooterLayout(layout: types.Layout) types.Layout {
    return .{
        .rows = layout.rows,
        .cols = layout.cols,
        .content_bottom = layout.rows,
        .divider_top_row = layout.rows,
        .input_row = layout.rows,
        .divider_bottom_row = layout.rows,
        .hint_row = layout.rows,
    };
}

fn zeroFooterRows(rows: u16) render_engine.footer_layout.FooterRows {
    return .{
        .top = rows,
        .top_divider = rows,
        .banner = rows,
        .input_base = rows,
        .picker_divider = rows,
        .picker_start = rows,
        .bottom_divider = rows,
        .hint = rows,
        .total_rows = 0,
    };
}

test "ask presentation paints ask header and assistant into a footerless frame without prompt echo" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-frame.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5", .effort = "high" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 64,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    try runtime.pushText("\x1b[1manswer\x1b[22m\n");
    try runtime.finish();

    try std.testing.expect(runtime.shell.notebook.entries.items.len >= 2);
    try std.testing.expect(runtime.shell.notebook.entries.items[0] == .raw_bytes);
    try std.testing.expectEqual(
        transcript_runtime.RawEntryClass.welcome,
        runtime.shell.notebook.entries.items[0].raw_bytes.class,
    );
    for (runtime.shell.notebook.entries.items) |entry| {
        try std.testing.expect(entry != .user_turn);
    }
    try std.testing.expect(runtime.shell.committed_frame_layout.footer_area.isEmpty());
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.shell.transcriptCommitDiagnostic().state,
    );
    const committed = runtime.shell.stableTranscriptProjectionForFlow(
        runtime.shell.notebook.transcript.items,
    ) orelse return error.TestExpectedStableTranscript;
    try std.testing.expect(
        committed.selection.last_visible_row <=
            runtime.shell.committed_frame_layout.transcript_area.bottom,
    );
    const shadow = runtime.shell.shadow_vt orelse return error.TestExpectedShadowVt;
    var row1: std.ArrayList(u8) = .empty;
    defer row1.deinit(alloc);
    try shadow.rowTextTrimmed(1, &row1);
    try std.testing.expect(std.mem.find(u8, row1.items, "𝒇x v") != null);
    try std.testing.expect(std.mem.find(u8, row1.items, "openai/gpt-5 · high · fx ask --help") != null);
    try std.testing.expect(std.mem.find(u8, row1.items, "Run /help for commands") == null);
    const length = try output.length(io_mod.getIo());
    try std.testing.expect(length > restore_terminal_sequence.len);
}

test "ask presentation gives the terminal its own text color back after a theme set one" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer ui_render.applyTheme(saved, null);
    for ([_]?shared_theme.Rgb{ null, .{ .r = 0xc8, .g = 0x0d, .b = 0xf5 } }) |foreground| {
        var themed = saved;
        themed.foreground = foreground;
        ui_render.applyTheme(themed, null);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var output = try tmp.dir.createFile(std.testing.io, "ask-foreground.log", .{ .read = true });
        defer output.close(io_mod.getIo());
        var runtime = try Runtime.initConfigured(
            alloc,
            .{ .model = "openai/gpt-5" },
            false,
            output,
            zeroFooterLayout(.{ .rows = 12, .cols = 48, .content_bottom = 12, .divider_top_row = 12, .input_row = 12, .divider_bottom_row = 12, .hint_row = 12 }),
            .{ .row = 1, .col = 1 },
            true,
        );
        defer runtime.deinit();
        try runtime.pushText("answer\n");
        try runtime.finish();

        var bytes: [64 * 1024]u8 = undefined;
        const written = bytes[0..try output.readPositionalAll(io_mod.getIo(), &bytes, 0)];
        const set = std.mem.find(u8, written, "\x1b]10;#c80df5\x1b\\");
        const reset = std.mem.findLast(u8, written, ui_terminal.foreground_reset_sequence);
        if (foreground == null) {
            try std.testing.expect(set == null and reset == null);
        } else {
            try std.testing.expect(set != null and reset != null and reset.? > set.?);
        }
    }
}

test "a close signal or a suspend gives back what the presentation's normal end does" {
    for ([_]struct { foreground: bool, background: bool }{
        .{ .foreground = false, .background = false },
        .{ .foreground = true, .background = false },
        .{ .foreground = false, .background = true },
        .{ .foreground = true, .background = true },
    }) |held| {
        const bytes = giveback.sequence(giveback.bits(held.foreground, held.background));
        try std.testing.expect(std.mem.endsWith(u8, bytes, restore_terminal_sequence));
        try std.testing.expectEqual(held.foreground, std.mem.find(u8, bytes, ui_terminal.foreground_reset_sequence) != null);
        try std.testing.expectEqual(held.background, std.mem.find(u8, bytes, ui_terminal.background_reset_sequence) != null);
    }
}

test "a SIGTSTP that fx ask's parent ignored stays ignored" {
    if (comptime !giveback.handles_suspend) return error.SkipZigTest;
    const ignore = giveback.actionOf(std.posix.SIG.IGN);
    var inherited: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TSTP, &ignore, &inherited);
    defer std.posix.sigaction(std.posix.SIG.TSTP, &inherited, null);

    giveback.installSuspend();
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TSTP, null, &current);
    giveback.uninstallSuspend();
    try std.testing.expect(current.handler.handler == std.posix.SIG.IGN);
}

test "an install that returns early under an ignored SIGTSTP keeps no forecast from the install before it" {
    if (comptime !giveback.handles_suspend) return error.SkipZigTest;
    const pid = std.c.fork();
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        // The child leads a session of its own, so the first install
        // forecasts a discarded stop. It calls only sigaction(2), setsid(2),
        // getpgrp(2), getsid(2), and _exit(2).
        if (std.c.setsid() < 0) std.c._exit(3);
        const default_stop = giveback.actionOf(std.posix.SIG.DFL);
        std.posix.sigaction(std.posix.SIG.TSTP, &default_stop, null);
        giveback.installSuspend();
        const first = giveback.stopForecast();
        giveback.uninstallSuspend();
        // The uninstall leaves no install state behind, not even part of it.
        if (giveback.suspend_install != null) std.c._exit(4);
        const ignore = giveback.actionOf(std.posix.SIG.IGN);
        std.posix.sigaction(std.posix.SIG.TSTP, &ignore, null);
        giveback.installSuspend();
        const second = giveback.stopForecast();
        giveback.uninstallSuspend();
        if (first != .process_group_leads_session) std.c._exit(2);
        std.c._exit(if (second == null) 0 else 1);
    }
    var status: c_int = undefined;
    while (true) {
        const waited = std.c.waitpid(pid, &status, 0);
        if (waited != -1) break;
        if (std.posix.errno(waited) != .INTR) return error.WaitFailed;
    }
    try std.testing.expect(std.c.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u32, 0), std.c.W.EXITSTATUS(@bitCast(status)));
}

test "fx ask sets a theme's background and gives the terminal its own back at the end, after an outside or a request prompt too" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer ui_render.applyTheme(saved, null);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    ui_render.applyTheme(try shared_theme.parse(arena.allocator(), "{ \"type\": \"dark\", \"background\": \"#0b3d0b\" }", .{}), null);

    for ([_]enum { none, outside, request }{ .none, .outside, .request }) |prompt| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var output = try tmp.dir.createFile(std.testing.io, "ask-background.log", .{ .read = true });
        defer output.close(io_mod.getIo());
        var runtime = try Runtime.initConfigured(
            alloc,
            .{ .model = "openai/gpt-5" },
            false,
            output,
            zeroFooterLayout(.{ .rows = 12, .cols = 48, .content_bottom = 12, .divider_top_row = 12, .input_row = 12, .divider_bottom_row = 12, .hint_row = 12 }),
            .{ .row = 1, .col = 1 },
            true,
        );
        defer runtime.deinit();
        try runtime.pushText("answer\n");
        switch (prompt) {
            .none => try runtime.finish(),
            .outside => {
                try runtime.beginOutsidePrompt();
                try runtime.restartBelow(runtime.shell.layout, .{ .row = 4, .col = 1 }, runtime.heldColors());
                runtime.unlock();
                try runtime.restoreTerminal();
            },
            .request => {
                try runtime.beginRequestPrompt();
                try runtime.pushText("later\n");
                runtime.endRequestPrompt();
                try runtime.finish();
            },
        }

        var bytes: [64 * 1024]u8 = undefined;
        const written = bytes[0..try output.readPositionalAll(io_mod.getIo(), &bytes, 0)];
        const set = std.mem.find(u8, written, "\x1b]11;#0b3d0b\x1b\\") orelse return error.TestExpectedBackground;
        const reset = std.mem.findLast(u8, written, "\x1b]111\x1b\\") orelse return error.TestExpectedBackgroundReset;
        try std.testing.expect(reset > set);
    }
}

test "fx ask gives the terminal its own text color back after an outside prompt" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer ui_render.applyTheme(saved, null);
    var themed = saved;
    themed.foreground = .{ .r = 0xc8, .g = 0x0d, .b = 0xf5 };
    ui_render.applyTheme(themed, null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-prompt-foreground.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{ .rows = 12, .cols = 48, .content_bottom = 12, .divider_top_row = 12, .input_row = 12, .divider_bottom_row = 12, .hint_row = 12 }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();
    try runtime.pushText("answer\n");
    try runtime.beginOutsidePrompt();
    try std.testing.expectEqual(@as(?u24, 0xc80df5), runtime.shell.shadow_vt.?.default_foreground);
    // The prompt's rows stay, and a new live area starts below them. fx ask
    // can end before it draws there.
    try runtime.restartBelow(runtime.shell.layout, .{ .row = 4, .col = 1 }, runtime.heldColors());
    runtime.unlock();
    try runtime.restoreTerminal();

    var bytes: [64 * 1024]u8 = undefined;
    const written = bytes[0..try output.readPositionalAll(io_mod.getIo(), &bytes, 0)];
    const set = std.mem.find(u8, written, "\x1b]10;#c80df5\x1b\\").?;
    const reset = std.mem.findLast(u8, written, ui_terminal.foreground_reset_sequence) orelse return error.TestExpectedEqual;
    try std.testing.expect(reset > set);
}

test "ask presentation carries the light theme into semantic code blocks" {
    const alloc = std.testing.allocator;
    ui_render.initTheme(true, null);
    defer ui_render.initTheme(false, null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-light-frame.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 48,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    try std.testing.expect(runtime.shell.retainedTranscriptStyles().code_highlight_theme == .light);
}

fn askGridRowsContaining(runtime: *Runtime, needle: []const u8) !usize {
    var count: usize = 0;
    var row: u16 = 1;
    while (row <= runtime.shell.layout.rows) : (row += 1) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(std.testing.allocator);
        try runtime.shell.shadow_vt.?.rowText(row, &buf);
        if (std.mem.find(u8, buf.items, needle) != null) count += 1;
    }
    return count;
}

test "ask presentation draws a provisional tail and drops it when committed text arrives" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-tail.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 48,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    const events = try alloc.alloc(assistant_presentation.Event, 1);
    // The last two words of the open line wait, since a later word could still move them.
    events[0] = .{ .text = try alloc.dupe(u8, "Streaming bold words here") };
    const sink = runtime.semanticSink();
    try sink.assistant_tail.?(sink.ctx, alloc, events);
    try std.testing.expectEqual(@as(usize, 1), runtime.shell.assistant_tail.items.len);
    try std.testing.expectEqual(@as(usize, 1), try askGridRowsContaining(&runtime, "Streaming bold"));
    try std.testing.expectEqual(@as(usize, 0), try askGridRowsContaining(&runtime, "words"));

    try runtime.pushText("Streaming bold words here\n");
    try std.testing.expectEqual(@as(usize, 0), runtime.shell.assistant_tail.items.len);
    try std.testing.expectEqual(@as(usize, 1), try askGridRowsContaining(&runtime, "Streaming bold"));
    try runtime.finish();
}

test "ask presentation retains a streaming write failure until finish" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(std.testing.io, "ask-frame-failure.log", .{ .read = true });

    const layout = zeroFooterLayout(.{
        .rows = 12,
        .cols = 48,
        .content_bottom = 12,
        .divider_top_row = 12,
        .input_row = 12,
        .divider_bottom_row = 12,
        .hint_row = 12,
    });
    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        layout,
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();
    output.close(io_mod.getIo());

    var observed: ?anyerror = null;
    runtime.pushText("answer\n") catch |err| {
        observed = err;
    };
    const write_err = observed orelse return error.TestExpectedError;
    try std.testing.expectError(write_err, runtime.finish());
}

test "ask presentation leaves a refused tail's events to the caller after a write failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(std.testing.io, "ask-tail-failure.log", .{ .read = true });

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 48,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();
    output.close(io_mod.getIo());

    var observed: ?anyerror = null;
    runtime.pushText("answer\n") catch |err| {
        observed = err;
    };
    const write_err = observed orelse return error.TestExpectedError;

    // The stream frees the events itself when the sink fails, so the sink must not.
    const events = try alloc.alloc(assistant_presentation.Event, 1);
    events[0] = .{ .text = try alloc.dupe(u8, "tail after the hang-up") };
    const sink = runtime.semanticSink();
    try std.testing.expectError(write_err, sink.assistant_tail.?(sink.ctx, alloc, events));
    assistant_presentation.freeEventSlice(alloc, events);
    try std.testing.expectEqual(@as(usize, 0), runtime.shell.assistant_tail.items.len);
}

fn testShadowContains(alloc: Allocator, runtime: *const Runtime, needle: []const u8) !bool {
    const shadow = runtime.shell.shadow_vt orelse return error.TestExpectedShadowVt;
    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(alloc);
    var row: u16 = 1;
    while (row <= shadow.rows) : (row += 1) {
        row_buf.clearRetainingCapacity();
        try shadow.rowTextTrimmed(row, &row_buf);
        if (std.mem.find(u8, row_buf.items, needle) != null) return true;
    }
    return false;
}

fn readTmpFile(alloc: Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    var file = try dir.openFile(std.testing.io, name, .{});
    defer file.close(std.testing.io);
    return io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
}

test "ask presentation shows the Working row on init and clears it on text" {
    const working_row = "• Working";
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-thinking.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5", .effort = "high" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 64,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    // The first frame says Working below the header: no model has reasoned yet.
    try std.testing.expect(try testShadowContains(alloc, &runtime, "𝒇x v"));
    try std.testing.expect(try testShadowContains(alloc, &runtime, working_row));

    // Streaming text clears the transient row completely.
    try runtime.pushText("Final answer.\n");
    try std.testing.expect(!try testShadowContains(alloc, &runtime, working_row));
    try std.testing.expect(!try testShadowContains(alloc, &runtime, "•"));
    try std.testing.expect(try testShadowContains(alloc, &runtime, "Final answer."));

    try runtime.finish();
    try std.testing.expect(!try testShadowContains(alloc, &runtime, working_row));
}

test "ask presentation says Working after a tool, Thinking when the model thinks, and clears for text and on finish without screen clears" {
    const working_row = "• Working";
    const thinking_row = "• Thinking";
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-tool-thinking.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 64,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    try std.testing.expect(try testShadowContains(alloc, &runtime, working_row));

    const call_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_1" };
    try runtime.pushToolLifecycle(.{ .authoritative_started = .{
        .id = call_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try std.testing.expect(!try testShadowContains(alloc, &runtime, working_row));

    try runtime.pushToolLifecycle(.{ .terminal = .{
        .id = call_id,
        .outcome = .{ .kind = .completed, .summary = "Reading README.md" },
    } });
    // The next request's admission says Working; the model's reasoning says Thinking.
    try runtime.showTurnPhase(.working);
    try std.testing.expect(try testShadowContains(alloc, &runtime, working_row));
    try std.testing.expect(!try testShadowContains(alloc, &runtime, thinking_row));
    try runtime.showTurnPhase(.thinking);
    try std.testing.expect(try testShadowContains(alloc, &runtime, thinking_row));
    try std.testing.expect(!try testShadowContains(alloc, &runtime, working_row));

    try runtime.showTurnPhase(.generating);
    try std.testing.expect(!try testShadowContains(alloc, &runtime, thinking_row));

    try runtime.showTurnPhase(.thinking);
    try std.testing.expect(try testShadowContains(alloc, &runtime, thinking_row));
    try runtime.finish();
    try std.testing.expect(!try testShadowContains(alloc, &runtime, thinking_row));

    const bytes = try readTmpFile(alloc, tmp.dir, "ask-tool-thinking.log");
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[3J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1bc") == null);
}

test "ask presentation restarts below an outside prompt without repainting earlier rows" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-outside-prompt.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    const layout = zeroFooterLayout(.{
        .rows = 20,
        .cols = 60,
        .content_bottom = 20,
        .divider_top_row = 20,
        .input_row = 20,
        .divider_bottom_row = 20,
        .hint_row = 20,
    });
    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        layout,
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();
    try runtime.pushText("alpha line\nbeta line\n");

    const before_prompt: usize = @intCast(try output.length(io_mod.getIo()));
    try runtime.beginOutsidePrompt();
    try runtime.writeTerminalBytes("\nEnter a value: local-value\r\n");
    const after_prompt: usize = @intCast(try output.length(io_mod.getIo()));
    try runtime.restartBelow(layout, .{ .row = runtime.shell.shadow_vt.?.cursor_row, .col = 1 }, runtime.heldColors());
    runtime.unlock();
    try runtime.pushText("gamma line\n");
    try runtime.finish();

    const bytes = try io_mod.readFileToEnd(alloc, &output, 1 << 20);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes[before_prompt..after_prompt], outside_prompt_terminal_sequence) != null);
    const restarted = bytes[after_prompt..];
    try std.testing.expect(std.mem.find(u8, restarted, prepare_terminal_sequence) != null);
    try std.testing.expect(std.mem.find(u8, restarted, "gamma line") != null);
    try std.testing.expect(std.mem.find(u8, restarted, "alpha line") == null);
    try std.testing.expect(std.mem.find(u8, restarted, "𝒇x v") == null);
    try std.testing.expect(std.mem.find(u8, restarted, "Run /help") == null);
}

test "ask presentation neutralizes thinking row styling under no_color" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-nocolor-thinking.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        true,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 64,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    try std.testing.expect(try testShadowContains(alloc, &runtime, "• Working"));
    try runtime.finish();

    const bytes = try readTmpFile(alloc, tmp.dir, "ask-nocolor-thinking.log");
    defer alloc.free(bytes);
    // Neutral presentation emits no color SGR codes (38;/48;) for header or thinking row.
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[38;") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[48;") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[3J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1bc") == null);
}

test "an outside prompt holds the presentation lock until it ends" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-outside-lock.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    const layout = zeroFooterLayout(.{
        .rows = 20,
        .cols = 60,
        .content_bottom = 20,
        .divider_top_row = 20,
        .input_row = 20,
        .divider_bottom_row = 20,
        .hint_row = 20,
    });
    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        layout,
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    try runtime.beginOutsidePrompt();
    try std.testing.expect(!runtime.mutex.tryLock());
    var pushed = std.atomic.Value(bool).init(false);
    const worker = try std.Thread.spawn(.{}, pushFromWorker, .{ &runtime, &pushed });
    try std.testing.expect(!pushed.load(.seq_cst));
    runtime.unlock();
    worker.join();
    try std.testing.expect(pushed.load(.seq_cst));
    try std.testing.expect(runtime.mutex.tryLock());
    runtime.unlock();
}

test "a request prompt lets the run's pushes go on, and draws them below the prompt once it ends" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-request-prompt.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    const layout = zeroFooterLayout(.{
        .rows = 20,
        .cols = 60,
        .content_bottom = 20,
        .divider_top_row = 20,
        .input_row = 20,
        .divider_bottom_row = 20,
        .hint_row = 20,
    });
    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        layout,
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();
    try runtime.pushText("alpha line\n");

    try runtime.beginRequestPrompt();
    // The run's thread can take the lock while the prompt waits for its answer.
    try std.testing.expect(runtime.mutex.tryLock());
    runtime.unlock();
    try output.writeStreamingAll(io_mod.getIo(), "Approve? [y/N] \n");
    const after_prompt: usize = @intCast(try output.length(io_mod.getIo()));
    try runtime.pushText("gamma line\n");
    // Nothing is drawn over the open prompt.
    try std.testing.expectEqual(after_prompt, @as(usize, @intCast(try output.length(io_mod.getIo()))));
    runtime.endRequestPrompt();
    try runtime.finish();

    const bytes = try io_mod.readFileToEnd(alloc, &output, 1 << 20);
    defer alloc.free(bytes);
    const below = bytes[after_prompt..];
    try std.testing.expect(std.mem.find(u8, below, prepare_terminal_sequence) != null);
    try std.testing.expect(std.mem.find(u8, below, "gamma line") != null);
    try std.testing.expect(std.mem.find(u8, below, "alpha line") == null);
}

fn pushFromWorker(runtime: *Runtime, pushed: *std.atomic.Value(bool)) void {
    runtime.pushText("worker line\n") catch return;
    pushed.store(true, .seq_cst);
}

test "ask presentation maps closed TestPty EIO to TerminalHungUp and keeps open-file errors" {
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    var runtime = Runtime{
        .alloc = alloc,
        .shell = .{
            .stdout_file = slave,
            .sync_updates_enabled = false,
            .history_reset_uses_ris = false,
            .layout = zeroFooterLayout(.{
                .rows = 12,
                .cols = 64,
                .content_bottom = 12,
                .divider_top_row = 12,
                .input_row = 12,
                .divider_bottom_row = 12,
                .hint_row = 12,
            }),
            .notebook = .{ .transcript_release = .{ .policy = .append_only } },
        },
        .no_color = true,
    };
    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expectError(error.TerminalHungUp, runtime.writeTerminalBytes("abc"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "readonly.txt", .{ .read = true });
    defer file.close(io_mod.getIo());
    try std.testing.expect(!terminal_hangup.terminalGone(file.handle, error.InputOutput));
}
