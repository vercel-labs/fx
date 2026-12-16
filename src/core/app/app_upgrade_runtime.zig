const std = @import("std");
const agents = @import("../agents/agents.zig");
const doctor_areas = @import("../cli/doctor_areas.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_render_runtime = @import("app_render_runtime.zig");
const auto_upgrade = @import("../upgrade/auto_upgrade.zig");
const types = @import("../shared/types.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const upgrade_helpers = @import("../upgrade/upgrade_helpers.zig");
const composer_stash = @import("../input/composer_stash.zig");
const core_input_runtime = @import("../input/runtime.zig");
const monitor = @import("../monitor/monitor.zig");
const ui_input_runtime = @import("../../ui/input/runtime.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");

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
const restart_waits_notice = "update ready · restarts when the turn stops · ctrl+g cancel · esc esc stop turn · /quit skip";
const restart_cancelled_notice = "restart cancelled; Ctrl+G restarts for the update later";
const restart_releasing_notice = "fx is restarting for the update now";
/// What a prompt sent in the moment after the held turns were let go for an
/// update's restart gets: they stopped for the relaunch, which comes once the
/// composer is empty (`finishWaitingRestart`).
const restart_held_submit_notice = "fx restarts for the update once the prompt is empty; clear it, or send it after the restart";
/// What Ctrl+G says when stopping now would lose or cut off work.
const restart_when_idle_notice = "update ready · restarts when idle · ctrl+g cancel · /quit skip";

/// Quiet time after the last key press before an idle automatic update restart
/// starts (`collectUpgradeFacts`).
pub const idle_restart_quiet_ms: i64 = 2000;
const idle_quiet_env_name = "FX_TEST_UPGRADE_IDLE_QUIET_MS";

fn idleRestartQuietMs() i64 {
    return parseIdleRestartQuietMs(io_mod.getenv(idle_quiet_env_name));
}

fn parseIdleRestartQuietMs(text: ?[]const u8) i64 {
    const value = text orelse return idle_restart_quiet_ms;
    const ms = std.fmt.parseInt(u32, value, 10) catch return idle_restart_quiet_ms;
    return if (ms > 0) @intCast(ms) else idle_restart_quiet_ms;
}

/// Whether `App` can stop running turns between steps for the restart.
/// Without it, Ctrl+G still refuses while a response streams.
/// A host that never upgrades itself, such as the browser terminal, has no restart to wait for.
fn supportsYield(comptime App: type) bool {
    return runtime_profile.allows(App, .auto_upgrade) and @hasDecl(App, "anyTurnRunning") and @hasDecl(App, "requestTurnYields") and
        @hasDecl(App, "anyTurnUnheld") and @hasDecl(App, "releaseTurnYields") and @hasDecl(App, "cancelTurnYields") and
        @hasDecl(App, "cancelResumeHandoffForUpgrade") and
        @hasField(App, "upgrader") and @hasField(@FieldType(App, "upgrader"), "restart");
}

/// What a prompt does with the restart's held turns (`restartWhenIdleForPrompt`).
pub const PromptRestart = enum {
    /// The prompt goes out, and no held turn waits for it.
    go,
    /// The prompt goes out, and the held turns go on once it is queued.
    go_release_held_turns,
    /// The held turns were let go for the relaunch, so the prompt stays in the composer.
    stay,
};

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
            const now_ms = currentTimestampMs(app);
            syncReadySince(app, now_ms);
            _ = tryIdleAutoUpgrade(
                app,
                agents.screenAgentOf(app),
                now_ms,
                idleRestartQuietMs(),
                .{},
            );
        }

        fn syncReadySince(app: *App, now_ms: i64) void {
            if (comptime !(@hasField(App, "upgrader") and
                @hasField(@FieldType(App, "upgrader"), "ready_since_ms")))
            {
                return;
            }
            if (app.upgrader.getState() == auto_upgrade.State.ready) {
                if (app.upgrader.ready_since_ms == null) app.upgrader.ready_since_ms = now_ms;
            } else {
                app.upgrader.ready_since_ms = null;
            }
        }

        pub fn noteUserInput(app: *App, now_ms: i64) void {
            if (comptime @hasField(App, "upgrader") and
                @hasField(@FieldType(App, "upgrader"), "last_user_input_ms"))
            {
                app.upgrader.last_user_input_ms = now_ms;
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
                    // Once the held turns go, the restart can no longer wait
                    // for a prompt or be cancelled, so keys typed by now are
                    // read first.
                    if (terminalInputWaiting(app)) {
                        debug_trace.logf("upgrade", "event=restart_release_waits_for_typed_input", .{});
                        return;
                    }
                    app.releaseTurnYields();
                    app.upgrader.restart = .releasing;
                    clearReleaseNotices(app);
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
            if (!handOffForIdleRestart(app)) return;
            app.upgrader.restart = .none;
            if (comptime @hasDecl(App, "logHeldWorkForRestart")) app.logHeldWorkForRestart();
            debug_trace.logf("upgrade", "event=restart_after_yield", .{});
            if (comptime @hasField(App, "should_exit")) app.should_exit = true;
            requestFooterRender(app);
        }

        /// A prompt sent while the restart waits goes out at once, so a
        /// pending restart never holds it: fx restarts at the next idle moment
        /// (`finishWaitingRestart`) with the relaunch and handoffs Ctrl+G
        /// prepared. The caller queues the prompt first and lets the held turns
        /// go on after it (`cancelTurnYields` for `go_release_held_turns`), so
        /// a held turn sees the prompt's steering cancel before its restart
        /// cancel. `stay` once the held turns were let go for the relaunch
        /// (`tests/tla/recovery/RestartWait.tla` Submit).
        pub fn restartWhenIdleForPrompt(app: *App) PromptRestart {
            switch (app.upgrader.restart) {
                .none, .when_idle => return .go,
                .releasing => return .stay,
                .waiting => {
                    app.upgrader.restart = .when_idle;
                    debug_trace.logf("upgrade", "event=restart_waits_for_idle reason=prompt_sent", .{});
                    requestFooterRender(app);
                    return .go_release_held_turns;
                },
            }
        }

        /// Says that a prompt stays in the composer because the held turns
        /// were let go (`restartWhenIdleForPrompt` false), once for each
        /// release, so Enter pressed again does not repeat it.
        pub fn writeHeldPromptNotice(app: *App) !void {
            try writeOncePerRelease(app, "held_prompt_noted", restart_held_submit_notice);
        }

        /// Writes `body` once while the held turns are let go: the upgrader
        /// flag `field` records it, and the release clears it
        /// (`clearReleaseNotices`). The flag is set only after the write, so
        /// a write that failed is tried again on the next key.
        fn writeOncePerRelease(app: *App, comptime field: []const u8, body: []const u8) !void {
            const tracked = comptime @hasField(@FieldType(App, "upgrader"), field);
            if (comptime tracked) {
                if (@field(app.upgrader, field)) return;
            }
            try writeUpgradeNotice(app, .neutral, body);
            if (comptime tracked) @field(app.upgrader, field) = true;
        }

        /// Lets the next release say each of its notices once again.
        fn clearReleaseNotices(app: *App) void {
            inline for (.{ "held_prompt_noted", "releasing_noted" }) |field| {
                if (comptime @hasField(@FieldType(App, "upgrader"), field)) @field(app.upgrader, field) = false;
            }
        }

        /// Whether keys the person typed wait to be read, or the terminal
        /// hung up. The exit puts the
        /// terminal back with a flush that drops unread input, so the restart
        /// waits a tick and the loop reads them first: as a draft or a sent
        /// prompt, they then hold the restart as any other does.
        fn terminalInputWaiting(app: *App) bool {
            if (comptime !@hasField(App, "terminal")) return false;
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (app.terminal_input_runtime.hasPendingTerminalInput()) return true;
            }
            const state = app.terminal.peekInput() catch |err| {
                debug_trace.logf("upgrade", "event=restart_input_poll_failed err={s}", .{@errorName(err)});
                return false;
            };
            // A hung-up terminal waits too: the input loop then sees the
            // hangup and fx ends without the relaunch, rather than starting
            // the new build on a terminal that is gone.
            return state.readable or state.closed();
        }

        /// Whether a restart that waits for idle can run now: it loses no
        /// draft or queued work, closes no menu, and asks for no answer, the
        /// same rule as the automatic restart (`isIdleForAutoRestart`).
        fn idleForRestart(app: *App) bool {
            return nothingWaitsOnPerson(app, agents.screenAgentOf(app));
        }

        /// Whether Ctrl+G now would lose or cut off something, so the
        /// restart waits for idle instead of asking the turns to stop.
        /// Prompts queued on `agent` do not count when the session keeps them
        /// whole (`queuedWorkSurvivesRestart`): the turn takes them at its
        /// step boundary before it stops and goes on with them after the
        /// relaunch, and one left over comes back to the composer.
        fn restartBlocked(app: *App, agent: *AppAgent) bool {
            return !nothingElseWaitsOnPerson(app, agent) or !queuedWorkSurvivesRestart(agent);
        }

        /// What every idle restart waits for: nothing Ctrl+G would refuse
        /// for, no draft anywhere, no open menu, no agent waiting for an
        /// answer, and no queued work on `agent` or elsewhere.
        fn nothingWaitsOnPerson(app: *App, agent: *AppAgent) bool {
            return nothingElseWaitsOnPerson(app, agent) and queuedPromptsNotice(agent) == null;
        }

        /// `nothingWaitsOnPerson` without `agent`'s own queue.
        fn nothingElseWaitsOnPerson(app: *App, agent: *AppAgent) bool {
            if (upgradeUnavailableNotice(app, agent) != null) return false;
            if (hasDeferredSessionInput(app)) return false;
            if (menuOrPickerActive(app, agent)) return false;
            var name_buf: [32]u8 = undefined;
            if (comptime @hasDecl(App, "needsUserElsewhere")) {
                if (app.needsUserElsewhere(&name_buf) != null) return false;
            }
            if (comptime @hasDecl(App, "queuedWorkElsewhere")) {
                if (app.queuedWorkElsewhere(&name_buf) != null) return false;
            }
            return true;
        }

        /// Whether `agent`'s queue comes back after the relaunch
        /// (`WorkerRuntime.queuedWorkSurvivesRestart`). A prompt with an
        /// image, a skill binding, or no saved record would come back without
        /// it, or not at all, so it holds the restart until it runs.
        fn queuedWorkSurvivesRestart(agent: *AppAgent) bool {
            if (comptime agents.hasAgentField(App, "worker")) {
                if (comptime @hasDecl(@TypeOf(agent.worker), "queuedWorkSurvivesRestart")) {
                    return agent.worker.queuedWorkSurvivesRestart();
                }
            }
            return queuedPromptsNotice(agent) == null;
        }

        fn queuedPromptsNotice(agent: *AppAgent) ?[]const u8 {
            if (comptime agents.hasAgentField(App, "worker")) {
                if (comptime @hasDecl(@TypeOf(agent.worker), "queuedPromptCount")) {
                    if (agent.worker.queuedPromptCount() > 0) return "update is unavailable while prompts are queued";
                }
            }
            return null;
        }

        /// Writes why a host that cannot wait for its turns refuses Ctrl+G
        /// now, and returns whether it refused.
        fn writeRefusal(app: *App, agent: *AppAgent) !bool {
            if (upgradeUnavailableNotice(app, agent) orelse queuedPromptsNotice(agent)) |notice| {
                try writeUpgradeNotice(app, .neutral, notice);
                return true;
            }
            if (comptime @hasDecl(App, "needsUserElsewhere")) {
                var name_buf: [32]u8 = undefined;
                if (app.needsUserElsewhere(&name_buf)) |busy| {
                    const notice = try app.alloc.print("update is unavailable while {s} {s}", .{ busy.name, busyPhrase(busy.doing) });
                    defer app.alloc.free(notice);
                    try writeUpgradeNotice(app, .neutral, notice);
                    return true;
                }
            }
            if (comptime @hasDecl(App, "queuedWorkElsewhere")) {
                var queue_name_buf: [32]u8 = undefined;
                if (app.queuedWorkElsewhere(&queue_name_buf)) |name| {
                    const notice = try app.alloc.print("update unavailable · {s} has queued prompts", .{name});
                    defer app.alloc.free(notice);
                    try writeUpgradeNotice(app, .neutral, notice);
                    return true;
                }
            }
            return false;
        }

        /// Keeps the resume handoff Ctrl+G asked for while some agent still
        /// holds it. What ran while the restart waited can have dropped it:
        /// `/new` or `/resume` closed that session, or `/close` or Delete in
        /// the agent list closed the instance that held it. Then the agent on
        /// screen is asked again, as Ctrl+G does. When it cannot hand off, the
        /// restart is cancelled with a notice rather than relaunching without
        /// one.
        fn handOffForIdleRestart(app: *App) bool {
            if (anyAgentHoldsUpgradeHandoff(app)) return true;
            const agent = agents.screenAgentOf(app);
            app.prepareResumeHandoffForUpgrade(agent) catch |err| {
                app.upgrader.cancelRestart();
                debug_trace.logf("upgrade", "event=restart_cancelled reason=handoff_unavailable err={s}", .{@errorName(err)});
                const notice = app.alloc.print(
                    "restart for the update cancelled because this conversation is not safely resumable: {s}; press Ctrl+G to try again",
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
            if (comptime agents.hasAgentField(App, "upgrade_handoff")) return agent.upgrade_handoff;
            if (comptime agents.hasAgentField(App, "session_persistence") and
                @hasField(@FieldType(AppAgent, "session_persistence"), "resume_handoff_intent"))
            {
                return agent.session_persistence.resume_handoff_intent == .upgrade_requested;
            }
            return false;
        }

        /// What the composer holds that exiting would lose, as the notice
        /// that names it, or null: a paste, typed text or a draft history
        /// browsing set aside, images, a draft set aside by a menu or on
        /// another screen, or a prompt sent but not yet started. Ctrl+G then
        /// waits for idle (`restartBlocked`), and a waiting restart holds its
        /// exit while one is there (`draftPending`).
        fn draftNotice(app: *App, agent: *AppAgent) ?[]const u8 {
            const other_screen_draft_notice = "submit or clear the prompt on another screen before updating";
            if (comptime @hasField(App, "input_runtime")) {
                // A stalled paste's late rest still comes: the new fx would
                // read it as keys.
                if (app.input_runtime.paste.active() or app.input_runtime.late_paste.active()) return "finish the paste before updating";
                if (app.input_runtime.composerHoldsInput()) return "submit or clear the current prompt before updating";
            }
            if (comptime agents.hasAgentField(App, "pending_images")) {
                if (pendingImagesAnyAgent(app) or agent.pending_images.items.len > 0) {
                    return "submit or clear pending images before updating";
                }
            }
            if (comptime @hasField(App, "input_runtime") and
                @hasDecl(@FieldType(App, "input_runtime"), "hasStashedDraft"))
            {
                if (app.input_runtime.hasStashedDraft()) return other_screen_draft_notice;
            }
            if (app_agents_runtime.Runtime(App).anyStashedDraft(app)) {
                return other_screen_draft_notice;
            }
            // The worker holds its queue while it yields, so a sent prompt
            // that has not started would wait there until fx exits.
            if (submissionPending(app)) return "update is unavailable while a sent prompt waits to go out";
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
        fn submissionPending(app: *const App) bool {
            if (comptime !agents.hasAgentField(App, "submission")) return false;
            if (app.main_agent.submission.pending != null) return true;
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.submission.pending != null) return true;
                }
            }
            return false;
        }

        /// Images attached in any agent's composer (main, another instance, or a
        /// subagent) that have not been submitted yet.
        fn pendingImagesAnyAgent(app: *const App) bool {
            if (comptime !agents.hasAgentField(App, "pending_images")) return false;
            if (app.main_agent.pending_images.items.len > 0) return true;
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.pending_images.items.len > 0) return true;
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
                        try writeOncePerRelease(app, "releasing_noted", restart_releasing_notice);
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
                    try writeUpgradeNotice(app, .neutral, "no installed update is ready");
                    return .not_ready;
                }
            }

            app.prepareResumeHandoffForUpgrade(agent) catch |err| {
                const notice = try app.alloc.print(
                    "update paused because this conversation is not safely resumable: {s}; run `" ++ doctor_areas.Area.command(.sessions) ++ "` for recovery guidance",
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
                    "update installed, but the executable path could not be resolved: {s}; restart fx manually",
                    .{@errorName(err)},
                );
                defer app.alloc.free(notice);
                try writeUpgradeNotice(app, .@"error", notice);
                return .unavailable;
            };

            app.requestUpgradeRelaunch(executable_path) catch |err| {
                const notice = try app.alloc.print(
                    "update installed, but relaunch could not be prepared: {s}; restart fx manually",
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
                // A draft, a sent prompt, an open question or approval, an
                // open view, or prompts queued on another agent would be lost
                // or cut off by stopping now, so the turns go on and fx
                // restarts once none is left (`finishWaitingRestart`).
                if (restartBlocked(app, agent)) {
                    app.upgrader.restart = .when_idle;
                    debug_trace.logf("upgrade", "event=restart_waits_for_idle reason=busy", .{});
                    try writeUpgradeNotice(app, .neutral, restart_when_idle_notice);
                    return .waiting;
                }
                if (app.anyTurnRunning()) {
                    app.requestTurnYields();
                    // A parent's message admitted before the turns were asked
                    // to stop can have queued since the check above; the host
                    // refuses every message after the ask. Waiting for the
                    // turns would drop it at the exit, so the ask is taken
                    // back and fx waits for idle instead
                    // (`tests/tla/recovery/RestartWait.tla` NoMailLostAtExit).
                    if (restartBlocked(app, agent)) {
                        if (comptime @hasDecl(App, "cancelTurnYields")) app.cancelTurnYields();
                        app.upgrader.restart = .when_idle;
                        debug_trace.logf("upgrade", "event=restart_waits_for_idle reason=queued_after_ask", .{});
                        try writeUpgradeNotice(app, .neutral, restart_when_idle_notice);
                        return .waiting;
                    }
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

        /// The relaunch the exit runs, or null. An exit while the restart
        /// still waits, such as `/quit` to skip it, drops the relaunch
        /// (`AutoUpgrade.takeRelaunchRequest`), so it drops the handoffs
        /// Ctrl+G asked for too: one left on an instance that saved nothing
        /// would name that instance's unsaved session in the exit's resume
        /// command, in place of the one `/quit` asked for.
        pub fn takeRelaunchForExit(app: *App) ?auto_upgrade.RelaunchRequest {
            if (app.upgrader.restart != .none) {
                debug_trace.logf("upgrade", "event=upgrade_handoffs_dropped reason=exit_while_restart_waits", .{});
                cancelUpgradeHandoffs(app);
            }
            return app.upgrader.takeRelaunchRequest();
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
                if (agent.stream.active) return "update is unavailable until the response finishes";
            }
            if (comptime agents.hasAgentField(App, "question_prompt")) {
                if (agent.question_prompt.isActive()) return "update is unavailable while a question is open";
            }
            if (comptime agents.hasAgentField(App, "approval_prompt")) {
                if (agent.approval_prompt.isActive()) return "update is unavailable while an approval is open";
            }
            if (comptime @hasField(App, "auth") and
                @hasDecl(@TypeOf(app.auth), "apiKeyEntryActive"))
            {
                if (app.auth.apiKeyEntryActive()) return "update is unavailable during API key entry";
            }
            if (comptime @hasField(App, "subagents")) {
                if (app.subagents.isViewActive()) return "close the subagent view before updating";
            }
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (agent.session_persistence.session_picker.active) return "close the session picker before updating";
            }
            if (comptime @hasField(App, "terminal")) {
                if (app.terminal.fullTranscriptScreenActive()) return "close the transcript view before updating";
            }
            if (draftNotice(app, agent)) |notice| return notice;
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (app.terminal_input_runtime.hasPendingTerminalInput()) return "finish the key sequence before updating";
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
                .topic = "update",
                .tone = tone,
                .body = body,
            }, true);
            requestFooterRender(app);
        }

        fn requestFooterRender(app: *App) void {
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        fn currentTimestampMs(app: *const App) i64 {
            if (comptime @hasField(App, "test_now_ms")) {
                if (app.test_now_ms) |now_ms| return now_ms;
            }
            return io_mod.milliTimestamp();
        }

        fn supportsMonitorUpgradeCandidates(comptime HostApp: type) bool {
            if (comptime !agents.hasAgentField(HostApp, "managed_executions")) return false;
            const ExecType = @FieldType(@FieldType(HostApp, "main_agent"), "managed_executions");
            return @hasDecl(ExecType, "hasUpgradeBlockingExecution") and
                @hasDecl(HostApp, "monitorUpgradeCandidates") and
                @hasDecl(HostApp, "flushMonitorRecordForSession");
        }

        fn agentCanDrainMonitors(app: *const App, target: *const AppAgent, is_main: bool) bool {
            if (is_main and comptime (@hasField(App, "instances") and @hasField(@FieldType(App, "instances"), "first_open"))) {
                if (!app_agents_runtime.Runtime(App).firstOpen(app)) return false;
            }
            if (comptime agents.hasAgentField(App, "role")) {
                return target.role == .instance;
            }
            return is_main;
        }

        fn agentBlocksAutoUpgrade(app: *App, target: *AppAgent, is_main: bool) bool {
            if (!agentCanDrainMonitors(app, target, is_main)) {
                return target.managed_executions.hasRunningExecution();
            }
            var snapshot = app.monitorUpgradeCandidates(target, app.alloc) catch return true;
            defer snapshot.deinit(app.alloc);
            if (snapshot.isBlocked()) return true;
            if (snapshot.candidates.len > monitor.max_monitors) return true;
            var ids: [monitor.max_monitors][]const u8 = undefined;
            for (snapshot.candidates, 0..) |candidate, idx| {
                if (candidate.exec_id.len == 0) return true;
                ids[idx] = candidate.exec_id;
            }
            return target.managed_executions.hasUpgradeBlockingExecution(ids[0..snapshot.candidates.len]);
        }

        fn hasRunningShellOrTtySession(app: *App) bool {
            if (comptime @hasField(App, "terminal_client") and
                @hasDecl(@FieldType(App, "terminal_client"), "hasRunningSession"))
            {
                if (app.terminal_client.hasRunningSession()) return true;
            }
            if (comptime supportsMonitorUpgradeCandidates(App)) {
                if (agentBlocksAutoUpgrade(app, &app.main_agent, true)) return true;
                if (comptime @hasField(App, "child_agents")) {
                    for (app.child_agents.items) |child| {
                        if (agentBlocksAutoUpgrade(app, &child.agent, false)) return true;
                    }
                }
                return false;
            }
            if (comptime agents.hasAgentField(App, "managed_executions")) {
                if (app.main_agent.managed_executions.hasRunningExecution()) return true;
                if (comptime @hasField(App, "child_agents")) {
                    for (app.child_agents.items) |child| {
                        if (child.agent.managed_executions.hasRunningExecution()) return true;
                    }
                }
            }
            return false;
        }

        fn idleRestartQuietElapsed(app: *const App, now_ms: i64, quiet_ms: i64) bool {
            if (comptime @hasField(App, "upgrader") and
                @hasField(@FieldType(App, "upgrader"), "ready_since_ms"))
            {
                const ready_ms = app.upgrader.ready_since_ms orelse return false;
                if (now_ms - ready_ms < quiet_ms) return false;
            }
            if (comptime @hasField(App, "upgrader") and
                @hasField(@FieldType(App, "upgrader"), "last_user_input_ms"))
            {
                if (app.upgrader.last_user_input_ms) |last_ms| {
                    if (now_ms - last_ms < quiet_ms) return false;
                }
            }
            return true;
        }

        fn hasDeferredSessionInput(app: *const App) bool {
            if (comptime @hasField(App, "terminal_input_runtime") and
                @hasDecl(@FieldType(App, "terminal_input_runtime"), "hasDeferredSessionInput"))
            {
                return app.terminal_input_runtime.hasDeferredSessionInput();
            }
            return false;
        }

        fn menuOrPickerActive(app: *const App, agent: *const AppAgent) bool {
            if (comptime @hasDecl(App, "anyMenuOrPickerActive")) {
                return app.anyMenuOrPickerActive(agent);
            }
            return app_render_runtime.Runtime(App).anyMenuOrPickerActive(app, agent);
        }

        fn isIdleForAutoRestart(
            app: *App,
            agent: *AppAgent,
            now_ms: i64,
            quiet_ms: i64,
        ) bool {
            if (comptime !runtime_profile.allows(App, .auto_upgrade)) return false;
            if (!autoUpgradeEnabled(app)) return false;
            if (comptime @hasField(App, "should_exit")) {
                if (app.should_exit) return false;
            }
            if (comptime @hasField(App, "upgrader")) {
                if (app.upgrader.getState() != auto_upgrade.State.ready) return false;
                if (comptime @hasField(@FieldType(App, "upgrader"), "restart")) {
                    if (app.upgrader.restart != .none) return false;
                }
                if (comptime @hasField(@FieldType(App, "upgrader"), "auto_restart_failed")) {
                    if (app.upgrader.auto_restart_failed) return false;
                }
            }
            if (comptime @hasDecl(App, "anyTurnRunning")) {
                if (app.anyTurnRunning()) return false;
            }
            if (comptime agents.hasAgentField(App, "stream")) {
                if (agent.stream.active) return false;
            }
            if (!nothingWaitsOnPerson(app, agent)) return false;
            if (!idleRestartQuietElapsed(app, now_ms, quiet_ms)) return false;
            return !hasRunningShellOrTtySession(app);
        }

        fn tryIdleAutoUpgrade(
            app: *App,
            agent: *AppAgent,
            now_ms: i64,
            quiet_ms: i64,
            deps: Deps,
        ) bool {
            if (!isIdleForAutoRestart(app, agent, now_ms, quiet_ms)) return false;
            const outcome = applyReadyUpgradeWithDeps(app, agent, deps) catch |err| {
                debug_trace.logf("upgrade", "event=idle_auto_restart_failed err={s}", .{@errorName(err)});
                var msg_buf: [192]u8 = undefined;
                const msg = std.mem.print(
                    &msg_buf,
                    "automatic restart failed ({s}); press ctrl+g or restart fx manually",
                    .{@errorName(err)},
                ) catch "automatic restart failed; press ctrl+g or restart fx manually";
                // Best-effort notice on an already-failing restart path; auto_restart_failed suppresses retries.
                writeUpgradeNotice(app, .@"error", msg) catch {};
                if (comptime @hasField(App, "upgrader") and
                    @hasField(@FieldType(App, "upgrader"), "auto_restart_failed"))
                {
                    app.upgrader.auto_restart_failed = true;
                }
                return false;
            };
            if (outcome != .relaunch_requested) {
                if (comptime @hasField(App, "upgrader") and
                    @hasField(@FieldType(App, "upgrader"), "auto_restart_failed"))
                {
                    app.upgrader.auto_restart_failed = true;
                }
                return false;
            }
            debug_trace.logf("upgrade", "event=idle_auto_restart_started", .{});
            return true;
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
    held_prompt_noted: bool = false,
    releasing_noted: bool = false,
    cancel_count: usize = 0,
    last_user_input_ms: ?i64 = null,
    ready_since_ms: ?i64 = null,
    auto_restart_failed: bool = false,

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

    /// The test app records the relaunch in `TestApp.requestUpgradeRelaunch`,
    /// so the upgrader holds none to hand over.
    fn takeRelaunchRequest(_: *TestUpgrader) ?auto_upgrade.RelaunchRequest {
        return null;
    }

    pub fn takeRenderDirty(self: *TestUpgrader) bool {
        const dirty = self.render_dirty;
        self.render_dirty = false;
        return dirty;
    }
};

const TestWorker = struct {
    queued_count: usize = 0,
    /// Whether the queue holds only prompts the session keeps whole.
    queue_survives_restart: bool = true,
    shutdown_count: usize = 0,

    pub fn queuedPromptCount(self: *const TestWorker) usize {
        return self.queued_count;
    }

    pub fn queuedWorkSurvivesRestart(self: *const TestWorker) bool {
        return self.queue_survives_restart;
    }

    fn requestShutdown(self: *TestWorker) void {
        self.shutdown_count += 1;
    }
};

const TestTerminalInputRuntime = struct {
    /// The escape decoder holds an unfinished sequence.
    terminal_action_pending: bool = false,
    /// The theme monitor or the cursor probe holds bytes as a possible
    /// terminal reply.
    input_pending: bool = false,
    inner: ui_input_runtime.Runtime = .{},

    fn deinit(self: *TestTerminalInputRuntime, alloc: std.mem.Allocator) void {
        self.inner.deinit(alloc);
    }

    /// As `input.Runtime.hasPendingTerminalInput`, every holder's bytes.
    fn hasPendingTerminalInput(self: *const TestTerminalInputRuntime) bool {
        return self.terminal_action_pending or self.input_pending;
    }

    pub fn hasDeferredSessionInput(self: *const TestTerminalInputRuntime) bool {
        return self.inner.hasDeferredSessionInput();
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

const TestToggle = struct {
    active: bool = false,

    pub fn isActive(self: *const TestToggle) bool {
        return self.active;
    }
};

const TestSessionPersistence = struct {
    session_picker: struct { active: bool = false } = .{},
    fork_menu: struct {
        active_flag: bool = false,
        pub fn active(self: *const @This()) bool {
            return self.active_flag;
        }
    } = .{},
};

const TestManagedExecutions = struct {
    running: bool = false,

    pub fn hasRunningExecution(self: *const TestManagedExecutions) bool {
        return self.running;
    }
};

const TestAuth = struct {
    api_key_entry: bool = false,
    picker_active: bool = false,

    pub fn apiKeyEntryActive(self: *const TestAuth) bool {
        return self.api_key_entry;
    }

    pub fn pickerView(self: *const TestAuth) struct { active: bool = false } {
        return .{ .active = self.picker_active };
    }
};

const TestSubagents = struct {
    view_active: bool = false,

    pub fn isViewActive(self: *const TestSubagents) bool {
        return self.view_active;
    }
};

const TestTerminal = struct {
    full_transcript_active: bool = false,
    readable: bool = false,
    hung_up: bool = false,

    const PollResult = struct {
        readable: bool,
        hung_up: bool,

        fn closed(self: PollResult) bool {
            return self.hung_up;
        }
    };

    pub fn fullTranscriptScreenActive(self: *const TestTerminal) bool {
        return self.full_transcript_active;
    }

    fn peekInput(self: TestTerminal) !PollResult {
        return .{ .readable = self.readable, .hung_up = self.hung_up };
    }
};

const TestTerminalClient = struct {
    running: bool = false,

    pub fn hasRunningSession(self: *const TestTerminalClient) bool {
        return self.running;
    }
};

const TestAgent = struct {
    worker: TestWorker = .{},
    stream: struct { active: bool = false } = .{},
    submission: struct { pending: ?u8 = null } = .{},
    pending_images: std.ArrayList(u8) = .empty,
    question_prompt: TestToggle = .{},
    approval_prompt: TestToggle = .{},
    session_persistence: TestSessionPersistence = .{},
    managed_executions: TestManagedExecutions = .{},
    role: enum { instance, subagent } = .instance,
    /// Whether this agent holds the resume handoff an upgrade asked for.
    upgrade_handoff: bool = false,
};

const TestScreenSlot = struct {
    draft: composer_stash.State = .{},
};

const TestChild = struct {
    agent: TestAgent = .{},
    screen: TestScreenSlot = .{},
};

const TestApp = struct {
    alloc: std.mem.Allocator,
    auto_upgrade_enabled: bool = true,
    upgrader: TestUpgrader = .{},
    main_agent: TestAgent = .{},
    screen_owner: ?*TestAgent = null,
    child_agents: std.ArrayList(*TestChild) = .empty,
    main_screen: TestScreenSlot = .{},
    instances: struct {
        agents_menu: struct {
            open: bool = false,
            draft: ?composer_stash.State = null,
        } = .{},
    } = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: TestTerminalInputRuntime = .{},
    model_cache: struct { menu: struct { active: bool = false } = .{} } = .{},
    skills: struct {
        active: bool = false,
        pub fn menuVisible(self: *const @This(), _: []const u8) bool {
            return self.active;
        }
    } = .{},
    mcp: struct {
        host_menu: struct { active: bool = false } = .{},

        pub fn hostMenuActive(self: *const @This()) bool {
            return self.host_menu.active;
        }
    } = .{},
    auth: TestAuth = .{},
    subagents: TestSubagents = .{},
    terminal: TestTerminal = .{},
    terminal_client: TestTerminalClient = .{},
    shell: TestShell = .{},
    should_exit: bool = false,
    session_id: ?[]const u8 = "session-123",
    test_now_ms: ?i64 = null,
    notices: std.ArrayList(u8) = .empty,
    notice_count: usize = 0,
    last_notice_tone: ?types.NoticeTone = null,
    notice_fail_once: bool = false,
    notice_fail_always: bool = false,
    prepare_count: usize = 0,
    request_handoff_count: usize = 0,
    relaunch_path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    relaunch_path_len: usize = 0,
    prepare_error: ?anyerror = null,
    relaunch_error: ?error{NameTooLong} = null,
    needs_user_elsewhere: ?app_agents_runtime.BusyAgent = null,
    queued_elsewhere: ?[]const u8 = null,
    /// Set as `queued_elsewhere` when the turns are asked to stop, as a
    /// parent's message that queued between Ctrl+G's check and its ask.
    queued_on_yield_request: ?[]const u8 = null,
    turn_running: bool = false,
    yield_request_count: usize = 0,
    held_work_logs: usize = 0,
    turn_held: bool = false,
    release_count: usize = 0,
    cancel_yield_count: usize = 0,
    cancel_handoff_count: usize = 0,

    fn deinit(self: *TestApp) void {
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.main_screen.draft.deinit(self.alloc);
        if (self.instances.agents_menu.draft) |*draft| draft.deinit(self.alloc);
        self.main_agent.pending_images.deinit(self.alloc);
        for (self.child_agents.items) |child| {
            child.agent.pending_images.deinit(self.alloc);
            child.screen.draft.deinit(self.alloc);
        }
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
        if (self.queued_on_yield_request) |name| self.queued_elsewhere = name;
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

    pub fn writeDomainNotice(self: *TestApp, notice: types.SemanticNotice, _: bool) !void {
        if (self.notice_fail_always) return error.WriteNoticeFailed;
        if (self.notice_fail_once) {
            self.notice_fail_once = false;
            return error.WriteNoticeFailed;
        }
        self.notice_count += 1;
        self.last_notice_tone = notice.tone;
        try self.notices.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return self.screen_owner orelse &self.main_agent;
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

    pub fn writeDomainNotice(self: *StreamOnlyApp, notice: types.SemanticNotice, _: bool) !void {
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

const WakeKeepingUpgradeTestApp = struct {
    terminal: shell_runtime.TerminalState = .{},
};

test "app_upgrade_runtime's typed-input check leaves a resize wake for the event loop" {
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
    var app = WakeKeepingUpgradeTestApp{ .terminal = .{ .stdin_fd = stdin_pipe[0], .resize_wake_pipe = wake_pipe } };

    try std.testing.expect(!Runtime(WakeKeepingUpgradeTestApp).terminalInputWaiting(&app));

    var fds = [_]std.posix.pollfd{.{ .fd = wake_pipe[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 0));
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

test "app_upgrade_runtime takes back its stop request when a message queued between its check and the request" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    // Nothing waits when Ctrl+G checks; a parent's message admitted just
    // before the turns are asked to stop queues as they are asked.
    app.queued_on_yield_request = "solo";
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());

    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 1), app.yield_request_count);
    try std.testing.expectEqual(@as(usize, 1), app.cancel_yield_count);
    try std.testing.expect(std.mem.endsWith(u8, app.notices.items, restart_when_idle_notice));

    // The message runs, the turn ends, and only then does fx restart.
    app.queued_on_yield_request = null;
    app.queued_elsewhere = null;
    app.turn_running = false;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime stops the turns for prompts queued on the agent on screen, since the session keeps them" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    app.agent().worker.queued_count = 2;
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());

    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.waiting, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 1), app.yield_request_count);
    try std.testing.expect(app.agent().upgrade_handoff);

    // The turn holds; the queue does not hold the release or the exit, since
    // the session keeps the prompts.
    app.turn_held = true;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);
    app.turn_running = false;
    app.turn_held = false;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime waits for idle when a prompt queued on screen would come back without its image" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    app.agent().worker.queued_count = 1;
    app.agent().worker.queue_survives_restart = false;
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());

    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 0), app.yield_request_count);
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
    try std.testing.expect(std.mem.find(u8, app.notices.items, "no installed update is ready") != null);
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

