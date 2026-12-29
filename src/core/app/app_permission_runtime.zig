const std = @import("std");
const agents = @import("../agents/agents.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const app_hook_gate_runtime = @import("app_hook_gate_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_agent_runtime = @import("app_agent_runtime.zig");
const config_runtime = @import("../config/config_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const permissions = @import("../permissions/permissions.zig");
const render_request = @import("../../ui/render_request.zig");
const session_commands = @import("../session/session_commands.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const status_note = @import("../output/status_note.zig");

pub const State = struct {
    authority_mutex: std.Io.Mutex = .init,
    yolo_acknowledged: bool = false,
    yolo_acknowledgment_attempted: bool = false,
    yolo_warning: YoloWarning = .{},
};

pub const yolo_warning_text = permissions.yolo_warning_text;
pub const yolo_warning_compact_text = "Full access";
/// What a permission-mode change did. `pending`: a hook check runs, and the change applies when its answer comes (RULES H3).
pub const ModeChange = enum { applied, refused, pending };

/// Where a mode change came from. A typed `/permissions` prints its notice when the change applies; Shift+Tab prints none.
const ChangeOrigin = enum { typed, shortcut };

const yolo_warning_visible_ms: i64 = 4000;

pub fn monotonicMillis() i64 {
    const timestamp = std.Io.Clock.awake.now(io_mod.getIo());
    return @intCast(@divFloor(timestamp.nanoseconds, 1_000_000));
}

const YoloWarning = struct {
    active: bool = false,
    remaining_visible_ms: i64 = yolo_warning_visible_ms,
    visible_since_ms: ?i64 = null,

    pub fn arm(self: *YoloWarning) void {
        self.* = .{ .active = true };
    }

    pub fn clear(self: *YoloWarning) void {
        self.* = .{};
    }

    pub fn frameCommitted(self: *YoloWarning, now_ms: i64, included: bool) void {
        if (!self.active) return;
        if (included) {
            if (self.visible_since_ms == null) self.visible_since_ms = now_ms;
            return;
        }
        self.pause(now_ms);
    }

    pub fn tick(self: *YoloWarning, now_ms: i64) bool {
        if (!self.active) return false;
        const started = self.visible_since_ms orelse return false;
        const elapsed = @max(@as(i64, 0), now_ms - started);
        if (elapsed < self.remaining_visible_ms) return false;
        self.active = false;
        self.remaining_visible_ms = 0;
        self.visible_since_ms = null;
        return true;
    }

    fn pause(self: *YoloWarning, now_ms: i64) void {
        const started = self.visible_since_ms orelse return;
        const elapsed = @max(@as(i64, 0), now_ms - started);
        self.remaining_visible_ms = @max(@as(i64, 0), self.remaining_visible_ms - elapsed);
        self.visible_since_ms = null;
        if (self.remaining_visible_ms == 0) self.active = false;
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        /// Whether this app runs subagents with modes of their own.
        const own_mode_supported = blk: {
            if (!@hasField(App, "main_agent") or !@hasField(App, "screen_owner")) break :blk false;
            const Agent = @FieldType(App, "main_agent");
            break :blk @hasField(Agent, "permission_mode") and @hasField(Agent, "child_run");
        };

        /// Whether this app keeps each instance's permission mode and session
        /// approvals on the instance. Test apps without instances keep
        /// them on the engine.
        const per_instance = own_mode_supported and
            agents.hasAgentField(App, "session_grants") and agents.hasAgentField(App, "role");

        /// Whether `agent` is a subagent, whose permission mode is its own.
        fn isSubagent(app: anytype, agent: anytype) bool {
            if (comptime !own_mode_supported) return false;
            if (comptime agents.hasAgentField(App, "role")) return agent.role == .subagent;
            return agent != &app.main_agent;
        }

        /// The instance whose permission mode and session approvals `agent`
        /// uses: itself, or for a subagent the instance at the top of its
        /// tree. Tool checks on worker threads ask here, so it reads the
        /// root the subagent recorded before its first turn rather than
        /// walking the instances. A subagent not yet bound to a host uses
        /// the first slot, which stays valid after the first instance closes.
        fn permissionOwner(app: anytype, agent: anytype) @TypeOf(agent) {
            if (isSubagent(app, agent)) {
                if (comptime @hasField(@TypeOf(agent.*), "root_instance")) if (agent.root_instance) |root| return root;
                return &app.main_agent;
            }
            return agent;
        }

        /// Instance `owner`'s own mode, or the engine's in an app
        /// without instances.
        fn instanceMode(app: anytype, owner: anytype) types.PermissionMode {
            if (comptime per_instance) return owner.permission_mode orelse .ask;
            return app.permission_engine.mode;
        }

        fn lockAuthority(app: anytype) void {
            if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            }
        }

        fn unlockAuthority(app: anytype) void {
            if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.unlock(io_mod.getIo());
            }
        }

        /// Takes the authority lock only when it is free, and says whether it did.
        fn tryLockAuthority(app: anytype) bool {
            if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                return app.permission_state.authority_mutex.tryLock();
            }
            return true;
        }

        /// The permission mode of the agent on screen, for main-loop screen
        /// code.
        pub fn currentMode(app: anytype) types.PermissionMode {
            return modeOf(app, agents.screenAgentOf(app));
        }

        /// `agent`'s permission mode: an instance's own, or a subagent's as
        /// its tool calls resolve it: the one chosen on its screen, else the
        /// stricter of its profile's and its parent's current one. A subagent whose
        /// run can't resolve it shows the mode the run was admitted with,
        /// and one with no run its root instance's. Never call it for a
        /// subagent while holding the authority lock, which resolving a
        /// subagent's mode takes; an instance's takes no lock.
        pub fn modeOf(app: anytype, agent: anytype) types.PermissionMode {
            if (comptime !@hasField(App, "permission_engine")) return .ask;
            if (comptime own_mode_supported) if (isSubagent(app, agent)) {
                if (agent.permission_mode) |own| return own;
                if (agent.child_run) |*run| return run.authority_resolver.currentMode(app.alloc, run.child_id) catch
                    run.admission.permission_mode;
            };
            return instanceMode(app, permissionOwner(app, agent));
        }

        /// Sets instance `agent`'s mode at startup or launch, before its
        /// worker runs, so without the lock or a queue sync.
        pub fn initMode(app: *App, agent: *AppAgent, mode: types.PermissionMode) void {
            if (comptime per_instance) {
                agent.permission_mode = mode;
            } else {
                app.permission_engine.mode = mode;
            }
        }

        /// The list of session approvals `agent`'s tool calls use. A subagent's
        /// worker adds to it, which can move it, so only a caller that holds the
        /// authority lock may use what this returns, and only until it lets go.
        /// Every other reader takes a copy: `copyGrants`, `liveGrants`, or
        /// `liveGrantCount`.
        pub fn grantsLocked(app: anytype, agent: anytype) []const types.PermissionGrant {
            if (comptime per_instance) return permissionOwner(app, agent).session_grants.items;
            return app.permission_engine.grants.items;
        }

        /// A copy of `agent`'s session approvals in `alloc`, taken under the
        /// authority lock that every write to the list holds. The caller owns it
        /// and frees it with `types.freePermissionGrantSlice`, or with `alloc`
        /// when that is an arena.
        pub fn copyGrants(app: anytype, agent: anytype, alloc: std.mem.Allocator) ![]types.PermissionGrant {
            lockAuthority(app);
            defer unlockAuthority(app);
            return types.dupePermissionGrantSlice(alloc, grantsLocked(app, agent));
        }

        /// As `copyGrants`, but never waits: null while another thread holds the
        /// authority lock, so a crash report can say so instead of blocking
        /// (`RULES.md` D10).
        pub fn tryCopyGrants(app: anytype, agent: anytype, alloc: std.mem.Allocator) !?[]types.PermissionGrant {
            if (!tryLockAuthority(app)) return null;
            defer unlockAuthority(app);
            return try types.dupePermissionGrantSlice(alloc, grantsLocked(app, agent));
        }

        /// `own`, a turn's list of approvals, followed by a copy of `agent`'s
        /// instance's taken under the authority lock now. A turn that has no
        /// run authority of its own checks and executes against this, so it
        /// reads what the instance holds at that moment and not only what the
        /// turn was given when it began or answered. `own`'s entries stay the
        /// caller's. The copy is in `arena`, which frees all of it: one slice
        /// and two strings for each of the instance's approvals.
        pub fn copyGrantsAfter(app: anytype, agent: anytype, arena: std.mem.Allocator, own: []const types.PermissionGrant) ![]types.PermissionGrant {
            lockAuthority(app);
            defer unlockAuthority(app);
            const live = grantsLocked(app, agent);
            const merged = try arena.alloc(types.PermissionGrant, own.len + live.len);
            @memcpy(merged[0..own.len], own);
            for (live, merged[own.len..]) |grant, *slot| slot.* = try types.dupePermissionGrant(arena, grant);
            return merged;
        }

        /// How many of `agent`'s session approvals still apply, counted under
        /// the authority lock.
        pub fn liveGrantCount(app: anytype, agent: anytype) usize {
            lockAuthority(app);
            defer unlockAuthority(app);
            return permissions.liveSessionGrantCount(grantsLocked(app, agent));
        }

        /// The session approvals that still apply, for display, copied in
        /// `alloc` under the authority lock like `copyGrants`: the slice and
        /// its strings are the caller's, to free with
        /// `types.freePermissionGrantSlice`, or with `alloc` when that is an
        /// arena.
        pub fn liveGrants(app: anytype, agent: anytype, alloc: std.mem.Allocator) ![]types.PermissionGrant {
            lockAuthority(app);
            defer unlockAuthority(app);
            const live = try permissions.liveSessionGrants(alloc, grantsLocked(app, agent));
            defer alloc.free(live);
            return types.dupePermissionGrantSlice(alloc, live);
        }

        /// Records an "always" approval from `agent`'s turn on its
        /// permission owner.
        pub fn allowForSession(app: *App, agent: *AppAgent, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
            lockAuthority(app);
            defer unlockAuthority(app);
            if (comptime per_instance) {
                try permissions.allowToolForSession(app.alloc, &permissionOwner(app, agent).session_grants, tool_name, target_path, shell_epoch);
            } else {
                try app.permission_engine.allow(app.alloc, tool_name, target_path, shell_epoch);
            }
        }

        /// Records, at once, an "always" approval `agent`'s turn just gave, on
        /// its worker's thread. Every agent of the instance reads the instance's
        /// list at its next check, and a subagent's next call may run before
        /// the main loop handles the event that carries the same approval. The
        /// main loop records it again then, and the list keeps one row, since
        /// `allowToolForSession` skips an approval the list already allows.
        pub fn allowAtOnce(app: *App, agent: *AppAgent, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
            if (comptime !per_instance) return;
            try allowForSession(app, agent, tool_name, target_path, shell_epoch);
        }

        /// Drops `agent`'s session approvals when its session ends: they
        /// last one session, and only its own end.
        pub fn clearSessionGrants(app: *App, agent: *AppAgent) void {
            lockAuthority(app);
            defer unlockAuthority(app);
            if (comptime per_instance) {
                permissions.clearAllowedTools(app.alloc, &permissionOwner(app, agent).session_grants);
            } else {
                app.permission_engine.clear(app.alloc);
            }
        }

        /// Frees `agent`'s session approvals when the agent goes. It takes no
        /// lock: the agent's worker and the worker of every subagent in its
        /// tree have been joined first, as `closeTree` and `shutdownChildren`
        /// do before they free the agent, so nothing else reads or writes them.
        pub fn deinitSessionGrants(app: *App, agent: *AppAgent) void {
            if (comptime !per_instance) return;
            permissions.clearAllowedTools(app.alloc, &agent.session_grants);
            agent.session_grants.deinit(app.alloc);
        }

        /// What `agent`'s screen reports of its permissions.
        const View = struct {
            /// Its permission owner's mode.
            mode: types.PermissionMode,
        };

        /// The permission state `agent`'s screen reports. Its approvals are not
        /// part of it, because a copy of the list's header would outlive the
        /// lock; read them with `copyGrants` or `liveGrantCount`.
        pub fn viewOf(app: anytype, agent: anytype) View {
            if (comptime !per_instance) return .{ .mode = app.permission_engine.mode };
            return .{ .mode = instanceMode(app, permissionOwner(app, agent)) };
        }

        /// Session-scoped mode change: applies the mode and syncs queued
        /// prompts without touching the persisted preference. On a subagent
        /// it sets that subagent's own mode, which its live checks resolve on
        /// each tool call.
        pub fn setMode(app: *App, agent: *AppAgent, mode: types.PermissionMode) void {
            if (comptime own_mode_supported) if (isSubagent(app, agent)) {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                agent.permission_mode = mode;
                app.permission_state.authority_mutex.unlock(io_mod.getIo());
                debug_trace.eventf("host", "agent_permission_mode_set", .{}, "mode={s}", .{@tagName(mode)});
                return;
            };
            lockAuthority(app);
            const old_mode = if (comptime per_instance) instanceMode(app, agent) else app.permission_engine.mode;
            if (comptime per_instance) {
                agent.permission_mode = mode;
            } else {
                app.permission_engine.mode = mode;
            }
            if (comptime agents.hasAgentField(App, "permission_mode_chosen")) agent.permission_mode_chosen = true;
            unlockAuthority(app);
            if (comptime @hasDecl(App, "noteIntercomPermissionModeChanged")) {
                app.noteIntercomPermissionModeChanged(agent, old_mode, mode);
            }
            updateYoloWarningForMode(app);
            syncQueuedPermissionSnapshot(app, agent);
        }

        /// A fork that opens in an instance of its own takes `source`'s mode
        /// and whether the person chose it, as an in-place fork keeps its
        /// agent's (`forkAtSelection` in `app_session_runtime.zig`),
        /// never the launch's. Runs before the fork's worker starts.
        pub fn carryForkMode(app: *App, source: *AppAgent, fork: *AppAgent) void {
            if (comptime !per_instance) return;
            lockAuthority(app);
            defer unlockAuthority(app);
            const owner = permissionOwner(app, source);
            fork.permission_mode = owner.permission_mode;
            if (comptime agents.hasAgentField(App, "permission_mode_chosen")) fork.permission_mode_chosen = owner.permission_mode_chosen;
        }

        /// Whether the person chose `agent`'s instance mode in this run
        /// (`setMode`, or the reset), rather than startup or a profile.
        pub fn chosenMode(app: *App, agent: *AppAgent) bool {
            if (comptime !per_instance or !agents.hasAgentField(App, "permission_mode_chosen")) return false;
            lockAuthority(app);
            defer unlockAuthority(app);
            return permissionOwner(app, agent).permission_mode_chosen;
        }

        pub fn initializeYoloWarning(app: *App) void {
            updateYoloWarningForMode(app);
        }

        pub fn yoloWarningActive(app: *const App) bool {
            return app.permission_state.yolo_warning.active;
        }

        pub fn tick(app: *App, now_ms: i64) void {
            if (app.permission_state.yolo_warning.tick(now_ms)) {
                app.shell.render_requests.request(.footer);
            }
        }

        pub fn noteFrameCommitted(app: *App, now_ms: i64, warning_included: bool) void {
            if (comptime !@hasField(App, "permission_state")) return;
            const was_active = app.permission_state.yolo_warning.active;
            app.permission_state.yolo_warning.frameCommitted(now_ms, warning_included);
            if (!was_active or !warning_included) return;
            if (app.permission_state.yolo_acknowledged or
                app.permission_state.yolo_acknowledgment_attempted)
            {
                return;
            }
            app.permission_state.yolo_acknowledgment_attempted = true;
            persistYoloAcknowledgment(app);
        }

        /// Snapshots `agent`'s live permission state: its permission owner's
        /// mode.
        pub fn livePermissionSnapshot(app: *App, agent: anytype) worker_runtime.PermissionSnapshot {
            lockAuthority(app);
            defer unlockAuthority(app);
            return .{
                .mode = instanceMode(app, permissionOwner(app, agent)),
            };
        }

        /// The mode chosen on subagent `agent`'s own screen, if any. `setMode`
        /// writes it on the UI thread under the authority lock while the
        /// subagent's worker reads it, so this read takes the lock too. Never
        /// call it while holding the lock.
        pub fn screenModeOf(app: *App, agent: *AppAgent) ?types.PermissionMode {
            if (comptime !agents.hasAgentField(App, "permission_mode")) return null;
            lockAuthority(app);
            defer unlockAuthority(app);
            return agent.permission_mode;
        }

        /// The permission rules, copied under the authority lock: an
        /// `/allowlist` reload frees the live rules on the UI thread while a
        /// worker's tool call reads them. The caller owns the copy, in `alloc`.
        pub fn rulesCopy(app: *App, alloc: std.mem.Allocator) std.mem.Allocator.Error!types.PermissionRuleSet {
            lockAuthority(app);
            defer unlockAuthority(app);
            return types.dupePermissionRuleSet(alloc, app.permission_engine.rules);
        }

        /// The rules every MCP path reads for `agent` (`permissions.mcpRules`),
        /// copied under the authority lock: an `/allowlist` reload frees the
        /// live rules on the UI thread. The caller owns the copy, in `alloc`.
        pub fn mcpRulesCopy(app: *App, agent: anytype, alloc: std.mem.Allocator) std.mem.Allocator.Error!types.PermissionRuleSet {
            lockAuthority(app);
            defer unlockAuthority(app);
            const mode = instanceMode(app, permissionOwner(app, agent));
            return types.dupePermissionRuleSet(alloc, permissions.mcpRules(mode, app.permission_engine.rules));
        }

        fn selectMode(app: *App, agent: *AppAgent, mode: types.PermissionMode) !void {
            _ = try trySelectMode(app, agent, mode, .shortcut);
        }

        /// Sets `mode` and saves it, as `selectMode` does. When a ConfigChange hook would run for the change,
        /// the change waits for its answer: the result is `pending`, and `finishGatedChange` applies or shows it on a
        /// later tick (RULES H3). `refused` means a hook refused it or another change already waits; nothing changed then.
        pub fn trySelectMode(app: *App, agent: *AppAgent, mode: types.PermissionMode, origin: ChangeOrigin) !ModeChange {
            const current = modeOf(app, agent);
            if (mode != current) {
                if (try gateModeChange(app, agent, .{
                    .old = current,
                    .target = mode,
                    .reset = false,
                    .typed = origin == .typed,
                })) |outcome| return outcome;
            }
            try applySelectMode(app, agent, mode);
            return .applied;
        }

        /// The steps of a mode change that no hook refused: set it, save it, and finish the preference.
        fn applySelectMode(app: *App, agent: *AppAgent, mode: types.PermissionMode) !void {
            setMode(app, agent, mode);
            if (comptime @hasDecl(App, "persistAcceptedPermissionMode")) {
                try app.persistAcceptedPermissionMode(mode);
            }
            try finalizeModePreference(app);
        }

        pub fn toggleMode(app: *App, agent: *AppAgent) !void {
            if (comptime !@hasField(App, "permission_engine")) return;
            try selectMode(app, agent, switch (modeOf(app, agent)) {
                .ask => .auto,
                .auto => .yolo,
                .yolo => .ask,
            });
        }

        /// `/permissions reset` on `agent`'s screen: its permission owner goes
        /// back to ask with no session approvals. The mode change the reset makes
        /// (to ask) waits for a ConfigChange hook as `trySelectMode` does.
        /// `refused` means nothing changed.
        pub fn tryReset(app: *App, agent: *AppAgent, origin: ChangeOrigin) !ModeChange {
            const current = modeOf(app, agent);
            if (current != .ask) {
                if (try gateModeChange(app, agent, .{
                    .old = current,
                    .target = .ask,
                    .reset = true,
                    .typed = origin == .typed,
                })) |outcome| return outcome;
            }
            try resetNow(app, agent);
            return .applied;
        }

        /// Starts the hook check for a mode change. Null when no trusted hook would run for it: the caller applies the change
        /// now. `.pending` when the check started. `.refused` when another change waits, or the check could not start: the change
        /// fails closed, with a notice (RULES S1).
        fn gateModeChange(app: *App, agent: *AppAgent, change: app_hook_gate_runtime.PermissionModeChange) !?ModeChange {
            if (comptime !@hasField(App, "hook_gate")) return null;
            const lifecycle = app_agent_runtime.Runtime(App).lifecycleContext(app, agent);
            const session_id = app_session_runtime.Runtime(App).activeSessionId(agent);
            const started = app.hook_gate.begin(lifecycle, .{ .permission_mode = change }, @intFromPtr(agent), session_id) catch |err| {
                switch (err) {
                    error.HookGateBusy => writeChangeNotice(app, "A hook check is still running. Press Esc twice to stop it."),
                    else => {
                        debug_trace.logf("hooks", "refused the permission mode change: its hook check could not start: {s}", .{@errorName(err)});
                        writeChangeNotice(app, "The permission mode change was refused: its hook check could not start.");
                    },
                }
                return .refused;
            };
            return if (started) .pending else null;
        }

        /// Applies or shows a finished permission-mode check, on the UI thread (RULES H3). The change applies to the screen
        /// agent of the session it was made in (`gatedTarget`). If either changed or the agent closed meanwhile, the
        /// change is dropped and the person is told why.
        pub fn finishGatedChange(app: *App, taken: *app_hook_gate_runtime.Taken) !void {
            const agent = switch (app_agent_runtime.gatedTarget(app, taken)) {
                .agent => |agent| agent,
                .dropped => |reach| {
                    debug_trace.logf("hooks", "dropped the permission mode change: reason={t}", .{reach});
                    writeChangeNotice(app, reach.droppedNotice("permission mode change"));
                    return;
                },
            };
            switch (taken.result.outcome) {
                .allowed => {},
                .refused => writeChangeNotice(app, taken.result.refusal orelse "A hook refused the permission mode change."),
                .cancelled => writeChangeNotice(app, "The permission mode change was cancelled. Its hooks were stopped."),
            }
            app_agent_runtime.showHookNotices(app, taken.result.notices, "ConfigChange");
            if (taken.result.outcome != .allowed) return;
            switch (taken.change) {
                .permission_mode => |change| {
                    if (change.reset) {
                        try resetNow(app, agent);
                        if (change.typed) try writeResetNotice(app);
                    } else {
                        try applySelectMode(app, agent, change.target);
                        if (change.typed) try writeModeNotice(app, change.target);
                    }
                },
                // The other kinds finish where they apply: settings in app_commands.zig, models in session_commands.zig.
                .setting, .model, .model_switched => unreachable,
            }
        }

        /// The notice a typed `/permissions <mode>` prints once the mode is set.
        pub fn writeModeNotice(app: *App, mode: types.PermissionMode) !void {
            try status_note.showNamedOn(app, .{
                .topic = "permissions",
                .tone = if (mode == .yolo) .warning else .neutral,
                .body = switch (mode) {
                    .ask => "mode set to ask",
                    .auto => "mode set to auto",
                    .yolo => "mode set to full access",
                },
            });
        }

        /// The notice a typed `/permissions reset` prints once the reset is made.
        pub fn writeResetNotice(app: *App) !void {
            try status_note.showNamedOn(app, .{ .topic = "permissions", .tone = .neutral, .body = "permissions reset to ask, session grants cleared" });
        }

        /// A notice about a gated change (a permission mode or a model) that waits, was refused, or was dropped. A notice
        /// that cannot be shown is traced.
        pub fn writeChangeNotice(app: *App, body: []const u8) void {
            app.writeDomainNotice(.{ .topic = "settings", .tone = .warning, .body = body }, true) catch |err| {
                debug_trace.logf("hooks", "dropped a permission mode notice: {s}", .{@errorName(err)});
            };
        }

        fn resetNow(app: *App, agent: *AppAgent) !void {
            lockAuthority(app);
            const grant_owner = if (comptime per_instance) permissionOwner(app, agent) else agent;
            const old_mode = if (comptime per_instance) instanceMode(app, grant_owner) else app.permission_engine.mode;
            if (comptime per_instance) {
                grant_owner.permission_mode = .ask;
                if (comptime agents.hasAgentField(App, "permission_mode_chosen")) grant_owner.permission_mode_chosen = true;
                permissions.clearAllowedTools(app.alloc, &grant_owner.session_grants);
            } else {
                app.permission_engine.mode = .ask;
                app.permission_engine.clear(app.alloc);
            }
            updateYoloWarningForMode(app);
            unlockAuthority(app);
            if (comptime @hasDecl(App, "clearIntercomGrants")) {
                app.clearIntercomGrants(grant_owner);
            }
            if (comptime @hasDecl(App, "noteIntercomPermissionModeChanged")) {
                app.noteIntercomPermissionModeChanged(grant_owner, old_mode, .ask);
            }
            try app_worker_runtime.Runtime(App).syncQueuedPromptPermissionState(
                app,
                agent,
                livePermissionSnapshot(app, agent),
            );
            if (grant_owner != agent) {
                try app_worker_runtime.Runtime(App).syncQueuedPromptPermissionState(
                    app,
                    grant_owner,
                    livePermissionSnapshot(app, grant_owner),
                );
            }
            try finalizeModePreference(app);
        }

        fn syncQueuedPermissionSnapshot(app: *App, agent: *AppAgent) void {
            app_worker_runtime.Runtime(App).syncQueuedPromptPermissionSnapshot(
                agent,
                livePermissionSnapshot(app, agent),
            );
        }

        /// Arms the full-access warning when the instance on screen is in
        /// full access.
        fn updateYoloWarningForMode(app: *App) void {
            const mode = if (comptime per_instance)
                instanceMode(app, permissionOwner(app, agents.screenAgentOf(app)))
            else
                app.permission_engine.mode;
            if (mode == .yolo and
                !app.permission_state.yolo_acknowledged)
            {
                app.permission_state.yolo_warning.arm();
            } else {
                app.permission_state.yolo_warning.clear();
            }
        }

        fn persistYoloAcknowledgment(app: *App) void {
            if (comptime @hasDecl(App, "persistYoloAcknowledgment")) {
                if (app.persistYoloAcknowledgment()) {
                    app.permission_state.yolo_acknowledged = true;
                }
                return;
            }

            var attempt = config_runtime.attemptUserPreferences(
                app.alloc,
                .{ .yolo_acknowledged = true },
            );
            defer attempt.deinit(app.alloc);
            switch (attempt) {
                .outcome => |outcome| {
                    app.permission_state.yolo_acknowledged = true;
                    debug_trace.logf(
                        "permission",
                        "interactive_yolo_acknowledgment_persisted outcome={s}",
                        .{@tagName(outcome)},
                    );
                },
                .failure => |failure| {
                    debug_trace.logf(
                        "permission",
                        "interactive_yolo_acknowledgment_persist_failed err={s}",
                        .{@errorName(failure.err)},
                    );
                    session_commands.reportUserSettingsFailure(
                        app,
                        "full-access-acknowledgment",
                        failure.err,
                        failure.cleanup,
                        true,
                    ) catch |err| {
                        debug_trace.logf(
                            "permission",
                            "interactive_yolo_acknowledgment_failure_notice_failed err={s}",
                            .{@errorName(err)},
                        );
                    };
                },
            }
        }

        fn finalizeModePreference(app: *App) !void {
            try persistModePreference(app);
            debug_trace.logf(
                "permission",
                "interactive_permission_mode_selected mode={s}",
                .{permissions.permissionModeLabel(currentMode(app))},
            );
            app.shell.render_requests.request(.footer);
        }

        fn persistModePreference(app: *App) !void {
            const mode = currentMode(app);
            if (comptime @hasDecl(App, "persistPermissionModePreference")) {
                try app.persistPermissionModePreference(mode);
                return;
            }

            var attempt = config_runtime.attemptUserPreferences(
                app.alloc,
                .{ .permission_mode = mode },
            );
            defer attempt.deinit(app.alloc);
            switch (attempt) {
                .outcome => |outcome| {
                    debug_trace.logf(
                        "permission",
                        "interactive_permission_mode_persisted mode={s} outcome={s}",
                        .{ permissions.permissionModeLabel(mode), @tagName(outcome) },
                    );
                },
                .failure => |failure| {
                    debug_trace.logf(
                        "permission",
                        "interactive_permission_mode_persist_failed mode={s} err={s}",
                        .{ permissions.permissionModeLabel(mode), @errorName(failure.err) },
                    );
                    try session_commands.reportUserSettingsFailure(
                        app,
                        "permission-mode",
                        failure.err,
                        failure.cleanup,
                        true,
                    );
                },
            }
        }
    };
}

