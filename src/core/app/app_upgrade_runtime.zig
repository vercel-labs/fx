const std = @import("std");
const agents = @import("../agents/agents.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const auto_upgrade = @import("../upgrade/auto_upgrade.zig");
const types = @import("../shared/types.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const upgrade_helpers = @import("../upgrade/upgrade_helpers.zig");
const editor_state = @import("../input/editor_state.zig");
const paste_framing = @import("../input/paste_framing.zig");

pub const ApplyOutcome = enum {
    not_ready,
    unavailable,
    relaunch_requested,
    /// The relaunch waits for the running turns to stop between steps or end.
    waiting,
    /// A second Ctrl+G cancelled the waiting restart: the turns go on.
    restart_cancelled,
};

const CurrentExecutablePathFn = *const fn (
    ?*anyopaque,
    []u8,
) upgrade_helpers.ExecutablePathError![]const u8;

pub const Deps = struct {
    ctx: ?*anyopaque = null,
    current_executable_path: CurrentExecutablePathFn = currentExecutablePathDefault,
};

/// What Ctrl+G says while the relaunch waits, and the ways out of the wait.
/// A turn stops at its next step and goes on after the restart, unless it
/// cannot stop there, such as a turn on a provider other than the gateway,
/// which runs to its end (`orchestrator.zig` `canStopForRestart`).
const restart_waits_notice = "upgrade ready · restarts when the turn stops · ctrl+g cancel · esc esc stop turn · /quit skip";
const restart_cancelled_notice = "restart cancelled; Ctrl+G restarts for the upgrade later";
const restart_releasing_notice = "fx is restarting for the upgrade now";
/// What Ctrl+G says when stopping now would lose or cut off work.
const restart_when_idle_notice = "upgrade ready · restarts when idle · ctrl+g cancel · /quit skip";

/// Whether `App` can stop running turns between steps for the restart.
/// Without it, Ctrl+G still refuses while a response streams.
/// A host that never upgrades itself, such as the browser terminal, has no restart to wait for.
fn supportsYield(comptime App: type) bool {
    return runtime_profile.allows(App, .auto_upgrade) and @hasDecl(App, "anyTurnRunning") and @hasDecl(App, "requestTurnYields") and
        @hasDecl(App, "anyTurnUnheld") and @hasDecl(App, "releaseTurnYields") and @hasDecl(App, "cancelTurnYields") and
        @hasDecl(App, "cancelResumeHandoffForUpgrade") and
        @hasField(App, "upgrader") and @hasField(@FieldType(App, "upgrader"), "restart");
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        pub fn applyReadyUpgrade(app: *App, agent: *AppAgent) !void {
            _ = try applyReadyUpgradeWithDeps(app, agent, .{});
        }

        pub fn collectUpgradeFacts(app: *App) void {
            finishWaitingRestart(app);
            if (!autoUpgradeEnabled(app)) return;

            if (comptime @hasField(App, "upgrader")) {
                if (comptime @hasDecl(@TypeOf(app.upgrader), "takeRenderDirty")) {
                    if (app.upgrader.takeRenderDirty()) requestFooterRender(app);
                }
            }
        }

        /// Restarts for the upgrade Ctrl+G asked for, in two ticks: once every
        /// turn holds at its step boundary or has ended, and nothing typed would
        /// be lost, the held turns are let go; once none runs, fx exits
        /// (`tests/tla/recovery/RestartWait.tla` Release, Exit).
        fn finishWaitingRestart(app: *App) void {
            if (comptime !supportsYield(App)) return;
            switch (app.upgrader.restart) {
                .none => return,
                .waiting => {
                    if (app.anyTurnUnheld() or draftPending(app)) return;
                    app.releaseTurnYields();
                    app.upgrader.restart = .releasing;
                    debug_trace.logf("upgrade", "event=restart_releases_held_turns", .{});
                },
                .releasing => {},
                .when_idle => if (!idleForRestart(app)) return,
            }
            if (app.anyTurnRunning() or draftPending(app)) return;
            if (terminalInputWaiting(app)) {
                debug_trace.logf("upgrade", "event=restart_waits_for_typed_input", .{});
                return;
            }
            if (app.upgrader.restart == .when_idle and !handOffForIdleRestart(app)) return;
            app.upgrader.restart = .none;
            if (comptime @hasDecl(App, "logHeldWorkForRestart")) app.logHeldWorkForRestart();
            debug_trace.logf("upgrade", "event=restart_after_yield", .{});
            if (comptime @hasField(App, "should_exit")) app.should_exit = true;
            requestFooterRender(app);
        }

        /// A prompt sent while the restart waits goes out at once, so a
        /// pending restart never holds it: the held turns go on, and fx
        /// restarts at the next idle moment (`finishWaitingRestart`) with the
        /// relaunch and handoffs Ctrl+G prepared. Returns false only once the
        /// held turns were let go, since they stopped for the relaunch
        /// (`tests/tla/recovery/RestartWait.tla` Submit).
        pub fn restartWhenIdleForPrompt(app: *App) bool {
            switch (app.upgrader.restart) {
                .none, .when_idle => return true,
                .releasing => return false,
                .waiting => {
                    if (comptime @hasDecl(App, "cancelTurnYields")) app.cancelTurnYields();
                    app.upgrader.restart = .when_idle;
                    debug_trace.logf("upgrade", "event=restart_waits_for_idle reason=prompt_sent", .{});
                    requestFooterRender(app);
                    return true;
                },
            }
        }

        /// Whether keys the person typed wait to be read. The exit puts the
        /// terminal back with a flush that drops unread input, so the restart
        /// waits a tick and the loop reads them first: as a draft or a sent
        /// prompt, they then hold the restart as any other does.
        fn terminalInputWaiting(app: *App) bool {
            if (comptime !@hasField(App, "terminal")) return false;
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (app.terminal_input_runtime.hasPendingTerminalInput()) return true;
            }
            const state = app.terminal.pollInput(0) catch |err| {
                debug_trace.logf("upgrade", "event=restart_input_poll_failed err={s}", .{@errorName(err)});
                return false;
            };
            return state.readable;
        }

        /// Whether a restart that waits for idle can run now: nothing is
        /// left that it would lose or cut off.
        fn idleForRestart(app: *App) bool {
            return !restartBlocked(app, agents.screenAgentOf(app));
        }

        /// Whether a restart now would lose or cut off something: queued or
        /// typed work, an answer an agent waits for, or a view that is open
        /// (`upgradeUnavailableNotice`, `needsUserElsewhere`,
        /// `queuedWorkElsewhere`).
        fn restartBlocked(app: *App, agent: *AppAgent) bool {
            if (upgradeUnavailableNotice(app, agent) != null) return true;
            var name_buf: [32]u8 = undefined;
            if (comptime @hasDecl(App, "needsUserElsewhere")) {
                if (app.needsUserElsewhere(&name_buf) != null) return true;
            }
            if (comptime @hasDecl(App, "queuedWorkElsewhere")) {
                if (app.queuedWorkElsewhere(&name_buf) != null) return true;
            }
            return false;
        }

        /// Writes why a host that cannot wait for its turns refuses Ctrl+G
        /// now, and returns whether it refused.
        fn writeRefusal(app: *App, agent: *AppAgent) !bool {
            if (upgradeUnavailableNotice(app, agent)) |notice| {
                try writeUpgradeNotice(app, .neutral, notice);
                return true;
            }
            if (comptime @hasDecl(App, "needsUserElsewhere")) {
                var name_buf: [32]u8 = undefined;
                if (app.needsUserElsewhere(&name_buf)) |busy| {
                    const notice = try app.alloc.print("upgrade is unavailable while {s} {s}", .{ busy.name, busyPhrase(busy.doing) });
                    defer app.alloc.free(notice);
                    try writeUpgradeNotice(app, .neutral, notice);
                    return true;
                }
            }
            if (comptime @hasDecl(App, "queuedWorkElsewhere")) {
                var queue_name_buf: [32]u8 = undefined;
                if (app.queuedWorkElsewhere(&queue_name_buf)) |name| {
                    const notice = try app.alloc.print("upgrade unavailable · {s} has queued prompts", .{name});
                    defer app.alloc.free(notice);
                    try writeUpgradeNotice(app, .neutral, notice);
                    return true;
                }
            }
            return false;
        }

        /// Keeps the resume handoff Ctrl+G asked for while some agent still
        /// holds it. What ran while the restart waited for idle can have
        /// closed that session (`/new`, `/resume`), which drops the handoff;
        /// then the agent on screen is asked again, as Ctrl+G does. When it
        /// cannot hand off, the restart is cancelled with a notice rather than
        /// relaunching without one.
        fn handOffForIdleRestart(app: *App) bool {
            if (anyAgentHoldsUpgradeHandoff(app)) return true;
            const agent = agents.screenAgentOf(app);
            app.prepareResumeHandoffForUpgrade(agent) catch |err| {
                app.upgrader.cancelRestart();
                debug_trace.logf("upgrade", "event=restart_cancelled reason=handoff_unavailable err={s}", .{@errorName(err)});
                const notice = app.alloc.print(
                    "restart for the upgrade cancelled because this conversation is not safely resumable: {s}; press Ctrl+G to try again",
                    .{@errorName(err)},
                ) catch return false;
                defer app.alloc.free(notice);
                // The notice only explains the cancel; the restart is already off.
                writeUpgradeNotice(app, .@"error", notice) catch |notice_err| {
                    debug_trace.logf("upgrade", "event=notice_unavailable err={s}", .{@errorName(notice_err)});
                };
                return false;
            };
            app.requestResumeHandoffForUpgrade(agent);
            return true;
        }

        fn anyAgentHoldsUpgradeHandoff(app: *App) bool {
            if (holdsUpgradeHandoff(&app.main_agent)) return true;
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (holdsUpgradeHandoff(&child.agent)) return true;
                }
            }
            return false;
        }

        /// Whether `agent` holds the handoff an upgrade asked for
        /// (`requestResumeHandoffForUpgrade`). The test app keeps it as a flag.
        fn holdsUpgradeHandoff(agent: *const AppAgent) bool {
            if (comptime @hasField(AppAgent, "session_persistence")) {
                return agent.session_persistence.resume_handoff_intent == .upgrade_requested;
            }
            if (comptime @hasField(AppAgent, "upgrade_handoff")) return agent.upgrade_handoff;
            return false;
        }

        /// What the composer holds that exiting would lose, as the notice
        /// that names it, or null: a paste, typed text, images, or a prompt
        /// sent but not yet started. Ctrl+G then waits for idle
        /// (`restartBlocked`), and a waiting restart holds its exit while one
        /// is there (`draftPending`).
        fn draftNotice(app: *App, agent: *AppAgent) ?[]const u8 {
            if (comptime @hasField(App, "input_runtime")) {
                if (app.input_runtime.paste.active()) return "finish the paste before upgrading";
                if (app.input_runtime.edit_state.input.items.len > 0) return "submit or clear the current prompt before upgrading";
            }
            if (comptime agents.hasAgentField(App, "pending_images")) {
                if (agent.pending_images.items.len > 0) return "submit or clear pending images before upgrading";
            }
            // The worker holds its queue while it yields, so a sent prompt
            // that has not started would wait there until fx exits.
            if (submissionPending(app)) return "upgrade is unavailable while a sent prompt waits to go out";
            return null;
        }

        /// Whether the composer holds something exiting would lose
        /// (`draftNotice`), which holds every restart's exit.
        fn draftPending(app: *App) bool {
            return draftNotice(app, agents.screenAgentOf(app)) != null;
        }

        /// A prompt sent but not yet started by its agent's worker, on main,
        /// another instance, or a subagent whose screen took it
        /// (`submission.pending`, every phase): it waits for a frame, for
        /// sign-in, or for the worker to take it, and lives only in memory
        /// until then.
        fn submissionPending(app: *App) bool {
            if (comptime !agents.hasAgentField(App, "submission")) return false;
            if (app.main_agent.submission.pending != null) return true;
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.submission.pending != null) return true;
                }
            }
            return false;
        }

        pub fn applyReadyUpgradeWithDeps(
            app: *App,
            agent: *AppAgent,
            deps: Deps,
        ) !ApplyOutcome {
            // A host that never upgrades itself, such as the browser
            // terminal, says so at once: nothing after this runs there.
            if (comptime !runtime_profile.allows(App, .auto_upgrade)) {
                try writeUpgradeNotice(app, .neutral, "auto-upgrade is disabled");
                return .not_ready;
            }
            // A second Ctrl+G while the restart waits, for its turns or for
            // idle, cancels it. Once the held turns are let go, the restart
            // is under way.
            if (comptime supportsYield(App)) {
                switch (app.upgrader.restart) {
                    .none => {},
                    .waiting, .when_idle => {
                        try cancelWaitingRestart(app);
                        return .restart_cancelled;
                    },
                    .releasing => {
                        try writeUpgradeNotice(app, .neutral, restart_releasing_notice);
                        return .waiting;
                    },
                }
            }
            // A host that cannot wait for its turns refuses while a restart
            // would lose or cut off work. A host that can never refuses: the
            // restart waits for the next idle moment instead (below).
            if (comptime !supportsYield(App)) {
                if (try writeRefusal(app, agent)) return .unavailable;
            }

            if (!autoUpgradeEnabled(app)) {
                try writeUpgradeNotice(app, .neutral, "auto-upgrade is disabled");
                return .not_ready;
            }

            if (comptime @hasField(App, "upgrader")) {
                if (app.upgrader.getState() != auto_upgrade.State.ready) {
                    try writeUpgradeNotice(app, .neutral, "no installed upgrade is ready");
                    return .not_ready;
                }
            }

            app.prepareResumeHandoffForUpgrade(agent) catch |err| {
                const notice = try app.alloc.print(
                    "upgrade paused because this conversation is not safely resumable: {s}; run `fx doctor` for recovery guidance",
                    .{@errorName(err)},
                );
                defer app.alloc.free(notice);
                try writeUpgradeNotice(app, .@"error", notice);
                return .unavailable;
            };

            var executable_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const executable_path = deps.current_executable_path(
                deps.ctx,
                &executable_buf,
            ) catch |err| {
                const notice = try app.alloc.print(
                    "upgrade installed, but the executable path could not be resolved: {s}; restart fx manually",
                    .{@errorName(err)},
                );
                defer app.alloc.free(notice);
                try writeUpgradeNotice(app, .@"error", notice);
                return .unavailable;
            };

            app.requestUpgradeRelaunch(executable_path) catch |err| {
                const notice = try app.alloc.print(
                    "upgrade installed, but relaunch could not be prepared: {s}; restart fx manually",
                    .{@errorName(err)},
                );
                defer app.alloc.free(notice);
                try writeUpgradeNotice(app, .@"error", notice);
                return .unavailable;
            };
            app.requestResumeHandoffForUpgrade(agent);
            // Everything that can fail is done. A running turn stops at its
            // next step boundary and holds there, saved so the relaunched fx
            // continues it (`tests/tla/recovery/Resume.tla` Upgrade, Hold,
            // Relaunch), and fx exits once every turn holds or ends
            // (`collectUpgradeFacts`).
            if (comptime supportsYield(App)) {
                // Queued prompts, a draft, a sent prompt, an open question or
                // approval, or an open view would be lost or cut off by
                // stopping now, so the turns go on and fx restarts once none
                // is left (`finishWaitingRestart`).
                if (restartBlocked(app, agent)) {
                    app.upgrader.restart = .when_idle;
                    debug_trace.logf("upgrade", "event=restart_waits_for_idle reason=busy", .{});
                    try writeUpgradeNotice(app, .neutral, restart_when_idle_notice);
                    return .waiting;
                }
                if (app.anyTurnRunning()) {
                    app.requestTurnYields();
                    app.upgrader.restart = .waiting;
                    debug_trace.logf("upgrade", "event=restart_waits_for_turns", .{});
                    try writeUpgradeNotice(app, .neutral, restart_waits_notice);
                    return .waiting;
                }
            }
            if (comptime @hasField(App, "should_exit")) app.should_exit = true;
            return .relaunch_requested;
        }

        /// A second Ctrl+G while the restart waits: the held turns go on, queued
        /// work flows again, the relaunch Ctrl+G prepared is dropped, and a later
        /// exit is a plain one (`tests/tla/recovery/Resume.tla` CancelRestart).
        fn cancelWaitingRestart(app: *App) !void {
            app.upgrader.cancelRestart();
            app.cancelTurnYields();
            cancelUpgradeHandoffs(app);
            debug_trace.logf("upgrade", "event=restart_cancelled", .{});
            try writeUpgradeNotice(app, .neutral, restart_cancelled_notice);
        }

        /// Ctrl+G asked the agent on screen, which can be a subagent, for a
        /// resume handoff, and that agent may no longer be on screen, so every
        /// agent drops the handoff the restart asked for. A subagent's left in
        /// place would move to its instance at a later exit (`liftResumeIntent`).
        fn cancelUpgradeHandoffs(app: *App) void {
            app.cancelResumeHandoffForUpgrade(&app.main_agent);
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| app.cancelResumeHandoffForUpgrade(&child.agent);
            }
        }

        fn busyPhrase(doing: app_agents_runtime.Busiest) []const u8 {
            return switch (doing) {
                .needs_approval => "needs approval",
                .has_question => "has a question",
                .needs_you => "needs you",
                // `needsUserElsewhere` never names a working or idle agent.
                .working, .idle => unreachable,
            };
        }

        fn upgradeUnavailableNotice(app: *App, agent: *AppAgent) ?[]const u8 {
            // A host that stops turns between steps waits for them instead.
            if (comptime agents.hasAgentField(App, "stream") and !supportsYield(App)) {
                if (agent.stream.active) return "upgrade is unavailable until the response finishes";
            }
            if (comptime agents.hasAgentField(App, "worker")) {
                if (comptime @hasDecl(@TypeOf(agent.worker), "queuedPromptCount")) {
                    if (agent.worker.queuedPromptCount() > 0) {
                        return "upgrade is unavailable while prompts are queued";
                    }
                }
            }
            if (comptime agents.hasAgentField(App, "question_prompt")) {
                if (agent.question_prompt.isActive()) return "upgrade is unavailable while a question is open";
            }
            if (comptime agents.hasAgentField(App, "approval_prompt")) {
                if (agent.approval_prompt.isActive()) return "upgrade is unavailable while an approval is open";
            }
            if (comptime @hasField(App, "auth") and
                @hasDecl(@TypeOf(app.auth), "apiKeyEntryActive"))
            {
                if (app.auth.apiKeyEntryActive()) return "upgrade is unavailable during API key entry";
            }
            if (comptime @hasField(App, "subagents")) {
                if (app.subagents.isViewActive()) return "close the subagent view before upgrading";
            }
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (agent.session_persistence.session_picker.active) return "close the session picker before upgrading";
            }
            if (comptime @hasField(App, "terminal")) {
                if (app.terminal.fullTranscriptScreenActive()) return "close the transcript view before upgrading";
            }
            if (draftNotice(app, agent)) |notice| return notice;
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (app.terminal_input_runtime.hasPendingTerminalAction()) return "finish the key sequence before upgrading";
            }
            return null;
        }

        fn autoUpgradeEnabled(app: *const App) bool {
            if (comptime @hasField(App, "auto_upgrade_enabled")) {
                return app.auto_upgrade_enabled;
            }
            return true;
        }

        fn writeUpgradeNotice(app: *App, tone: types.NoticeTone, body: []const u8) !void {
            try app.writeDomainNotice(.{
                .topic = "upgrade",
                .tone = tone,
                .body = body,
            }, true);
            requestFooterRender(app);
        }

        fn requestFooterRender(app: *App) void {
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }
    };
}