test "app_upgrade_runtime waits while a stalled paste's late rest is dropped, so the new fx reads none of it as keys" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.input_runtime.late_paste.begin(.composer, 0);
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    _ = app.input_runtime.late_paste.end(.late_end_marker);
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

    pub fn writeDomainNotice(self: *NoUpgradeHostApp, notice: types.SemanticNotice, _: bool) !void {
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

test "app_upgrade_runtime says its notices again once a later restart lets its held turns go" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    // An earlier restart said it, and was then cancelled.
    app.upgrader.held_prompt_noted = true;
    app.upgrader.releasing_noted = true;
    app.upgrader.restart = .waiting;
    app.turn_running = true;
    app.turn_held = true;

    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);
    try std.testing.expect(!app.upgrader.held_prompt_noted);
    try std.testing.expect(!app.upgrader.releasing_noted);
    try std.testing.expectEqual(PromptRestart.stay, Runtime(TestApp).restartWhenIdleForPrompt(&app));
    try Runtime(TestApp).writeHeldPromptNotice(&app);
    try Runtime(TestApp).writeHeldPromptNotice(&app);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.notices.items, restart_held_submit_notice));
}

test "app_upgrade_runtime drops the handoffs Ctrl+G asked for when fx exits while the restart waits" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var child = TestChild{};
    try app.child_agents.append(alloc, &child);
    var deps_state = TestDepsState{};
    // Ctrl+G on the child's screen asks it for the handoff and waits.
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, &child.agent, deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expect(child.agent.upgrade_handoff);

    // `/quit` while it waits: no relaunch, and no handoff left behind for
    // the exit's resume command.
    try std.testing.expect(Runtime(TestApp).takeRelaunchForExit(&app) == null);
    try std.testing.expect(!child.agent.upgrade_handoff);
    try std.testing.expect(!app.main_agent.upgrade_handoff);
}