const TestWorker = struct {
    synced_mode: ?types.PermissionMode = null,
    mode_sync_count: usize = 0,
    synced_state_mode: ?types.PermissionMode = null,
    synced_state_grant_count: usize = 0,
    state_sync_count: usize = 0,

    pub fn syncQueuedPromptPermissionSnapshot(self: *TestWorker, snapshot: worker_runtime.PermissionSnapshot) void {
        self.synced_mode = snapshot.mode;
        self.mode_sync_count += 1;
    }

    pub fn syncQueuedPromptPermissionState(
        self: *TestWorker,
        _: std.mem.Allocator,
        grants: []const types.PermissionGrant,
        snapshot: worker_runtime.PermissionSnapshot,
    ) !void {
        self.synced_state_mode = snapshot.mode;
        self.synced_state_grant_count = grants.len;
        self.state_sync_count += 1;
    }
};

const PermissionCommitSnapshot = struct {
    engine_mode: types.PermissionMode,
    engine_grant_count: usize,
    synced_mode: ?types.PermissionMode,
    mode_sync_count: usize,
    synced_state_mode: ?types.PermissionMode,
    synced_state_grant_count: usize,
    state_sync_count: usize,
};

const TestApp = struct {
    alloc: std.mem.Allocator,
    intercom_mode_changes: usize = 0,
    intercom_last_old_mode: ?types.PermissionMode = null,
    intercom_last_new_mode: ?types.PermissionMode = null,
    intercom_grant_clears: usize = 0,
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: State = .{},
    main_agent: struct {
        worker: TestWorker = .{},
    } = .{},
    shell: struct {
        render_requests: render_request.RenderRequestState = .{},
    } = .{},
    permission_mode_preference_commit_count: usize = 0,
    last_preference_permission_mode: ?types.PermissionMode = null,
    permission_commit_snapshot: ?PermissionCommitSnapshot = null,
    yolo_acknowledgment_commit_count: usize = 0,
    yolo_acknowledgment_commit_succeeds: bool = true,

    fn deinit(self: *TestApp) void {
        self.permission_engine.deinit(self.alloc);
    }

    pub fn persistPermissionModePreference(self: *TestApp, mode: types.PermissionMode) !void {
        self.permission_mode_preference_commit_count += 1;
        self.last_preference_permission_mode = mode;
        self.permission_commit_snapshot = .{
            .engine_mode = self.permission_engine.mode,
            .engine_grant_count = self.permission_engine.grants.items.len,
            .synced_mode = self.agent().worker.synced_mode,
            .mode_sync_count = self.agent().worker.mode_sync_count,
            .synced_state_mode = self.agent().worker.synced_state_mode,
            .synced_state_grant_count = self.agent().worker.synced_state_grant_count,
            .state_sync_count = self.agent().worker.state_sync_count,
        };
    }

    pub fn persistYoloAcknowledgment(self: *TestApp) bool {
        self.yolo_acknowledgment_commit_count += 1;
        return self.yolo_acknowledgment_commit_succeeds;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn noteIntercomPermissionModeChanged(self: *TestApp, _: anytype, old_mode: types.PermissionMode, new_mode: types.PermissionMode) void {
        self.intercom_mode_changes += 1;
        self.intercom_last_old_mode = old_mode;
        self.intercom_last_new_mode = new_mode;
    }

    pub fn clearIntercomGrants(self: *TestApp, _: anytype) void {
        self.intercom_grant_clears += 1;
    }
};

fn expectPersistentModeSelection(mode: types.PermissionMode) !void {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    try Runtime(TestApp).selectMode(&app, (&app).agent(), mode);

    try std.testing.expectEqual(mode, app.permission_engine.mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, mode), app.agent().worker.synced_mode);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.mode_sync_count);
    try std.testing.expectEqual(@as(usize, 1), app.permission_mode_preference_commit_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, mode), app.last_preference_permission_mode);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    const snapshot = app.permission_commit_snapshot.?;
    try std.testing.expectEqual(mode, snapshot.engine_mode);
    try std.testing.expectEqual(@as(usize, 0), snapshot.engine_grant_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, mode), snapshot.synced_mode);
    try std.testing.expectEqual(@as(usize, 1), snapshot.mode_sync_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, null), snapshot.synced_state_mode);
    try std.testing.expectEqual(@as(usize, 0), snapshot.state_sync_count);
}