fn currentExecutablePathDefault(
    _: ?*anyopaque,
    executable_buf: []u8,
) upgrade_helpers.ExecutablePathError![]const u8 {
    return upgrade_helpers.currentExecutablePath(executable_buf);
}

const TestUpgrader = struct {
    state: auto_upgrade.State = .idle,
    stop_count: usize = 0,
    render_dirty: bool = false,
    restart: auto_upgrade.RestartWait = .none,
    cancel_count: usize = 0,

    fn getState(self: *TestUpgrader) auto_upgrade.State {
        return self.state;
    }

    fn stop(self: *TestUpgrader) void {
        self.stop_count += 1;
    }

    fn cancelRestart(self: *TestUpgrader) void {
        self.cancel_count += 1;
        self.restart = .none;
    }

    pub fn takeRenderDirty(self: *TestUpgrader) bool {
        const dirty = self.render_dirty;
        self.render_dirty = false;
        return dirty;
    }
};

const TestWorker = struct {
    queued_count: usize = 0,
    shutdown_count: usize = 0,

    pub fn queuedPromptCount(self: *const TestWorker) usize {
        return self.queued_count;
    }

    fn requestShutdown(self: *TestWorker) void {
        self.shutdown_count += 1;
    }
};

const TestInputRuntime = struct {
    edit_state: editor_state.State = .{},
    paste: paste_framing.State = .{},
};