test "app_upgrade_runtime keeps the handoff when fx exits for the relaunch" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.relaunch_requested, outcome);
    try std.testing.expect(app.main_agent.upgrade_handoff);

    _ = Runtime(TestApp).takeRelaunchForExit(&app);
    try std.testing.expect(app.main_agent.upgrade_handoff);
    try std.testing.expectEqual(@as(usize, 0), app.cancel_handoff_count);
}

test "app_upgrade_runtime reads keys typed before it lets the held turns go" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);

    // The turn holds, but keys wait unread: a prompt or a second Ctrl+G
    // typed now must reach fx while the restart can still wait or cancel,
    // so the held turns are not let go yet.
    app.turn_held = true;
    app.terminal.readable = true;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 0), app.release_count);
    try std.testing.expectEqual(auto_upgrade.RestartWait.waiting, app.upgrader.restart);
    app.terminal.readable = false;
    app.terminal_input_runtime.input_pending = true;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 0), app.release_count);
    try std.testing.expectEqual(auto_upgrade.RestartWait.waiting, app.upgrader.restart);
    app.terminal_input_runtime.input_pending = false;

    // Once the keys are read, the held turns go.
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 1), app.release_count);
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);
}

test "app_upgrade_runtime leaves a hung-up terminal to the input loop instead of exiting for the relaunch" {
    const alloc = std.testing.allocator;
    for ([_]auto_upgrade.RestartWait{ .releasing, .when_idle }) |wait| {
        var app = TestApp{ .alloc = alloc };
        defer app.deinit();
        app.upgrader.state = .ready;
        app.turn_running = true;
        var deps_state = TestDepsState{};
        _ = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
        switch (wait) {
            .releasing => {
                app.turn_held = true;
                Runtime(TestApp).collectUpgradeFacts(&app);
            },
            .when_idle => try std.testing.expect(Runtime(TestApp).restartWhenIdleForPrompt(&app) != .stay),
            else => unreachable,
        }
        try std.testing.expectEqual(wait, app.upgrader.restart);
        app.turn_running = false;
        app.turn_held = false;

        // The terminal hung up: fx does not exit for the relaunch, so the
        // input loop sees the hangup and fx ends without one.
        app.terminal.hung_up = true;
        Runtime(TestApp).collectUpgradeFacts(&app);
        try std.testing.expect(!app.should_exit);
        try std.testing.expectEqual(wait, app.upgrader.restart);

        app.terminal.hung_up = false;
        Runtime(TestApp).collectUpgradeFacts(&app);
        try std.testing.expect(app.should_exit);
    }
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

test "app_upgrade_runtime waits for idle while a prompt sent on a subagent's screen waits to go out" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    var subagent = TestChild{ .agent = .{ .role = .subagent } };
    try app.child_agents.append(app.alloc, &subagent);
    app.upgrader.state = .ready;
    subagent.agent.submission.pending = 1;
    var deps_state = TestDepsState{};

    // The prompt lives only in memory until the subagent's worker takes it,
    // so a restart now would lose it: Ctrl+G waits for idle instead.
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    // The worker takes it: fx restarts.
    subagent.agent.submission.pending = null;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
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

test "app_upgrade_runtime says the restart is under way once however often Ctrl+G is pressed" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};
    _ = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    app.turn_held = true;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);

    for (0..3) |_| {
        const again = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
        try std.testing.expectEqual(ApplyOutcome.waiting, again);
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.notices.items, restart_releasing_notice));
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
        "update ready · restarts when the turn stops · ctrl+g cancel · esc esc stop turn · /quit skip",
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