test "app_permission_runtime selectMode persists ask after syncing queued prompts" {
    try expectPersistentModeSelection(.ask);
}

test "app_permission_runtime selectMode persists auto after syncing queued prompts" {
    try expectPersistentModeSelection(.auto);
}

test "app_permission_runtime selectMode persists yolo after syncing queued prompts" {
    try expectPersistentModeSelection(.yolo);
}

test "yolo acknowledgment follows the first committed warning frame" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    try Runtime(TestApp).selectMode(&app, (&app).agent(), .yolo);
    try std.testing.expect(app.permission_state.yolo_warning.active);
    try std.testing.expect(!app.permission_state.yolo_acknowledged);

    Runtime(TestApp).noteFrameCommitted(&app, 100, false);
    try std.testing.expectEqual(@as(usize, 0), app.yolo_acknowledgment_commit_count);
    try std.testing.expect(!app.permission_state.yolo_acknowledgment_attempted);

    Runtime(TestApp).noteFrameCommitted(&app, 200, true);
    try std.testing.expectEqual(@as(usize, 1), app.yolo_acknowledgment_commit_count);
    try std.testing.expect(app.permission_state.yolo_acknowledgment_attempted);
    try std.testing.expect(app.permission_state.yolo_acknowledged);
    try std.testing.expectEqual(@as(?i64, 200), app.permission_state.yolo_warning.visible_since_ms);

    Runtime(TestApp).noteFrameCommitted(&app, 300, true);
    try std.testing.expectEqual(@as(usize, 1), app.yolo_acknowledgment_commit_count);
    Runtime(TestApp).tick(&app, 4199);
    try std.testing.expect(app.permission_state.yolo_warning.active);
    Runtime(TestApp).tick(&app, 4200);
    try std.testing.expect(!app.permission_state.yolo_warning.active);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "yolo warning counts only committed visible intervals" {
    var warning = YoloWarning{};
    warning.arm();

    warning.frameCommitted(100, true);
    warning.frameCommitted(1100, false);
    try std.testing.expectEqual(@as(i64, 3000), warning.remaining_visible_ms);
    try std.testing.expect(!warning.tick(10_000));

    warning.frameCommitted(12_000, true);
    try std.testing.expect(!warning.tick(14_999));
    try std.testing.expect(warning.tick(15_000));
}