const TestTerminalInputRuntime = struct {
    terminal_action_pending: bool = false,
    input_pending: bool = false,

    fn hasPendingTerminalAction(self: *const TestTerminalInputRuntime) bool {
        return self.terminal_action_pending;
    }

    fn hasPendingTerminalInput(self: *const TestTerminalInputRuntime) bool {
        return self.input_pending;
    }
};

const TestTerminal = struct {
    readable: bool = false,

    fn pollInput(self: TestTerminal, _: i32) !struct { readable: bool } {
        return .{ .readable = self.readable };
    }

    fn fullTranscriptScreenActive(_: TestTerminal) bool {
        return false;
    }
};

const TestRenderRequests = struct {
    footer_count: usize = 0,

    fn request(self: *TestRenderRequests, reason: anytype) void {
        if (reason == .footer) self.footer_count += 1;
    }
};

const TestShell = struct {
    render_requests: TestRenderRequests = .{},
};

const TestAgent = struct {
    worker: TestWorker = .{},
    stream: struct { active: bool = false } = .{},
    submission: struct { pending: ?u8 = null } = .{},
    role: enum { instance, subagent } = .instance,
    /// Whether this agent holds the resume handoff an upgrade asked for.
    upgrade_handoff: bool = false,
};

const TestChild = struct {
    agent: TestAgent = .{},
};