fn expectAutoRestartHeldUntilCleared(app: *TestApp, clear: *const fn (*TestApp) void) !void {
    if (app.upgrader.state == .ready and app.upgrader.ready_since_ms == null) {
        app.upgrader.ready_since_ms = 10_000;
    }
    if (app.test_now_ms == null) {
        app.test_now_ms = 12_000;
    }
    Runtime(TestApp).collectUpgradeFacts(app);
    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqual(@as(usize, 0), app.prepare_count);
    try std.testing.expectEqual(@as(usize, 0), app.relaunch_path_len);

    clear(app);
    Runtime(TestApp).collectUpgradeFacts(app);
    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
    try std.testing.expect(app.relaunch_path_len > 0);
}

test "app_upgrade_runtime auto-restarts when idle and auto_upgrade is on" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.upgrader.ready_since_ms = 10_000;
    app.test_now_ms = 12_000;

    Runtime(TestApp).collectUpgradeFacts(&app);

    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
    try std.testing.expectEqual(@as(usize, 1), app.request_handoff_count);
    try std.testing.expect(app.relaunch_path_len > 0);
}

test "app_upgrade_runtime auto-restart stays off when auto_upgrade is disabled" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.auto_upgrade_enabled = false;
    app.upgrader.state = .ready;
    app.upgrader.ready_since_ms = 10_000;
    app.test_now_ms = 12_000;

    Runtime(TestApp).collectUpgradeFacts(&app);

    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqual(@as(usize, 0), app.prepare_count);
    try std.testing.expectEqual(@as(usize, 0), app.relaunch_path_len);
}