test "failed yolo acknowledgment is attempted at most once per process" {
    var app = TestApp{
        .alloc = std.testing.allocator,
        .yolo_acknowledgment_commit_succeeds = false,
    };
    defer app.deinit();

    Runtime(TestApp).setMode(&app, (&app).agent(), .yolo);
    Runtime(TestApp).noteFrameCommitted(&app, 100, true);
    Runtime(TestApp).noteFrameCommitted(&app, 200, true);

    try std.testing.expectEqual(@as(usize, 1), app.yolo_acknowledgment_commit_count);
    try std.testing.expect(!app.permission_state.yolo_acknowledged);
    try std.testing.expect(app.permission_state.yolo_warning.active);
}

test "app_permission_runtime toggleMode cycles ask auto yolo and persists" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    try Runtime(TestApp).toggleMode(&app, (&app).agent());

    try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, .auto), app.agent().worker.synced_mode);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.mode_sync_count);
    try std.testing.expectEqual(@as(usize, 1), app.permission_mode_preference_commit_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .auto), app.last_preference_permission_mode);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqual(@as(usize, 1), app.permission_commit_snapshot.?.mode_sync_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .auto), app.permission_commit_snapshot.?.synced_mode);

    app.shell.render_requests.clearReason(.footer);
    try Runtime(TestApp).toggleMode(&app, (&app).agent());

    try std.testing.expectEqual(types.PermissionMode.yolo, app.permission_engine.mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), app.agent().worker.synced_mode);
    try std.testing.expectEqual(@as(usize, 2), app.permission_mode_preference_commit_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqual(@as(usize, 2), app.permission_commit_snapshot.?.mode_sync_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), app.permission_commit_snapshot.?.synced_mode);

    app.shell.render_requests.clearReason(.footer);
    try Runtime(TestApp).toggleMode(&app, (&app).agent());

    try std.testing.expectEqual(types.PermissionMode.ask, app.permission_engine.mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.agent().worker.synced_mode);
    try std.testing.expectEqual(@as(usize, 3), app.permission_mode_preference_commit_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "app_permission_runtime setMode syncs queued prompts without persisting" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    Runtime(TestApp).setMode(&app, (&app).agent(), .auto);

    try std.testing.expectEqual(types.PermissionMode.auto, app.permission_engine.mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, .auto), app.agent().worker.synced_mode);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.mode_sync_count);
    try std.testing.expectEqual(@as(usize, 0), app.permission_mode_preference_commit_count);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
}