const TestApp = struct {
    alloc: std.mem.Allocator,
    auto_upgrade_enabled: bool = true,
    upgrader: TestUpgrader = .{},
    main_agent: TestAgent = .{},
    child_agents: std.ArrayList(*TestChild) = .empty,
    input_runtime: TestInputRuntime = .{},
    terminal_input_runtime: TestTerminalInputRuntime = .{},
    terminal: TestTerminal = .{},
    shell: TestShell = .{},
    should_exit: bool = false,
    session_id: ?[]const u8 = "session-123",
    notices: std.ArrayList(u8) = .empty,
    prepare_count: usize = 0,
    request_handoff_count: usize = 0,
    relaunch_path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    relaunch_path_len: usize = 0,
    prepare_error: ?anyerror = null,
    relaunch_error: ?error{NameTooLong} = null,
    needs_user_elsewhere: ?app_agents_runtime.BusyAgent = null,
    queued_elsewhere: ?[]const u8 = null,
    turn_running: bool = false,
    yield_request_count: usize = 0,
    held_work_logs: usize = 0,
    turn_held: bool = false,
    release_count: usize = 0,
    cancel_yield_count: usize = 0,
    cancel_handoff_count: usize = 0,

    fn deinit(self: *TestApp) void {
        self.input_runtime.edit_state.deinit(self.alloc);
        self.notices.deinit(self.alloc);
        self.child_agents.deinit(self.alloc);
    }

    fn prepareResumeHandoffForUpgrade(self: *TestApp, _: anytype) !void {
        self.prepare_count += 1;
        if (self.session_id == null) return error.SessionPersistenceUnavailable;
        if (self.prepare_error) |err| return err;
    }

    fn requestUpgradeRelaunch(self: *TestApp, executable_path: []const u8) !void {
        if (self.relaunch_error) |err| return err;
        if (executable_path.len > self.relaunch_path.len) return error.NameTooLong;
        @memcpy(self.relaunch_path[0..executable_path.len], executable_path);
        self.relaunch_path_len = executable_path.len;
    }

    fn requestResumeHandoffForUpgrade(self: *TestApp, asked: *TestAgent) void {
        self.request_handoff_count += 1;
        asked.upgrade_handoff = true;
    }

    pub fn needsUserElsewhere(self: *TestApp, _: []u8) ?app_agents_runtime.BusyAgent {
        return self.needs_user_elsewhere;
    }

    pub fn queuedWorkElsewhere(self: *TestApp, _: []u8) ?[]const u8 {
        return self.queued_elsewhere;
    }

    pub fn anyTurnRunning(self: *TestApp) bool {
        return self.turn_running;
    }

    pub fn requestTurnYields(self: *TestApp) void {
        self.yield_request_count += 1;
    }

    pub fn anyTurnUnheld(self: *TestApp) bool {
        return self.turn_running and !self.turn_held;
    }

    pub fn releaseTurnYields(self: *TestApp) void {
        self.release_count += 1;
    }

    pub fn cancelTurnYields(self: *TestApp) void {
        self.cancel_yield_count += 1;
    }

    pub fn cancelResumeHandoffForUpgrade(self: *TestApp, asked: *TestAgent) void {
        self.cancel_handoff_count += 1;
        asked.upgrade_handoff = false;
    }

    pub fn logHeldWorkForRestart(self: *TestApp) void {
        self.held_work_logs += 1;
    }

    fn writeDomainNotice(self: *TestApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

/// An app that cannot stop its turns between steps: it has no restart wait,
/// so Ctrl+G still refuses while a response streams.
const StreamOnlyApp = struct {
    alloc: std.mem.Allocator,
    main_agent: struct {
        stream: struct { active: bool = false } = .{},
    } = .{},
    notices: std.ArrayList(u8) = .empty,

    fn prepareResumeHandoffForUpgrade(_: *StreamOnlyApp, _: anytype) !void {}
    fn requestUpgradeRelaunch(_: *StreamOnlyApp, _: []const u8) !void {}
    fn requestResumeHandoffForUpgrade(_: *StreamOnlyApp, _: anytype) void {}

    fn writeDomainNotice(self: *StreamOnlyApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: *StreamOnlyApp) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const TestDepsState = struct {
    path_count: usize = 0,
    path_error: ?upgrade_helpers.ExecutablePathError = null,

    fn deps(self: *TestDepsState) Deps {
        return .{
            .ctx = self,
            .current_executable_path = currentExecutablePathForTest,
        };
    }
};

fn currentExecutablePathForTest(
    ctx: ?*anyopaque,
    executable_buf: []u8,
) upgrade_helpers.ExecutablePathError![]const u8 {
    const state: *TestDepsState = @ptrCast(@alignCast(ctx.?));
    state.path_count += 1;
    if (state.path_error) |err| return err;
    const executable_path = "/tmp/fx-upgraded";
    if (executable_path.len > executable_buf.len) return error.PathTooLong;
    @memcpy(executable_buf[0..executable_path.len], executable_path);
    return executable_buf[0..executable_path.len];
}

test "app_upgrade_runtime waits for idle while another agent needs the user, and never refuses" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.needs_user_elsewhere = .{ .name = "reviewer", .doing = .needs_approval };
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());

    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
    try std.testing.expectEqual(@as(usize, 1), app.request_handoff_count);

    // The approval is still open: fx waits.
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    // It is answered: fx restarts.
    app.needs_user_elsewhere = null;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime lets queued prompts elsewhere run before the restart, and never refuses" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    // A turn runs, but stopping it would drop the queue, so it is not asked
    // to yield.
    app.turn_running = true;
    app.queued_elsewhere = "fx 2";
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());

    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 0), app.yield_request_count);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "unavailable") == null);

    // The queue runs, then the turn ends: fx restarts.
    app.queued_elsewhere = null;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    app.turn_running = false;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(@as(usize, 0), app.release_count);
}