test "app_upgrade_runtime auto-restart waits until update state is ready" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .downloading;
    app.test_now_ms = 10_000;

    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    try std.testing.expect(app.upgrader.ready_since_ms == null);

    app.upgrader.state = .ready;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqual(@as(?i64, 10_000), app.upgrader.ready_since_ms);

    app.test_now_ms = 12_000;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
}

test "app_upgrade_runtime waits quiet time after .ready even when idle for a long time" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .downloading;
    app.upgrader.last_user_input_ms = 1_000;
    app.test_now_ms = 100_000;

    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    // .ready lands after a long idle period: must draw notice first and wait
    // the full quiet window after .ready before restarting.
    app.upgrader.state = .ready;
    app.upgrader.render_dirty = true;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqual(@as(usize, 1), app.shell.render_requests.footer_count);
    try std.testing.expectEqual(@as(?i64, 100_000), app.upgrader.ready_since_ms);

    app.test_now_ms = 101_999;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    app.test_now_ms = 102_000;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
}

test "app_upgrade_runtime auto-restart holds while a turn is running" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.turn_running = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while a subagent has a pending prompt" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    var subagent = TestChild{ .agent = .{ .role = .subagent } };
    try app.child_agents.append(app.alloc, &subagent);
    subagent.agent.submission.pending = 1;
    app.upgrader.state = .ready;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.child_agents.items[0].agent.submission.pending = null;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while a restart already waits" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    app.upgrader.restart = .waiting;

    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqual(@as(usize, 0), app.prepare_count);
    try std.testing.expectEqual(auto_upgrade.RestartWait.waiting, app.upgrader.restart);
}

test "app_upgrade_runtime auto-restart holds while prompts are queued" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.main_agent.worker.queued_count = 1;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.main_agent.worker.queued_count = 0;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while composer has draft text" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    try app.input_runtime.edit_state.input.appendSlice(app.alloc, "draft");

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.input_runtime.edit_state.input.clearRetainingCapacity();
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while a paste is active" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.input_runtime.paste.begin(.composer, 1024);

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.input_runtime.paste.finishHandled();
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while pending images exist" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    try app.main_agent.pending_images.append(app.alloc, 1);

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.main_agent.pending_images.clearRetainingCapacity();
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while a sent prompt waits to go out" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.main_agent.submission.pending = 1;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.main_agent.submission.pending = null;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while a question is open" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.main_agent.question_prompt.active = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.main_agent.question_prompt.active = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while an approval is open" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.main_agent.approval_prompt.active = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.main_agent.approval_prompt.active = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds during API key entry" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.auth.api_key_entry = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.auth.api_key_entry = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while subagent view is open" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.subagents.view_active = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.subagents.view_active = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while session picker is open" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.main_agent.session_persistence.session_picker.active = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.main_agent.session_persistence.session_picker.active = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while full transcript screen is open" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.terminal.full_transcript_active = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.terminal.full_transcript_active = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while a terminal key sequence is pending" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.terminal_input_runtime.terminal_action_pending = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.terminal_input_runtime.terminal_action_pending = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while the theme monitor or the cursor probe holds a key's bytes" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    // A lone Esc they hold as the start of a terminal reply, with nothing
    // in the escape decoder.
    app.terminal_input_runtime.input_pending = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.terminal_input_runtime.input_pending = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while deferred session input is waiting" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    try std.testing.expect(try app.terminal_input_runtime.inner.deferSessionInputByte(app.alloc, 'x', 64));

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            _ = target.terminal_input_runtime.inner.discardDeferredSessionInput();
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while another agent needs the user" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.needs_user_elsewhere = .{ .name = "reviewer", .doing = .needs_approval };

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.needs_user_elsewhere = null;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while another instance has queued prompts" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.queued_elsewhere = "fx 2";

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.queued_elsewhere = null;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while a background shell session runs" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.main_agent.managed_executions.running = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.main_agent.managed_executions.running = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while a child background shell session runs" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    var child = TestChild{};
    child.agent.managed_executions.running = true;
    try app.child_agents.append(app.alloc, &child);
    app.upgrader.state = .ready;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.child_agents.items[0].agent.managed_executions.running = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds while a tty session runs" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.terminal_client.running = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.terminal_client.running = false;
        }
    }.clear);
}

test "app_upgrade_runtime auto-restart holds during the quiet time after a key press" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.upgrader.ready_since_ms = 1_000;
    app.upgrader.last_user_input_ms = 10_000;
    app.test_now_ms = 11_999;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.test_now_ms = 12_000;
        }
    }.clear);
}

test "app_upgrade_runtime parses idle quiet time override" {
    try std.testing.expectEqual(@as(i64, 2000), idle_restart_quiet_ms);
    try std.testing.expectEqual(idle_restart_quiet_ms, parseIdleRestartQuietMs(null));
    try std.testing.expectEqual(idle_restart_quiet_ms, parseIdleRestartQuietMs("0"));
    try std.testing.expectEqual(idle_restart_quiet_ms, parseIdleRestartQuietMs("-5"));
    try std.testing.expectEqual(idle_restart_quiet_ms, parseIdleRestartQuietMs("fast"));
    try std.testing.expectEqual(@as(i64, 150), parseIdleRestartQuietMs("150"));
    try std.testing.expectEqual(@as(i64, 3_600_000), parseIdleRestartQuietMs("3600000"));
}

test "app_upgrade_runtime idle auto-restart does not repeat failed relaunch notices" {
    var app = TestApp{
        .alloc = std.testing.allocator,
        .session_id = null,
    };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.upgrader.ready_since_ms = 10_000;
    app.test_now_ms = 12_000;

    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
    try std.testing.expect(app.upgrader.auto_restart_failed);

    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
}

test "app_upgrade_runtime idle auto-restart reports catch-arm failure once and suppresses retries" {
    var app = TestApp{
        .alloc = std.testing.allocator,
        .session_id = null,
        .notice_fail_once = true,
    };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.upgrader.ready_since_ms = 10_000;
    app.test_now_ms = 12_000;

    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);
    try std.testing.expect(app.upgrader.auto_restart_failed);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqual(@as(?types.NoticeTone, .@"error"), app.last_notice_tone);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "WriteNoticeFailed") != null);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "ctrl+g") != null);

    // Next tick must not repeat the notice or retry.
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);

    // If writing the catch-arm notice itself also fails, it is swallowed without retrying.
    var failing = TestApp{
        .alloc = std.testing.allocator,
        .session_id = null,
        .notice_fail_always = true,
    };
    defer failing.deinit();
    failing.upgrader.state = .ready;
    failing.upgrader.ready_since_ms = 10_000;
    failing.test_now_ms = 12_000;

    Runtime(TestApp).collectUpgradeFacts(&failing);
    try std.testing.expect(failing.upgrader.auto_restart_failed);
    try std.testing.expectEqual(@as(usize, 0), failing.notice_count);
}

test "app_upgrade_runtime auto-restart holds while an instance turn runs" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.turn_running = false;
        }
    }.clear);
}

fn captureStashText(alloc: std.mem.Allocator, text: []const u8) !composer_stash.State {
    var temp = core_input_runtime.Runtime{};
    defer temp.deinit(alloc);
    try temp.edit_state.input.appendSlice(alloc, text);
    return composer_stash.State.capture(temp.composerStashView());
}