test "app_permission_runtime reset clears grants before syncing permission state" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.permission_engine.mode = .auto;
    try app.permission_engine.allow(std.testing.allocator, "run_command", "/tmp/workspace::git status", 0);

    _ = try Runtime(TestApp).tryReset(&app, (&app).agent(), .shortcut);

    try std.testing.expectEqual(types.PermissionMode.ask, app.permission_engine.mode);
    try std.testing.expectEqual(@as(usize, 0), app.permission_engine.grants.items.len);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.agent().worker.synced_state_mode);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.synced_state_grant_count);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.state_sync_count);
    try std.testing.expectEqual(@as(usize, 1), app.permission_mode_preference_commit_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.last_preference_permission_mode);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.mode_sync_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    const snapshot = app.permission_commit_snapshot.?;
    try std.testing.expectEqual(types.PermissionMode.ask, snapshot.engine_mode);
    try std.testing.expectEqual(@as(usize, 0), snapshot.engine_grant_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, null), snapshot.synced_mode);
    try std.testing.expectEqual(@as(usize, 0), snapshot.mode_sync_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), snapshot.synced_state_mode);
    try std.testing.expectEqual(@as(usize, 0), snapshot.synced_state_grant_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.state_sync_count);
    try std.testing.expectEqual(@as(usize, 1), app.intercom_grant_clears);
    try std.testing.expectEqual(@as(usize, 1), app.intercom_mode_changes);
    try std.testing.expectEqual(@as(?types.PermissionMode, .auto), app.intercom_last_old_mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.intercom_last_new_mode);
}

test "app_permission_runtime reports old and new modes to intercom hook on setMode" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.permission_engine.mode = .ask;
    Runtime(TestApp).setMode(&app, (&app).agent(), .yolo);
    try std.testing.expectEqual(@as(usize, 1), app.intercom_mode_changes);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.intercom_last_old_mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), app.intercom_last_new_mode);
}