test "app_upgrade_runtime validates then requests normal relaunch handoff" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());

    try std.testing.expectEqual(ApplyOutcome.relaunch_requested, outcome);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
    try std.testing.expectEqual(@as(usize, 1), deps_state.path_count);
    try std.testing.expectEqualStrings(
        "/tmp/fx-upgraded",
        app.relaunch_path[0..app.relaunch_path_len],
    );
    try std.testing.expectEqual(@as(usize, 1), app.request_handoff_count);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime keeps running when the executable path is unavailable" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    var deps_state = TestDepsState{ .path_error = error.SelfExeNotFound };

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(
        &app,
        (&app).agent(),
        deps_state.deps(),
    );

    try std.testing.expectEqual(ApplyOutcome.unavailable, outcome);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
    try std.testing.expectEqual(@as(usize, 1), deps_state.path_count);
    try std.testing.expectEqual(@as(usize, 0), app.relaunch_path_len);
    try std.testing.expectEqual(@as(usize, 0), app.request_handoff_count);
    try std.testing.expect(!app.should_exit);
    try std.testing.expect(std.mem.find(
        u8,
        app.notices.items,
        "executable path could not be resolved: SelfExeNotFound",
    ) != null);
}

test "app_upgrade_runtime keeps running when relaunch preparation fails" {
    var app = TestApp{
        .alloc = std.testing.allocator,
        .relaunch_error = error.NameTooLong,
    };
    defer app.deinit();
    app.upgrader.state = .ready;
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());

    try std.testing.expectEqual(ApplyOutcome.unavailable, outcome);
    try std.testing.expectEqual(@as(usize, 1), deps_state.path_count);
    try std.testing.expectEqual(@as(usize, 0), app.request_handoff_count);
    try std.testing.expect(!app.should_exit);
    try std.testing.expect(std.mem.find(
        u8,
        app.notices.items,
        "relaunch could not be prepared: NameTooLong",
    ) != null);
}