/// Leaves `input`'s composer empty while history browsing keeps `text` set
/// aside, which Down would bring back.
fn setBrowsedDraft(alloc: std.mem.Allocator, input: *core_input_runtime.Runtime, text: []const u8) !void {
    try input.composer_history.installTextEntries(alloc, &.{"history entry"});
    input.composer_history.index = 0;
    input.composer_history.draft = .{};
    try input.composer_history.draft.?.text.appendSlice(alloc, text);
}

/// A stash whose composer is empty while history browsing keeps `text` set
/// aside, which Down would bring back.
fn captureStashBrowsedDraft(alloc: std.mem.Allocator, text: []const u8) !composer_stash.State {
    var temp = core_input_runtime.Runtime{};
    defer temp.deinit(alloc);
    try setBrowsedDraft(alloc, &temp, text);
    return composer_stash.State.capture(temp.composerStashView());
}

test "app_upgrade_runtime auto-restart holds while any menu, picker, or catalog is active" {
    const cases = [_]struct {
        open: *const fn (*TestApp) void,
        close: *const fn (*TestApp) void,
    }{
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.help_menu.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.help_menu.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.settings_menu.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.settings_menu.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.statusline_menu.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.statusline_menu.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.info_panel.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.info_panel.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.effort_menu.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.effort_menu.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.usage_menu.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.usage_menu.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.workspace_menu.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.input_runtime.workspace_menu.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.model_cache.menu.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.model_cache.menu.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.skills.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.skills.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.main_agent.session_persistence.session_picker.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.main_agent.session_persistence.session_picker.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.main_agent.session_persistence.fork_menu.active_flag = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.main_agent.session_persistence.fork_menu.active_flag = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.instances.agents_menu.open = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.instances.agents_menu.open = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.mcp.host_menu.active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.mcp.host_menu.active = false;
                }
            }.f,
        },
        .{
            .open = struct {
                fn f(a: *TestApp) void {
                    a.auth.picker_active = true;
                }
            }.f,
            .close = struct {
                fn f(a: *TestApp) void {
                    a.auth.picker_active = false;
                }
            }.f,
        },
    };
    for (cases) |case| {
        var app = TestApp{ .alloc = std.testing.allocator };
        defer app.deinit();
        app.upgrader.state = .ready;
        case.open(&app);
        try expectAutoRestartHeldUntilCleared(&app, case.close);
    }
}

test "app_upgrade_runtime auto-restart holds while any stashed or off-screen draft is non-empty" {
    const alloc = std.testing.allocator;
    // Every model picker's set-aside draft holds it: Ctrl+P's, a card's, and
    // a worker's Gemini API key prompt's.
    for (std.enums.values(core_input_runtime.ModelPicker)) |picker| {
        var app = TestApp{ .alloc = alloc };
        defer app.deinit();
        app.upgrader.state = .ready;
        app.input_runtime.model_picker_draft = .{ .picker = picker, .draft = try captureStashText(alloc, "picker draft") };
        try expectAutoRestartHeldUntilCleared(&app, struct {
            fn clear(a: *TestApp) void {
                if (a.input_runtime.model_picker_draft) |*d| d.draft.deinit(a.alloc);
                a.input_runtime.model_picker_draft = null;
            }
        }.clear);
    }
    {
        var app = TestApp{ .alloc = alloc };
        defer app.deinit();
        app.upgrader.state = .ready;
        app.instances.agents_menu.draft = try captureStashText(alloc, "agents menu draft");
        try expectAutoRestartHeldUntilCleared(&app, struct {
            fn clear(a: *TestApp) void {
                if (a.instances.agents_menu.draft) |*d| d.deinit(a.alloc);
                a.instances.agents_menu.draft = null;
            }
        }.clear);
    }
    {
        var app = TestApp{ .alloc = alloc };
        defer app.deinit();
        app.upgrader.state = .ready;
        app.main_screen.draft = try captureStashText(alloc, "main off-screen draft");
        try expectAutoRestartHeldUntilCleared(&app, struct {
            fn clear(a: *TestApp) void {
                a.main_screen.draft.deinit(a.alloc);
            }
        }.clear);
    }
    {
        var app = TestApp{ .alloc = alloc };
        defer app.deinit();
        app.upgrader.state = .ready;
        var child = TestChild{};
        child.screen.draft = try captureStashText(alloc, "child off-screen draft");
        try app.child_agents.append(alloc, &child);
        try expectAutoRestartHeldUntilCleared(&app, struct {
            fn clear(a: *TestApp) void {
                a.child_agents.items[0].screen.draft.deinit(a.alloc);
            }
        }.clear);
    }
}

test "app_upgrade_runtime auto-restart holds while main_agent has pending images and a child agent is on screen" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    try app.main_agent.pending_images.append(alloc, 1);
    var child = TestChild{};
    try app.child_agents.append(alloc, &child);
    app.screen_owner = &child.agent;

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(a: *TestApp) void {
            a.main_agent.pending_images.clearRetainingCapacity();
        }
    }.clear);
}

test "app_upgrade_runtime ctrl+g waits for idle while main_agent has pending images and a child agent is on screen" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    try app.main_agent.pending_images.append(alloc, 1);
    var child = TestChild{};
    try app.child_agents.append(alloc, &child);
    app.screen_owner = &child.agent;

    // Ctrl+G never refuses: the images off screen hold the restart until idle.
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, agents.screenAgentOf(&app), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    app.main_agent.pending_images.clearRetainingCapacity();
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime ctrl+g waits for idle while another instance keeps an off-screen draft" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    var child = TestChild{};
    child.screen.draft = try captureStashText(alloc, "off-screen draft");
    try app.child_agents.append(alloc, &child);

    // Ctrl+G never refuses: the draft holds the restart until it is cleared.
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, agents.screenAgentOf(&app), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    child.screen.draft.deinit(alloc);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime ctrl+g waits for idle while input_runtime keeps a stashed draft" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.input_runtime.usage_draft = try captureStashText(alloc, "usage stashed draft");

    // Ctrl+G never refuses: the stashed draft holds the restart until it is cleared.
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, agents.screenAgentOf(&app), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    if (app.input_runtime.usage_draft) |*draft| draft.deinit(alloc);
    app.input_runtime.usage_draft = null;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime ctrl+g waits for idle while another instance keeps a draft its history browsing set aside" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    var child = TestChild{};
    child.screen.draft = try captureStashBrowsedDraft(alloc, "browsed-away draft");
    try app.child_agents.append(alloc, &child);

    // Ctrl+G never refuses: the browsed-away draft holds the restart until it is cleared.
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, agents.screenAgentOf(&app), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    child.screen.draft.deinit(alloc);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime ctrl+g waits for idle while input_runtime keeps a stashed draft its history browsing set aside" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.input_runtime.model_picker_draft = .{ .picker = .agent_choice, .draft = try captureStashBrowsedDraft(alloc, "browsed-away draft") };

    // Ctrl+G never refuses: the browsed-away draft holds the restart until it is cleared.
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, agents.screenAgentOf(&app), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    if (app.input_runtime.model_picker_draft) |*set_aside| set_aside.draft.deinit(alloc);
    app.input_runtime.model_picker_draft = null;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime ctrl+g waits for idle while history browsing holds a draft behind the empty composer on screen" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    try setBrowsedDraft(alloc, &app.input_runtime, "browsed-away draft");

    // Ctrl+G never refuses: the browsed-away draft holds the restart until it is cleared.
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, agents.screenAgentOf(&app), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    app.input_runtime.composer_history.resetNavigation(alloc);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime waiting restart holds while history browsing holds a draft behind the empty composer on screen" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);

    // The turn holds for the restart while the person browses history over a draft.
    app.turn_held = true;
    try setBrowsedDraft(alloc, &app.input_runtime, "browsed-away draft");
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 0), app.release_count);
    try std.testing.expect(!app.should_exit);

    // The held turn is let go once the draft is gone.
    app.input_runtime.composer_history.resetNavigation(alloc);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expectEqual(@as(usize, 1), app.release_count);
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);

    // The turn returns, but a draft set aside again holds the exit.
    app.turn_running = false;
    app.turn_held = false;
    try setBrowsedDraft(alloc, &app.input_runtime, "browsed-away draft");
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    app.input_runtime.composer_history.resetNavigation(alloc);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime auto-restart holds while history browsing holds a draft behind the empty composer on screen" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    try setBrowsedDraft(alloc, &app.input_runtime, "browsed-away draft");

    try expectAutoRestartHeldUntilCleared(&app, struct {
        fn clear(target: *TestApp) void {
            target.input_runtime.composer_history.resetNavigation(target.alloc);
        }
    }.clear);
}

test "app_upgrade_runtime ctrl+g waits for idle while a child agent has pending images" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    var child = TestChild{};
    try child.agent.pending_images.append(alloc, 1);
    try app.child_agents.append(alloc, &child);

    // Ctrl+G never refuses: the images hold the restart until they are cleared.
    var deps_state = TestDepsState{};
    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, agents.screenAgentOf(&app), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    child.agent.pending_images.clearRetainingCapacity();
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "B1921: finishWaitingRestart holds while an off-screen draft exists and exits once cleared" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    app.main_agent.stream.active = true;
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);

    app.turn_running = false;
    var child = TestChild{};
    child.screen.draft = try captureStashText(alloc, "off-screen draft");
    try app.child_agents.append(alloc, &child);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    app.child_agents.items[0].screen.draft.deinit(alloc);
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "B1921: finishWaitingRestart holds while a stashed draft exists and exits once cleared" {
    const alloc = std.testing.allocator;
    var app = TestApp{ .alloc = alloc };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    app.main_agent.stream.active = true;
    var deps_state = TestDepsState{};

    const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.waiting, outcome);

    app.turn_running = false;
    app.input_runtime.usage_draft = try captureStashText(alloc, "usage stashed draft");
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    if (app.input_runtime.usage_draft) |*draft| draft.deinit(alloc);
    app.input_runtime.usage_draft = null;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(app.should_exit);
}