test "app_upgrade_runtime keeps the app alive when the resume boundary is invalid" {
    var app = TestApp{
        .alloc = std.testing.allocator,
        .prepare_error = error.InvalidSessionFormat,
    };
    defer app.deinit();
    app.upgrader.state = .ready;
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(
        &app,
        (&app).agent(),
        deps_state.deps(),
    );

    try std.testing.expectEqual(ApplyOutcome.unavailable, outcome);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
    try std.testing.expectEqual(@as(usize, 0), deps_state.path_count);
    try std.testing.expectEqual(@as(usize, 0), app.request_handoff_count);
    try std.testing.expect(!app.should_exit);
    try std.testing.expect(std.mem.find(
        u8,
        app.notices.items,
        "not safely resumable: InvalidSessionFormat",
    ) != null);
}

test "app_upgrade_runtime consumes upgrade render facts" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.upgrader.render_dirty = true;

    Runtime(TestApp).collectUpgradeFacts(&app);

    try std.testing.expectEqual(@as(usize, 1), app.shell.render_requests.footer_count);

    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.render_requests.footer_count);
}

test "app_upgrade_runtime skips upgrade render facts when disabled" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.auto_upgrade_enabled = false;
    app.upgrader.render_dirty = true;

    Runtime(TestApp).collectUpgradeFacts(&app);

    try std.testing.expectEqual(@as(usize, 0), app.shell.render_requests.footer_count);
}

test "app_upgrade_runtime rejects ctrl+g while upgrade is not ready" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());

    try std.testing.expectEqual(ApplyOutcome.not_ready, outcome);
    try std.testing.expectEqual(@as(usize, 0), deps_state.path_count);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "no installed upgrade is ready") != null);
}

test "app_upgrade_runtime requires an active session before reload" {
    var app = TestApp{ .alloc = std.testing.allocator, .session_id = null };
    defer app.deinit();
    app.upgrader.state = .ready;
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());

    try std.testing.expectEqual(ApplyOutcome.unavailable, outcome);
    try std.testing.expectEqual(@as(usize, 0), deps_state.path_count);
    try std.testing.expect(std.mem.find(
        u8,
        app.notices.items,
        "SessionPersistenceUnavailable",
    ) != null);
}

test "app_upgrade_runtime waits for a draft to be sent or cleared before the restart, and never refuses" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    try app.input_runtime.edit_state.input.appendSlice(std.testing.allocator, "draft prompt");
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "current prompt") == null);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    app.input_runtime.edit_state.input.clearRetainingCapacity();
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime still refuses while a response streams in an app that cannot stop turns between steps" {
    var stream_app = StreamOnlyApp{ .alloc = std.testing.allocator };
    defer stream_app.notices.deinit(std.testing.allocator);
    stream_app.agent().stream.active = true;
    var stream_deps = TestDepsState{};

    const stream_outcome = try Runtime(StreamOnlyApp).applyReadyUpgradeWithDeps(&stream_app, (&stream_app).agent(), stream_deps.deps());
    try std.testing.expectEqual(ApplyOutcome.unavailable, stream_outcome);
    try std.testing.expectEqual(@as(usize, 0), stream_deps.path_count);
    try std.testing.expect(std.mem.find(u8, stream_app.notices.items, "response finishes") != null);
}

const NoUpgradeUpgrader = struct {
    state: auto_upgrade.State = .ready,
    restart: auto_upgrade.RestartWait = .none,

    fn getState(self: *NoUpgradeUpgrader) auto_upgrade.State {
        return self.state;
    }
};

/// A host that never upgrades itself, such as the browser terminal. A turn
/// can run on it, but nothing restarts the host, so it asks no turn to stop.
const NoUpgradeHostApp = struct {
    pub const host_profile = runtime_profile.wasm;

    alloc: std.mem.Allocator,
    main_agent: struct {} = .{},
    upgrader: NoUpgradeUpgrader = .{},
    notices: std.ArrayList(u8) = .empty,
    turn_running: bool = false,
    yield_request_count: usize = 0,

    pub fn anyTurnRunning(self: *NoUpgradeHostApp) bool {
        return self.turn_running;
    }

    pub fn requestTurnYields(self: *NoUpgradeHostApp) void {
        self.yield_request_count += 1;
    }

    fn prepareResumeHandoffForUpgrade(_: *NoUpgradeHostApp, _: anytype) !void {}
    fn requestUpgradeRelaunch(_: *NoUpgradeHostApp, _: []const u8) !void {}
    fn requestResumeHandoffForUpgrade(_: *NoUpgradeHostApp, _: anytype) void {}

    fn writeDomainNotice(self: *NoUpgradeHostApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: *NoUpgradeHostApp) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "app_upgrade_runtime on a host that never upgrades itself says so and asks no turn to stop" {
    var app = NoUpgradeHostApp{ .alloc = std.testing.allocator };
    defer app.notices.deinit(std.testing.allocator);
    app.turn_running = true;
    var deps_state = TestDepsState{};

    const outcome = try Runtime(NoUpgradeHostApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.not_ready, outcome);
    try std.testing.expectEqualStrings("auto-upgrade is disabled", app.notices.items);
    try std.testing.expectEqual(@as(usize, 0), app.yield_request_count);
    try std.testing.expectEqual(auto_upgrade.RestartWait.none, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 0), deps_state.path_count);
}

test "app_upgrade_runtime asks running turns to yield and exits once they stop" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    // A response on screen no longer refuses the upgrade.
    app.agent().stream.active = true;
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(@as(usize, 1), app.yield_request_count);
    try std.testing.expectEqual(auto_upgrade.RestartWait.waiting, app.upgrader.restart);
    try std.testing.expect(!app.should_exit);
    // Everything that can fail ran before any turn stopped.
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
    try std.testing.expectEqual(@as(usize, 1), deps_state.path_count);
    try std.testing.expectEqualStrings("/tmp/fx-upgraded", app.relaunch_path[0..app.relaunch_path_len]);
    try std.testing.expectEqual(@as(usize, 1), app.request_handoff_count);

    // While a turn runs, the tick waits.
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    // The turn stops and holds for the restart. A draft typed meanwhile holds the release.
    app.turn_held = true;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "draft");
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 0), app.release_count);
    try std.testing.expect(!app.should_exit);
    app.input_runtime.edit_state.input.clearRetainingCapacity();

    // The draft is gone: the held turn is let go, and fx waits for it to return.
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 1), app.release_count);
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);
    try std.testing.expect(!app.should_exit);

    // The held turn returned.
    app.turn_running = false;
    app.turn_held = false;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(auto_upgrade.RestartWait.none, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 1), app.held_work_logs);
}

test "app_upgrade_runtime holds the restart while a sent prompt waits for sign-in" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    app.main_agent.stream.active = true;
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);

    // The turn stopped, but a prompt sent while sign-in is pending holds the exit.
    app.turn_running = false;
    app.main_agent.submission.pending = 1;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    app.main_agent.submission.pending = null;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime waits for a sent prompt to go out before the restart, and never refuses" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.main_agent.submission.pending = 1;
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "unavailable") == null);
    try std.testing.expectEqual(@as(usize, 0), app.yield_request_count);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    // Once the prompt has gone out and nothing runs, fx restarts.
    app.main_agent.submission.pending = null;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime refuses while a prompt sent on a subagent's screen waits to go out" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    var subagent = TestChild{ .agent = .{ .role = .subagent } };
    try app.child_agents.append(app.alloc, &subagent);
    app.upgrader.state = .ready;
    subagent.agent.submission.pending = 1;
    var deps_state = TestDepsState{};

    // The prompt lives only in memory until the subagent's worker takes it,
    // so a restart now would lose it.
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.unavailable, outcome);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "while a sent prompt waits to go out") != null);
    try std.testing.expect(!app.should_exit);

    subagent.agent.submission.pending = null;
    const again = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.relaunch_requested, again);
}

test "app_upgrade_runtime says the restart notice while a turn runs" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqualStrings(restart_waits_notice, app.notices.items);
}

test "app_upgrade_runtime cancels the waiting restart on a second Ctrl+G" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};

    const first = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, first);

    const second = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.restart_cancelled, second);
    try std.testing.expectEqual(auto_upgrade.RestartWait.none, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 1), app.upgrader.cancel_count);
    try std.testing.expectEqual(@as(usize, 1), app.cancel_yield_count);
    try std.testing.expectEqual(@as(usize, 1), app.cancel_handoff_count);
    try std.testing.expect(std.mem.endsWith(u8, app.notices.items, restart_cancelled_notice));

    // With the restart cancelled, a turn that holds releases nothing and fx stays.
    app.turn_held = true;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 0), app.release_count);
    try std.testing.expect(!app.should_exit);

    const third = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, third);
    try std.testing.expectEqual(@as(usize, 2), app.yield_request_count);
}