test "B1921: child pending submission alone vs combined with stashed draft notice precedence" {
    const alloc = std.testing.allocator;
    // (a) A child's pending submission alone names the waiting prompt, and
    // Ctrl+G waits for idle instead of refusing.
    {
        var app = TestApp{ .alloc = alloc };
        defer app.deinit();
        app.upgrader.state = .ready;
        var child = TestChild{};
        child.agent.submission.pending = 1;
        try app.child_agents.append(alloc, &child);

        try std.testing.expectEqualStrings(
            "update is unavailable while a sent prompt waits to go out",
            Runtime(TestApp).draftNotice(&app, agents.screenAgentOf(&app)).?,
        );
        var deps_state = TestDepsState{};
        const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, agents.screenAgentOf(&app), deps_state.deps());
        try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
        try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
        try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
        try std.testing.expect(!app.should_exit);
    }

    // (b) Combined with a stashed draft, the stashed-draft notice takes precedence.
    {
        var app = TestApp{ .alloc = alloc };
        defer app.deinit();
        app.upgrader.state = .ready;
        var child = TestChild{};
        child.agent.submission.pending = 1;
        try app.child_agents.append(alloc, &child);
        app.input_runtime.usage_draft = try captureStashText(alloc, "usage stashed draft");

        try std.testing.expectEqualStrings(
            "submit or clear the prompt on another screen before updating",
            Runtime(TestApp).draftNotice(&app, agents.screenAgentOf(&app)).?,
        );
        var deps_state = TestDepsState{};
        const outcome = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, agents.screenAgentOf(&app), deps_state.deps());
        try std.testing.expectEqual(ApplyOutcome.waiting, outcome);
        try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
        try std.testing.expectEqualStrings(restart_when_idle_notice, app.notices.items);
        try std.testing.expect(!app.should_exit);
    }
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

    // The prompt goes out: the held turns are let go once it is queued, and
    // the relaunch and the handoff Ctrl+G prepared stay. The yields are not
    // cancelled here, so the queued steering cancels them first.
    try std.testing.expectEqual(PromptRestart.go_release_held_turns, Runtime(TestApp).restartWhenIdleForPrompt(&app));
    try std.testing.expectEqual(auto_upgrade.RestartWait.when_idle, app.upgrader.restart);
    try std.testing.expectEqual(@as(usize, 0), app.cancel_yield_count);
    try std.testing.expectEqual(@as(usize, 0), app.cancel_handoff_count);
    try std.testing.expect(app.agent().upgrade_handoff);
    try std.testing.expectEqual(PromptRestart.go, Runtime(TestApp).restartWhenIdleForPrompt(&app));
    try std.testing.expectEqual(@as(usize, 0), app.cancel_yield_count);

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
    try std.testing.expect(Runtime(TestApp).restartWhenIdleForPrompt(&app) != .stay);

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
    try std.testing.expect(Runtime(TestApp).restartWhenIdleForPrompt(&app) != .stay);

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
    try std.testing.expect(std.mem.find(u8, app.notices.items, "restart for the update cancelled because this conversation is not safely resumable") != null);
}

test "app_upgrade_runtime cancels a restart put off until idle on Ctrl+G, and keeps a prompt only once the held turns were let go" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.upgrader.state = .ready;
    app.turn_running = true;
    var deps_state = TestDepsState{};
    _ = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expect(Runtime(TestApp).restartWhenIdleForPrompt(&app) != .stay);

    const cancelled = try Runtime(TestApp).applyReadyUpgradeWithDeps(&app, (&app).agent(), deps_state.deps());
    try std.testing.expectEqual(ApplyOutcome.restart_cancelled, cancelled);
    try std.testing.expectEqual(auto_upgrade.RestartWait.none, app.upgrader.restart);
    try std.testing.expect(!app.agent().upgrade_handoff);
    app.turn_running = false;
    Runtime(TestApp).collectUpgradeFacts(&app);
    try std.testing.expect(!app.should_exit);

    app.upgrader.restart = .releasing;
    try std.testing.expectEqual(PromptRestart.stay, Runtime(TestApp).restartWhenIdleForPrompt(&app));
    try std.testing.expectEqual(auto_upgrade.RestartWait.releasing, app.upgrader.restart);
}

const MonitorUpgradeFakeExecutions = struct {
    const Entry = struct {
        id: []const u8,
        kind: enum { stream, ordinary, scheduled, tty, stopping_stream },
        running: bool = true,
    };

    pending_admissions: usize = 0,
    entries: std.ArrayList(Entry) = .empty,

    fn deinit(self: *MonitorUpgradeFakeExecutions, alloc: std.mem.Allocator) void {
        self.entries.deinit(alloc);
    }

    pub fn hasRunningExecution(self: *const MonitorUpgradeFakeExecutions) bool {
        if (self.pending_admissions > 0) return true;
        for (self.entries.items) |entry| if (entry.running) return true;
        return false;
    }

    pub fn hasUpgradeBlockingExecution(
        self: *const MonitorUpgradeFakeExecutions,
        drainable_execution_ids: []const []const u8,
    ) bool {
        if (self.pending_admissions > 0) return true;
        var matched: usize = 0;
        for (self.entries.items) |entry| {
            const listed = blk: {
                for (drainable_execution_ids) |id| {
                    if (id.len > 0 and std.mem.eql(u8, id, entry.id)) break :blk true;
                }
                break :blk false;
            };
            if (!entry.running) {
                if (listed) return true;
                continue;
            }
            if (entry.kind != .stream or !listed) return true;
            matched += 1;
        }
        return matched != drainable_execution_ids.len;
    }
};

const MonitorUpgradeFakeAgent = struct {
    worker: TestWorker = .{},
    stream: struct { active: bool = false } = .{},
    submission: struct { pending: ?u8 = null } = .{},
    pending_images: std.ArrayList(u8) = .empty,
    question_prompt: TestToggle = .{},
    approval_prompt: TestToggle = .{},
    session_persistence: TestSessionPersistence = .{},
    managed_executions: MonitorUpgradeFakeExecutions = .{},
    monitors: monitor.Registry,
    saved_session_id: ?[]const u8 = "sess-main",
    role: agents.Role = .instance,
    upgrade_handoff: bool = false,

    fn init(alloc: std.mem.Allocator, saved_session_id: ?[]const u8, role: agents.Role) MonitorUpgradeFakeAgent {
        return .{ .monitors = .{ .alloc = alloc }, .saved_session_id = saved_session_id, .role = role };
    }

    fn deinit(self: *MonitorUpgradeFakeAgent, alloc: std.mem.Allocator) void {
        self.pending_images.deinit(alloc);
        self.managed_executions.deinit(alloc);
        self.monitors.deinit();
    }
};

const MonitorUpgradeFakeChild = struct {
    agent: MonitorUpgradeFakeAgent,
    screen: TestScreenSlot = .{},

    fn init(alloc: std.mem.Allocator, saved_session_id: ?[]const u8, role: agents.Role) MonitorUpgradeFakeChild {
        return .{ .agent = MonitorUpgradeFakeAgent.init(alloc, saved_session_id, role) };
    }

    fn deinit(self: *MonitorUpgradeFakeChild, alloc: std.mem.Allocator) void {
        self.agent.deinit(alloc);
        self.screen.draft.deinit(alloc);
    }
};

/// Minimal test host wiring the exact production shutdown-deferred contract
/// (`monitorUpgradeCandidates` + `flushMonitorRecordForSession`).
const MonitorUpgradeFakeApp = struct {
    alloc: std.mem.Allocator,
    auto_upgrade_enabled: bool = true,
    upgrader: TestUpgrader = .{},
    main_agent: MonitorUpgradeFakeAgent,
    child_agents: std.ArrayList(*MonitorUpgradeFakeChild) = .empty,
    main_screen: TestScreenSlot = .{},
    instances: struct {
        first_open: bool = true,
        agents_menu: struct { open: bool = false, draft: ?composer_stash.State = null } = .{},
    } = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: TestTerminalInputRuntime = .{},
    terminal_client: TestTerminalClient = .{},
    should_exit: bool = false,
    notices: std.ArrayList(u8) = .empty,
    prepare_count: usize = 0,
    prepare_error: ?anyerror = null,
    relaunch_error: ?error{NameTooLong} = null,
    relaunch_path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    relaunch_path_len: usize = 0,
    candidate_check_count: usize = 0,
    /// When non-null, simulates live readmission policy re-evaluation on every
    /// active stream inside `monitorUpgradeCandidates`, matching production.
    policy_allows_streams: ?bool = null,

    fn init(alloc: std.mem.Allocator) MonitorUpgradeFakeApp {
        var app: MonitorUpgradeFakeApp = .{
            .alloc = alloc,
            .main_agent = MonitorUpgradeFakeAgent.init(alloc, "sess-main", .instance),
        };
        app.upgrader.state = .ready;
        app.upgrader.ready_since_ms = 10_000;
        return app;
    }

    fn deinit(self: *MonitorUpgradeFakeApp) void {
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.main_screen.draft.deinit(self.alloc);
        if (self.instances.agents_menu.draft) |*draft| draft.deinit(self.alloc);
        self.main_agent.deinit(self.alloc);
        self.notices.deinit(self.alloc);
        self.child_agents.deinit(self.alloc);
    }

    pub fn monitorUpgradeCandidates(
        self: *MonitorUpgradeFakeApp,
        target: *MonitorUpgradeFakeAgent,
        alloc: std.mem.Allocator,
    ) std.mem.Allocator.Error!monitor.UpgradeCandidateSnapshot {
        self.candidate_check_count += 1;
        if (self.policy_allows_streams) |allowed| {
            const streams = try target.monitors.snapshotActiveStreamsForUpgrade(alloc);
            defer {
                for (streams) |s| s.deinit(alloc);
                alloc.free(streams);
            }
            for (streams) |s| _ = target.monitors.setRestartSafe(s.id, allowed);
        }
        return target.monitors.upgradeCandidateSnapshot(alloc, target.saved_session_id);
    }

    pub fn flushMonitorRecordForSession(_: *MonitorUpgradeFakeApp, _: *MonitorUpgradeFakeAgent, _: []const u8) void {}

    fn prepareResumeHandoffForUpgrade(self: *MonitorUpgradeFakeApp, _: anytype) !void {
        self.prepare_count += 1;
        if (self.prepare_error) |err| return err;
    }

    fn requestUpgradeRelaunch(self: *MonitorUpgradeFakeApp, executable_path: []const u8) !void {
        if (self.relaunch_error) |err| return err;
        if (executable_path.len > self.relaunch_path.len) return error.NameTooLong;
        @memcpy(self.relaunch_path[0..executable_path.len], executable_path);
        self.relaunch_path_len = executable_path.len;
    }

    fn requestResumeHandoffForUpgrade(_: *MonitorUpgradeFakeApp, asked: *MonitorUpgradeFakeAgent) void {
        asked.upgrade_handoff = true;
    }

    pub fn writeDomainNotice(self: *MonitorUpgradeFakeApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn addSavedSafeStream(
    alloc: std.mem.Allocator,
    target: *MonitorUpgradeFakeAgent,
    session_id: []const u8,
    exec_id: []const u8,
    safe: bool,
) ![]u8 {
    _ = try target.monitors.followSession(session_id, 1);
    const mon_id = try target.monitors.add(alloc, exec_id, "watch", "tail -f log", null);
    errdefer alloc.free(mon_id);
    if (safe) try std.testing.expect(target.monitors.setRestartSafe(mon_id, true));
    if (try target.monitors.takeChange(alloc)) |change| change.deinit(alloc);
    try target.managed_executions.entries.append(alloc, .{ .id = exec_id, .kind = .stream });
    return mon_id;
}

fn fakeScheduleRunConfig() monitor.RunConfigInput {
    return .{
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .{
                .command = "echo ok",
                .resolved_cwd = "/tmp",
                .target_os = .linux,
                .environment = .legacy,
                .monitor_kind = .scheduled,
                .monitor_every = "5m",
            },
            .source = .yolo,
        } },
    };
}