test "app_upgrade_runtime cancel takes back the resume handoff Ctrl+G asked of a subagent on screen" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    var instance = TestChild{};
    var subagent = TestChild{ .agent = .{ .role = .subagent } };
    try app.child_agents.appendSlice(app.alloc, &.{ &instance, &subagent });
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};

    // Ctrl+G on the subagent's screen asks that subagent for the handoff.
    const first = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, &subagent.agent, deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, first);
    try std.testing.expect(subagent.agent.upgrade_handoff);

    // The second Ctrl+G comes from main's screen.
    const second = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, &app.main_agent, deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.restart_cancelled, second);
    try std.testing.expect(!subagent.agent.upgrade_handoff);
    try std.testing.expect(!instance.agent.upgrade_handoff);
    try std.testing.expect(!app.main_agent.upgrade_handoff);
}

test "app_upgrade_runtime says the restart is under way once the held turns are let go" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};

    const waiting = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, waiting);

    app.turn_held = true;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);

    const again = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, again);
    try std.testing.expect(std.mem.endsWith(u8, app.notices.items, restart_releasing_notice));
    try std.testing.expectEqual(@as(usize, 0), app.upgrader.cancel_count);
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);
}

test "app_upgrade_runtime names the ways out of the restart wait" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqualStrings(
        "upgrade ready · restarts when the turn stops · ctrl+g cancel · esc esc stop turn · /quit skip",
        app.notices.items,
    );
}

test "app_upgrade_runtime relaunches at once when no turn runs" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.relaunch_requested, outcome);
    try std.testing.expectEqual(@as(usize, 0), app.yield_request_count);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime waits for a key sequence to finish before the restart, and never refuses" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.terminal_input_runtime.terminal_action_pending = true;
    var deps = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "key sequence") == null);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    app.terminal_input_runtime.terminal_action_pending = false;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime lets a prompt sent while the restart waits go on, and restarts at the next idle moment" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};
    _ = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(auto_upgrade.RestartWait.waiting, app.upgrader.restart);

    // The prompt goes out: the held turns go on, and the relaunch and the
    // handoff Ctrl+G prepared stay.
    try std.testing.expect(Runtime(TestApp).restartWhenIdleForPrompt(&app));
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 1), app.cancel_yield_count);
    try std.testing.expectEqual(@as(usize, 0), app.cancel_handoff_count);
    try std.testing.expect(app.agent().upgrade_handoff);
    try std.testing.expect(Runtime(TestApp).restartWhenIdleForPrompt(&app));
    try std.testing.expectEqual(@as(usize, 1), app.cancel_yield_count);

    // Nothing is released while it waits for idle, and each thing Ctrl+G
    // refuses for holds the restart.
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqual(@as(usize, 0), app.release_count);
    app.turn_running = false;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "typed");
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    app.input_runtime.edit_state.input.clearRetainingCapacity();
    app.agent().submission.pending = 1;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    app.agent().submission.pending = null;
    app.agent().worker.queued_count = 1;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    app.agent().worker.queued_count = 0;
    app.queued_elsewhere = "fx 2";
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    app.queued_elsewhere = null;
    app.needs_user_elsewhere = .{ .name = "fx 2", .doing = .needs_approval };
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    app.needs_user_elsewhere = null;
    // Keys typed but not yet read hold it too: the exit's terminal flush
    // would drop them, so the loop reads them first.
    app.terminal.readable = true;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    app.terminal.readable = false;
    app.terminal_input_runtime.input_pending = true;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    app.terminal_input_runtime.input_pending = false;

    // Idle: the handoff Ctrl+G asked for still holds, so it is kept, and fx
    // exits for the relaunch.
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(auto_upgrade.RestartWait.none, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
    try std.testing.expectEqual(@as(usize, 1), app.request_handoff_count);
    try std.testing.expect(app.agent().upgrade_handoff);
}

test "app_upgrade_runtime asks the agent on screen for the handoff again when a session switch dropped it" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};
    _ = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expect(Runtime(TestApp).restartWhenIdleForPrompt(&app));

    // `/new` closed the session Ctrl+G asked, which drops its handoff.
    app.turn_running = false;
    app.agent().upgrade_handoff = false;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(@as(usize, 2), app.prepare_count);
    try std.testing.expectEqual(@as(usize, 2), app.request_handoff_count);
    try std.testing.expect(app.agent().upgrade_handoff);
}

test "app_upgrade_runtime cancels a restart put off until idle when the session on screen cannot hand off" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};
    _ = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expect(Runtime(TestApp).restartWhenIdleForPrompt(&app));

    // A session switch while it waited, such as `/new`, closed the session
    // Ctrl+G asked; the one on screen now cannot hand off.
    app.turn_running = false;
    app.agent().upgrade_handoff = false;
    app.prepare_error = error.SessionPersistenceUnavailable;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqual(auto_upgrade.RestartWait.none, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 1), app.upgrader.cancel_count);
    try std.testing.expect(!app.agent().upgrade_handoff);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "restart for the upgrade cancelled because this conversation is not safely resumable") != null);
}

test "app_upgrade_runtime cancels a restart put off until idle on Ctrl+G, and keeps a prompt only once the held turns were let go" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};
    _ = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expect(Runtime(TestApp).restartWhenIdleForPrompt(&app));

    const cancelled = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.restart_cancelled, cancelled);
    try std.testing.expectEqual(auto_upgrade.RestartWait.none, app.upgrader.restart);
    try std.testing.expect(!app.agent().upgrade_handoff);
    app.turn_running = false;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    app.upgrader.restart = .releasing;
    try std.testing.expect(!Runtime(TestApp).restartWhenIdleForPrompt(&app));
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);
}