test "app_upgrade_runtime monitor upgrade relaunches eligible safe stream after quiet via shutdown-deferred path" {
    const alloc = std.testing.allocator;
    var app = MonitorUpgradeFakeApp.init(alloc);
    defer app.deinit();
    const mon_id = try addSavedSafeStream(alloc, &app.main_agent, "sess-main", "shell-1", true);
    defer alloc.free(mon_id);

    // Before quiet window elapses, candidate hook is not even called.
    var deps = TestDepsState{};
    try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 11_999, idle_restart_quiet_ms, deps.deps()));
    try std.testing.expectEqual(@as(usize, 0), app.candidate_check_count);
    try std.testing.expect(!app.should_exit);

    // Once quiet elapses, relaunch is requested and stream stays alive until shutdownForProcessExit flushes it.
    try std.testing.expect(Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
    try std.testing.expectEqual(@as(usize, 1), app.candidate_check_count);
    try std.testing.expect(app.main_agent.managed_executions.hasRunningExecution());
    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(@as(usize, 1), app.prepare_count);
    try std.testing.expectEqualStrings("/tmp/fx-upgraded", app.relaunch_path[0..app.relaunch_path_len]);
}

test "app_upgrade_runtime monitor upgrade holds on unsafe stream, changed permission, dirty state, and in-flight schedule" {
    const alloc = std.testing.allocator;
    var deps = TestDepsState{};

    // Default unsafe stream (restart_safe == false) blocks.
    {
        var app = MonitorUpgradeFakeApp.init(alloc);
        defer app.deinit();
        const mon_id = try addSavedSafeStream(alloc, &app.main_agent, "sess-main", "shell-1", false);
        defer alloc.free(mon_id);
        try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
        try std.testing.expect(!app.should_exit);
    }

    // Changed permission revoking readmission blocks a previously safe stream; dirty state and unsaved session also block.
    {
        var app = MonitorUpgradeFakeApp.init(alloc);
        defer app.deinit();
        const mon_id = try addSavedSafeStream(alloc, &app.main_agent, "sess-main", "shell-1", true);
        defer alloc.free(mon_id);

        app.policy_allows_streams = false;
        try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
        app.policy_allows_streams = true;

        app.main_agent.monitors.markUnsaved();
        try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
        if (try app.main_agent.monitors.takeChange(alloc)) |change| change.deinit(alloc);

        const buffered = try app.main_agent.monitors.ingest(alloc, mon_id, "event\n", .running, 1000, false, true);
        defer buffered.deinit(alloc);
        try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
        const posted = try app.main_agent.monitors.ingest(alloc, mon_id, "", .running, 12_000, true, true);
        defer posted.deinit(alloc);
        if (try app.main_agent.monitors.takeChange(alloc)) |change| change.deinit(alloc);

        app.main_agent.saved_session_id = null;
        try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
        try std.testing.expect(!app.should_exit);
    }

    // In-flight schedule (even after child finishes before completeScheduledRun consumes it) blocks; clean quiet schedule allows.
    {
        var app = MonitorUpgradeFakeApp.init(alloc);
        defer app.deinit();
        _ = try app.main_agent.monitors.followSession("sess-main", 1);
        const sched_id = try app.main_agent.monitors.addScheduledCommand(alloc, "shell-sched", "check", "echo ok", "5m", 300_000, 500_000, null, fakeScheduleRunConfig());
        defer alloc.free(sched_id);
        if (try app.main_agent.monitors.takeChange(alloc)) |change| change.deinit(alloc);

        // No running execution left in managed_executions, yet schedule result is unconsumed (in_flight == true): must block.
        try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
        try std.testing.expect(!app.should_exit);

        // Once settled and saved, clean quiet schedule allows relaunch.
        const settled = try app.main_agent.monitors.completeScheduledRun(alloc, sched_id, "ok\n", 0, false, 11_000, true);
        defer settled.deinit(alloc);
        if (try app.main_agent.monitors.takeChange(alloc)) |change| change.deinit(alloc);
        try std.testing.expect(Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
        try std.testing.expect(app.should_exit);
    }
}

test "app_upgrade_runtime monitor upgrade holds on pending admission, ordinary command, scheduled check, stopping stream, and TTY" {
    const alloc = std.testing.allocator;
    var deps = TestDepsState{};
    var app = MonitorUpgradeFakeApp.init(alloc);
    defer app.deinit();
    const mon_id = try addSavedSafeStream(alloc, &app.main_agent, "sess-main", "shell-1", true);
    defer alloc.free(mon_id);

    app.main_agent.managed_executions.pending_admissions = 1;
    try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
    app.main_agent.managed_executions.pending_admissions = 0;

    inline for (.{
        .{ "shell-ord", .ordinary },
        .{ "shell-sched", .scheduled },
        .{ "tty-1", .tty },
    }) |extra| {
        try app.main_agent.managed_executions.entries.append(alloc, .{ .id = extra[0], .kind = extra[1] });
        try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
        _ = app.main_agent.managed_executions.entries.pop();
    }

    // Terminal client TTY session blocks before invoking candidate check.
    const checks_before_tty = app.candidate_check_count;
    app.terminal_client.running = true;
    try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
    try std.testing.expectEqual(checks_before_tty, app.candidate_check_count);
    app.terminal_client.running = false;

    app.main_agent.managed_executions.entries.items[0].kind = .stopping_stream;
    try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
    try std.testing.expect(!app.should_exit);
}

test "app_upgrade_runtime monitor upgrade holds on draft, menu, subagents, closed first instance, and mixed instances" {
    const alloc = std.testing.allocator;
    var deps = TestDepsState{};
    var app = MonitorUpgradeFakeApp.init(alloc);
    defer app.deinit();
    const main_mon = try addSavedSafeStream(alloc, &app.main_agent, "sess-main", "shell-1", true);
    defer alloc.free(main_mon);

    // Draft and open menu block before checking candidates.
    try app.input_runtime.edit_state.input.appendSlice(alloc, "unfinished prompt");
    try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
    try std.testing.expectEqual(@as(usize, 0), app.candidate_check_count);
    app.input_runtime.edit_state.input.clearRetainingCapacity();

    app.instances.agents_menu.open = true;
    try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
    try std.testing.expectEqual(@as(usize, 0), app.candidate_check_count);
    app.instances.agents_menu.open = false;

    // Closed first instance falls back to ordinary hasRunningExecution.
    app.instances.first_open = false;
    try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
    app.instances.first_open = true;

    // Subagent running any command blocks (subagents never drain monitors).
    var subagent = MonitorUpgradeFakeChild.init(alloc, null, .subagent);
    defer subagent.deinit(alloc);
    try subagent.agent.managed_executions.entries.append(alloc, .{ .id = "shell-sub", .kind = .stream });
    try app.child_agents.append(alloc, &subagent);
    try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
    subagent.agent.managed_executions.entries.items[0].running = false;

    // Mixed instances: second instance unsafe holds; once both safe, relaunch succeeds.
    var inst2 = MonitorUpgradeFakeChild.init(alloc, "sess-2", .instance);
    defer inst2.deinit(alloc);
    const inst2_mon = try addSavedSafeStream(alloc, &inst2.agent, "sess-2", "shell-2", false);
    defer alloc.free(inst2_mon);
    try app.child_agents.append(alloc, &inst2);
    try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
    try std.testing.expect(!app.should_exit);

    try std.testing.expect(inst2.agent.monitors.setRestartSafe(inst2_mon, true));
    try std.testing.expect(Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
    try std.testing.expect(app.should_exit);
}

test "app_upgrade_runtime monitor upgrade never strands running streams when relaunch preparation fails" {
    const alloc = std.testing.allocator;
    var deps = TestDepsState{};

    // prepareResumeHandoffForUpgrade failure leaves stream running and suppresses retry.
    {
        var app = MonitorUpgradeFakeApp.init(alloc);
        defer app.deinit();
        app.prepare_error = error.SessionPersistenceUnavailable;
        const mon_id = try addSavedSafeStream(alloc, &app.main_agent, "sess-main", "shell-1", true);
        defer alloc.free(mon_id);

        try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
        try std.testing.expect(!app.should_exit);
        try std.testing.expect(app.upgrader.auto_restart_failed);
        try std.testing.expect(app.main_agent.managed_executions.hasRunningExecution());
        try std.testing.expect(app.notices.items.len > 0);
    }

    // requestUpgradeRelaunch failure leaves stream running and suppresses retry.
    {
        var app = MonitorUpgradeFakeApp.init(alloc);
        defer app.deinit();
        app.relaunch_error = error.NameTooLong;
        const mon_id = try addSavedSafeStream(alloc, &app.main_agent, "sess-main", "shell-1", true);
        defer alloc.free(mon_id);

        try std.testing.expect(!Runtime(MonitorUpgradeFakeApp).tryIdleAutoUpgrade(&app, &app.main_agent, 12_000, idle_restart_quiet_ms, deps.deps()));
        try std.testing.expect(!app.should_exit);
        try std.testing.expect(app.upgrader.auto_restart_failed);
        try std.testing.expect(app.main_agent.managed_executions.hasRunningExecution());
    }
}
