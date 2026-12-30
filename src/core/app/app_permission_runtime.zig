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

/// The stricter of `a` and `b` (`ask < auto < yolo`).
pub fn stricterMode(a: types.PermissionMode, b: types.PermissionMode) types.PermissionMode {
    return if (a == .ask or b == .ask) .ask else if (a == .auto or b == .auto) .auto else .yolo;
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
        /// run can't resolve it fails closed to ask,
        /// and one with no run shows its root instance's. Never call it for a
        /// subagent while holding the authority lock, which resolving a
        /// subagent's mode takes; an instance's takes no lock.
        pub fn modeOf(app: anytype, agent: anytype) types.PermissionMode {
            if (comptime !@hasField(App, "permission_engine")) return .ask;
            if (comptime own_mode_supported) if (isSubagent(app, agent)) {
                if (agent.permission_mode) |own| return own;
                if (agent.child_run) |*run| return run.authority_resolver.currentMode(app.alloc, run.child_id) catch .ask;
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
            if (comptime per_instance) {
                agent.permission_mode = mode;
            } else {
                app.permission_engine.mode = mode;
            }
            if (comptime agents.hasAgentField(App, "permission_mode_chosen")) agent.permission_mode_chosen = true;
            unlockAuthority(app);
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
                if (!isSubagent(app, agent)) try app.persistAcceptedPermissionMode(mode);
            }
            try finalizeModePreference(app, agent);
        }

        pub fn toggleMode(app: *App, agent: *AppAgent) !void {
            if (comptime !@hasField(App, "permission_engine")) return;
            try selectMode(app, agent, switch (modeOf(app, agent)) {
                .ask => .auto,
                .auto => .yolo,
                .yolo => .ask,
            });
        }

        fn looserMode(a: types.PermissionMode, b: types.PermissionMode) types.PermissionMode {
            return if (a == .yolo or b == .yolo) .yolo else if (a == .auto or b == .auto) .auto else .ask;
        }

        /// `/permissions reset` on `agent`'s screen: its permission owner goes
        /// back to ask with no session approvals, and every subagent of that
        /// owner has its own screen override cleared. The mode change the reset
        /// makes (to ask) waits for a ConfigChange hook gated against the
        /// loosest mode across the owner, its subagents' overrides, and
        /// `agent`, as `trySelectMode` does. `refused` means nothing changed.
        pub fn tryReset(app: *App, agent: *AppAgent, origin: ChangeOrigin) !ModeChange {
            const owner = permissionOwner(app, agent);
            var current = modeOf(app, owner);
            if (comptime own_mode_supported and @hasField(App, "child_agents")) for (app.child_agents.items) |child| {
                if (isSubagent(app, &child.agent) and permissionOwner(app, &child.agent) == owner) {
                    if (child.agent.permission_mode) |own| current = looserMode(current, own);
                }
            };
            if (owner != agent and current != .yolo) current = looserMode(current, modeOf(app, agent));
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
                    error.HookGateBusy => writeChangeNotice(app, "A hook check is still running. Press esc twice to stop it."),
                    else => {
                        debug_trace.logf("hooks", "refused the permission mode change: its hook check could not start: {t}", .{err});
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
                debug_trace.logf("hooks", "dropped a permission mode notice: {t}", .{err});
            };
        }

        fn resetNow(app: *App, agent: *AppAgent) !void {
            const owner = permissionOwner(app, agent);
            const subagent = isSubagent(app, agent);
            lockAuthority(app);
            if (comptime per_instance) {
                owner.permission_mode = .ask;
                if (comptime agents.hasAgentField(App, "permission_mode_chosen")) owner.permission_mode_chosen = true;
                permissions.clearAllowedTools(app.alloc, &owner.session_grants);
            } else {
                app.permission_engine.mode = .ask;
                app.permission_engine.clear(app.alloc);
            }
            const cleared = if (comptime own_mode_supported) blk: {
                var had = false;
                if (subagent) {
                    had = agent.permission_mode != null;
                    agent.permission_mode = null;
                }
                if (comptime @hasField(App, "child_agents")) for (app.child_agents.items) |child| {
                    if (!isSubagent(app, &child.agent) or permissionOwner(app, &child.agent) != owner) continue;
                    if (child.agent.permission_mode != null) had = true;
                    child.agent.permission_mode = null;
                };
                break :blk had;
            } else false;
            updateYoloWarningForMode(app);
            unlockAuthority(app);
            debug_trace.eventf("permission", "permission_reset", .{}, "v=1 subagent={} override_cleared={}", .{ subagent, cleared });
            try app_worker_runtime.Runtime(App).syncQueuedPromptPermissionState(
                app,
                owner,
                livePermissionSnapshot(app, owner),
            );
            try finalizeModePreference(app, owner);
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
                        "interactive_yolo_acknowledgment_persist_failed err={t}",
                        .{failure.err},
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
                            "interactive_yolo_acknowledgment_failure_notice_failed err={t}",
                            .{err},
                        );
                    };
                },
            }
        }

        fn finalizeModePreference(app: *App, agent: *AppAgent) !void {
            try persistModePreference(app, agent);
            debug_trace.logf(
                "permission",
                "interactive_permission_mode_selected mode={s}",
                .{permissions.permissionModeLabel(modeOf(app, agent))},
            );
            app.shell.render_requests.request(.footer);
        }

        fn persistModePreference(app: *App, agent: *AppAgent) !void {
            if (isSubagent(app, agent)) return;
            const mode = modeOf(app, agent);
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
                        "interactive_permission_mode_persist_failed mode={s} err={t}",
                        .{ permissions.permissionModeLabel(mode), failure.err },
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
}

test "app_permission_runtime per-instance reset, gating, persistence, isolation, and fuzz" {
    const F = struct {
        const Rt = Runtime(PerInstanceApp);

        const FakeSessionId = struct {
            value: []const u8,
            pub fn id(self: @This()) []const u8 {
                return self.value;
            }
        };

        const FakeSessionPersistence = struct {
            v2: ?FakeSessionId = .{ .value = "sess-1" },
            js_host_session: ?struct { state: struct { id: []const u8 } } = null,
        };

        const FakeHookGate = struct {
            const HookLifecycle = @typeInfo(@TypeOf(app_hook_gate_runtime.State.begin)).@"fn".param_types[1].?;
            const HookView = @FieldType(HookLifecycle, "view");
            const HookResult = @FieldType(app_hook_gate_runtime.Taken, "result");
            const HookOutcome = @FieldType(HookResult, "outcome");

            enabled: bool = false,
            begin_count: usize = 0,
            last_change: ?app_hook_gate_runtime.PermissionModeChange = null,
            last_agent_key: ?usize = null,
            last_session_id: ?[]const u8 = null,

            pub fn begin(
                self: *FakeHookGate,
                _: HookLifecycle,
                change: app_hook_gate_runtime.Change,
                agent_key: usize,
                session_id: ?[]const u8,
            ) !bool {
                if (!self.enabled) return false;
                self.begin_count += 1;
                self.last_change = change.permission_mode;
                self.last_agent_key = agent_key;
                self.last_session_id = session_id;
                return true;
            }

            fn take(self: *const FakeHookGate, outcome: HookOutcome) app_hook_gate_runtime.Taken {
                return .{
                    .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
                    .change = .{ .permission_mode = self.last_change.? },
                    .agent_key = self.last_agent_key,
                    .session_id = self.last_session_id,
                    .result = .{
                        .outcome = outcome,
                        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
                    },
                };
            }
        };

        const PerInstanceAgent = struct {
            role: agents.Role = .instance,
            root_instance: ?*PerInstanceAgent = null,
            permission_mode: ?types.PermissionMode = .ask,
            permission_mode_chosen: bool = false,
            session_grants: std.ArrayList(types.PermissionGrant) = .empty,
            child_run: ?agents.ChildRun = null,
            worker: TestWorker = .{},
            session_persistence: FakeSessionPersistence = .{},
        };

        const PerInstanceApp = struct {
            alloc: std.mem.Allocator,
            permission_engine: permissions.PermissionEngine = .{},
            permission_state: State = .{},
            main_agent: PerInstanceAgent = .{},
            screen_owner: ?*PerInstanceAgent = null,
            workspace_root: []const u8 = "/tmp/workspace",
            lifecycle_view: FakeHookGate.HookView = FakeHookGate.HookView.empty(),
            hook_gate: FakeHookGate = .{},
            shell: struct {
                render_requests: render_request.RenderRequestState = .{},
            } = .{},
            pref_persist_count: usize = 0,
            last_pref_mode: ?types.PermissionMode = null,
            accepted_persist_count: usize = 0,
            last_accepted_mode: ?types.PermissionMode = null,
            notice_count: usize = 0,
            last_notice_buf: [256]u8 = undefined,
            last_notice_len: usize = 0,

            fn deinit(self: *PerInstanceApp, extras: []const *PerInstanceAgent) void {
                Rt.deinitSessionGrants(self, &self.main_agent);
                for (extras) |extra| Rt.deinitSessionGrants(self, extra);
                self.permission_engine.deinit(self.alloc);
            }

            pub fn persistPermissionModePreference(self: *PerInstanceApp, mode: types.PermissionMode) !void {
                self.pref_persist_count += 1;
                self.last_pref_mode = mode;
            }

            pub fn persistAcceptedPermissionMode(self: *PerInstanceApp, mode: types.PermissionMode) !void {
                self.accepted_persist_count += 1;
                self.last_accepted_mode = mode;
            }

            pub fn writeDomainNotice(self: *PerInstanceApp, notice: types.SemanticNotice, _: bool) !void {
                self.notice_count += 1;
                const n = @min(notice.body.len, self.last_notice_buf.len);
                @memcpy(self.last_notice_buf[0..n], notice.body[0..n]);
                self.last_notice_len = n;
            }

            fn lastNotice(self: *const PerInstanceApp) []const u8 {
                return self.last_notice_buf[0..self.last_notice_len];
            }
        };

        fn modeRank(mode: types.PermissionMode) u8 {
            return switch (mode) {
                .ask => 0,
                .auto => 1,
                .yolo => 2,
            };
        }

        fn looserMode(a: types.PermissionMode, b: types.PermissionMode) types.PermissionMode {
            return if (modeRank(a) >= modeRank(b)) a else b;
        }

        fn nextModeInCycle(mode: types.PermissionMode) types.PermissionMode {
            return switch (mode) {
                .ask => .auto,
                .auto => .yolo,
                .yolo => .ask,
            };
        }

        fn finishFakeGate(app: *PerInstanceApp, outcome: FakeHookGate.HookOutcome) !void {
            var taken = app.hook_gate.take(outcome);
            defer taken.deinit();
            try Rt.finishGatedChange(app, &taken);
        }

        fn testTryResetPairs() !void {
            try std.testing.expect(Rt.own_mode_supported);
            try std.testing.expect(Rt.per_instance);

            const modes = [_]types.PermissionMode{ .ask, .auto, .yolo };
            for (modes) |owner_mode| {
                for (modes) |sub_mode| {
                    var app = PerInstanceApp{
                        .alloc = std.testing.allocator,
                        .hook_gate = .{ .enabled = true },
                    };
                    var sub = PerInstanceAgent{
                        .role = .subagent,
                        .root_instance = &app.main_agent,
                        .permission_mode = sub_mode,
                        .session_persistence = .{ .v2 = .{ .value = "sub-sess" } },
                    };
                    defer app.deinit(&.{&sub});
                    app.main_agent.permission_mode = owner_mode;
                    app.screen_owner = &sub;
                    try Rt.allowForSession(&app, &sub, "run_command", "/tmp/workspace::ls", 0);

                    const expected_old = looserMode(owner_mode, sub_mode);
                    const outcome = try Rt.tryReset(&app, &sub, .typed);
                    if (expected_old == .ask) {
                        try std.testing.expectEqual(ModeChange.applied, outcome);
                        try std.testing.expectEqual(@as(usize, 0), app.hook_gate.begin_count);
                        try std.testing.expectEqual(@as(?types.PermissionMode, null), sub.permission_mode);
                        try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.main_agent.permission_mode);
                        try std.testing.expectEqual(@as(usize, 0), app.main_agent.session_grants.items.len);
                    } else {
                        try std.testing.expectEqual(ModeChange.pending, outcome);
                        try std.testing.expectEqual(@as(usize, 1), app.hook_gate.begin_count);
                        try std.testing.expectEqual(@as(?usize, @intFromPtr(&sub)), app.hook_gate.last_agent_key);
                        const change = app.hook_gate.last_change.?;
                        try std.testing.expectEqual(expected_old, change.old);
                        try std.testing.expectEqualStrings(expected_old.label(), change.old.label());
                        try std.testing.expectEqual(types.PermissionMode.ask, change.target);
                        try std.testing.expect(change.reset);
                        if (owner_mode == .auto and sub_mode == .yolo) {
                            try std.testing.expectEqualStrings("full-access", change.old.label());
                        }

                        // Refusal leaves state, grants, worker sync, and preference untouched.
                        try finishFakeGate(&app, .refused);
                        try std.testing.expectEqual(@as(?types.PermissionMode, owner_mode), app.main_agent.permission_mode);
                        try std.testing.expectEqual(@as(?types.PermissionMode, sub_mode), sub.permission_mode);
                        try std.testing.expectEqual(@as(usize, 1), app.main_agent.session_grants.items.len);
                        try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.state_sync_count);
                        try std.testing.expectEqual(@as(usize, 0), app.pref_persist_count);
                    }
                }
            }
        }

        fn testSubagentResetAndPersistence() !void {
            var trace = try debug_trace.TestTraceFile.start(std.testing.allocator, "perm-reset.log", "permission,host");
            defer trace.deinit(std.testing.allocator);

            var app = PerInstanceApp{ .alloc = std.testing.allocator };
            var sub = PerInstanceAgent{
                .role = .subagent,
                .root_instance = &app.main_agent,
                .permission_mode = null,
            };
            defer app.deinit(&.{&sub});

            app.main_agent.permission_mode = .yolo;
            Rt.initializeYoloWarning(&app);
            try std.testing.expect(Rt.yoloWarningActive(&app));
            app.screen_owner = &sub;

            // Subagent selectMode and toggleMode never mutate owner or persist preference.
            try std.testing.expectEqual(ModeChange.applied, try Rt.trySelectMode(&app, &sub, .auto, .typed));
            try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), app.main_agent.permission_mode);
            try std.testing.expectEqual(@as(?types.PermissionMode, .auto), sub.permission_mode);
            try std.testing.expectEqual(@as(usize, 0), app.pref_persist_count);
            try std.testing.expectEqual(@as(usize, 0), app.accepted_persist_count);

            try Rt.toggleMode(&app, &sub);
            try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), sub.permission_mode);
            try std.testing.expectEqual(@as(usize, 0), app.pref_persist_count);
            try std.testing.expectEqual(@as(usize, 0), app.accepted_persist_count);

            try Rt.allowForSession(&app, &sub, "run_command", "/tmp/workspace::git status", 0);
            try std.testing.expectEqual(@as(usize, 1), app.main_agent.session_grants.items.len);

            try std.testing.expectEqual(ModeChange.applied, try Rt.tryReset(&app, &sub, .typed));
            try std.testing.expectEqual(@as(?types.PermissionMode, null), sub.permission_mode);
            try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.main_agent.permission_mode);
            try std.testing.expect(app.main_agent.permission_mode_chosen);
            try std.testing.expectEqual(@as(usize, 0), app.main_agent.session_grants.items.len);
            try std.testing.expect(!Rt.yoloWarningActive(&app));
            try std.testing.expectEqual(@as(usize, 1), app.main_agent.worker.state_sync_count);
            try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.main_agent.worker.synced_state_mode);
            try std.testing.expectEqual(@as(usize, 0), sub.worker.state_sync_count);
            try std.testing.expectEqual(@as(usize, 1), app.pref_persist_count);
            try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.last_pref_mode);
            try std.testing.expectEqual(@as(usize, 0), app.accepted_persist_count);

            // Second reset with no override records override_cleared=false.
            try std.testing.expectEqual(ModeChange.applied, try Rt.tryReset(&app, &sub, .typed));
            try std.testing.expectEqual(@as(usize, 2), app.main_agent.worker.state_sync_count);
            try std.testing.expectEqual(@as(usize, 0), sub.worker.state_sync_count);

            const log = try trace.finish(std.testing.allocator, 64 * 1024);
            defer std.testing.allocator.free(log);
            const first_reset = std.mem.find(u8, log, "event=permission_reset v=1 subagent=true override_cleared=true") orelse return error.TestUnexpectedResult;
            const second_reset = std.mem.find(u8, log, "event=permission_reset v=1 subagent=true override_cleared=false") orelse return error.TestUnexpectedResult;
            try std.testing.expect(first_reset < second_reset);
        }

        fn testSecondInstanceAndScreenSwitchDrop() !void {
            var app = PerInstanceApp{ .alloc = std.testing.allocator };
            var inst2 = PerInstanceAgent{
                .role = .instance,
                .permission_mode = .auto,
                .session_persistence = .{ .v2 = .{ .value = "inst2-sess" } },
            };
            var sub2 = PerInstanceAgent{
                .role = .subagent,
                .root_instance = &inst2,
                .permission_mode = .yolo,
                .session_persistence = .{ .v2 = .{ .value = "sub2-sess" } },
            };
            defer app.deinit(&.{ &inst2, &sub2 });
            app.main_agent.permission_mode = .yolo;
            try Rt.allowForSession(&app, &app.main_agent, "run_command", "/tmp/workspace::main", 0);
            try Rt.allowForSession(&app, &sub2, "run_command", "/tmp/workspace::inst2", 0);

            // Pending reset on sub2 dropped when user switches screens before hook finishes.
            app.hook_gate.enabled = true;
            app.screen_owner = &sub2;
            try std.testing.expectEqual(ModeChange.pending, try Rt.tryReset(&app, &sub2, .typed));
            app.screen_owner = &app.main_agent;
            try finishFakeGate(&app, .allowed);
            try std.testing.expect(app.notice_count > 0);
            try std.testing.expect(app.lastNotice().len > 0);
            try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), sub2.permission_mode);
            try std.testing.expectEqual(@as(?types.PermissionMode, .auto), inst2.permission_mode);
            try std.testing.expectEqual(@as(usize, 1), inst2.session_grants.items.len);
            try std.testing.expectEqual(@as(usize, 0), app.pref_persist_count);

            // Accepted reset on sub2 resets inst2 and persists ask without touching main_agent.
            app.hook_gate.enabled = false;
            app.screen_owner = &sub2;
            try std.testing.expectEqual(ModeChange.applied, try Rt.tryReset(&app, &sub2, .typed));
            try std.testing.expectEqual(@as(?types.PermissionMode, null), sub2.permission_mode);
            try std.testing.expectEqual(@as(?types.PermissionMode, .ask), inst2.permission_mode);
            try std.testing.expectEqual(@as(usize, 0), inst2.session_grants.items.len);
            try std.testing.expectEqual(@as(usize, 1), inst2.worker.state_sync_count);
            try std.testing.expectEqual(@as(usize, 0), sub2.worker.state_sync_count);
            try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.state_sync_count);
            try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), app.main_agent.permission_mode);
            try std.testing.expectEqual(@as(usize, 1), app.main_agent.session_grants.items.len);
            try std.testing.expectEqual(@as(usize, 1), app.pref_persist_count);
            try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.last_pref_mode);

            // Selecting mode on second root instance still persists both hooks and leaves main untouched.
            app.screen_owner = &inst2;
            try std.testing.expectEqual(ModeChange.applied, try Rt.trySelectMode(&app, &inst2, .auto, .typed));
            try std.testing.expectEqual(@as(?types.PermissionMode, .auto), inst2.permission_mode);
            try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), app.main_agent.permission_mode);
            try std.testing.expectEqual(@as(usize, 2), app.pref_persist_count);
            try std.testing.expectEqual(@as(?types.PermissionMode, .auto), app.last_pref_mode);
            try std.testing.expectEqual(@as(usize, 1), app.accepted_persist_count);
            try std.testing.expectEqual(@as(?types.PermissionMode, .auto), app.last_accepted_mode);
        }

        fn testFuzzInvariants() !void {
            const seeds = [_]u64{ 0x1020_3040, 0x55aa_1337, 0xdead_beef, 0x9e37_79b9 };
            const modes = [_]types.PermissionMode{ .ask, .auto, .yolo };
            const GatePolicy = enum(u8) { immediate, allow, refuse, drop_on_switch };

            for (seeds) |seed| {
                var prng = std.Random.DefaultPrng.init(seed);
                const rng = prng.random();
                var app = PerInstanceApp{ .alloc = std.testing.allocator };
                var inst2 = PerInstanceAgent{ .role = .instance, .permission_mode = .ask, .session_persistence = .{ .v2 = .{ .value = "i2" } } };
                var sub1 = PerInstanceAgent{ .role = .subagent, .root_instance = &app.main_agent, .permission_mode = null, .session_persistence = .{ .v2 = .{ .value = "s1" } } };
                var sub2 = PerInstanceAgent{ .role = .subagent, .root_instance = &app.main_agent, .permission_mode = null, .session_persistence = .{ .v2 = .{ .value = "s2" } } };
                var sub_i2 = PerInstanceAgent{ .role = .subagent, .root_instance = &inst2, .permission_mode = null, .session_persistence = .{ .v2 = .{ .value = "si2" } } };
                defer app.deinit(&.{ &inst2, &sub1, &sub2, &sub_i2 });

                const list = [_]*PerInstanceAgent{ &app.main_agent, &inst2, &sub1, &sub2, &sub_i2 };
                const owner_idx = [_]usize{ 0, 1, 0, 0, 1 };
                var screen: usize = 0;
                var owner_mode = [_]types.PermissionMode{ .ask, .ask };
                var sub_override = [_]?types.PermissionMode{ null, null, null };
                var grants = [_]usize{ 0, 0 };
                var state_syncs = [_]usize{ 0, 0 };
                var pref_count: usize = 0;
                var last_pref: ?types.PermissionMode = null;
                var accepted_count: usize = 0;
                var last_accepted: ?types.PermissionMode = null;
                var policy: GatePolicy = .immediate;
                app.screen_owner = list[screen];

                for (0..64) |_| {
                    const op = rng.uintLessThan(u8, 6);
                    switch (op) {
                        0 => {
                            screen = rng.uintLessThan(usize, list.len);
                            app.screen_owner = list[screen];
                        },
                        1, 2 => {
                            const oi = owner_idx[screen];
                            const is_sub = screen >= 2;
                            const eff = if (is_sub) (sub_override[screen - 2] orelse owner_mode[oi]) else owner_mode[oi];
                            const target = if (op == 1) modes[rng.uintLessThan(usize, 3)] else nextModeInCycle(eff);
                            const prev_begins = app.hook_gate.begin_count;
                            if (op == 1) {
                                _ = try Rt.trySelectMode(&app, list[screen], target, .typed);
                            } else {
                                try Rt.toggleMode(&app, list[screen]);
                            }
                            const gated = policy != .immediate and target != eff;
                            if (gated) {
                                try std.testing.expectEqual(prev_begins + 1, app.hook_gate.begin_count);
                                try std.testing.expectEqual(@as(?usize, @intFromPtr(list[screen])), app.hook_gate.last_agent_key);
                                if (policy == .drop_on_switch) {
                                    app.screen_owner = list[(screen + 1) % list.len];
                                    try finishFakeGate(&app, .allowed);
                                    app.screen_owner = list[screen];
                                } else {
                                    try finishFakeGate(&app, if (policy == .allow) .allowed else .refused);
                                }
                            }
                            if (!gated or policy == .allow) {
                                if (is_sub) {
                                    sub_override[screen - 2] = target;
                                } else {
                                    owner_mode[oi] = target;
                                    pref_count += 1;
                                    last_pref = target;
                                    accepted_count += 1;
                                    last_accepted = target;
                                }
                            }
                        },
                        3 => {
                            const oi = owner_idx[screen];
                            const is_sub = screen >= 2;
                            const eff = if (is_sub) (sub_override[screen - 2] orelse owner_mode[oi]) else owner_mode[oi];
                            const expected_old = looserMode(owner_mode[oi], eff);
                            const prev_begins = app.hook_gate.begin_count;
                            const outcome = try Rt.tryReset(&app, list[screen], .typed);
                            const gated = policy != .immediate and expected_old != .ask;
                            if (gated) {
                                try std.testing.expectEqual(ModeChange.pending, outcome);
                                try std.testing.expectEqual(prev_begins + 1, app.hook_gate.begin_count);
                                try std.testing.expectEqual(@as(?usize, @intFromPtr(list[screen])), app.hook_gate.last_agent_key);
                                try std.testing.expectEqual(expected_old, app.hook_gate.last_change.?.old);
                                if (policy == .drop_on_switch) {
                                    app.screen_owner = list[(screen + 1) % list.len];
                                    try finishFakeGate(&app, .allowed);
                                    app.screen_owner = list[screen];
                                } else {
                                    try finishFakeGate(&app, if (policy == .allow) .allowed else .refused);
                                }
                            } else {
                                try std.testing.expectEqual(ModeChange.applied, outcome);
                            }
                            if (!gated or policy == .allow) {
                                owner_mode[oi] = .ask;
                                grants[oi] = 0;
                                if (is_sub) sub_override[screen - 2] = null;
                                state_syncs[oi] += 1;
                                pref_count += 1;
                                last_pref = .ask;
                                try std.testing.expect(!Rt.yoloWarningActive(&app));
                            }
                        },
                        4 => {
                            const oi = owner_idx[screen];
                            if (grants[oi] == 0) {
                                try Rt.allowForSession(&app, list[screen], "run_command", "/tmp/workspace::echo ok", 0);
                                grants[oi] = 1;
                            }
                        },
                        else => {
                            policy = @fromBackingInt(rng.uintLessThan(u8, 4));
                            app.hook_gate.enabled = policy != .immediate;
                        },
                    }

                    try std.testing.expectEqual(@as(?types.PermissionMode, owner_mode[0]), app.main_agent.permission_mode);
                    try std.testing.expectEqual(@as(?types.PermissionMode, owner_mode[1]), inst2.permission_mode);
                    try std.testing.expectEqual(sub_override[0], sub1.permission_mode);
                    try std.testing.expectEqual(sub_override[1], sub2.permission_mode);
                    try std.testing.expectEqual(sub_override[2], sub_i2.permission_mode);
                    try std.testing.expectEqual(grants[0], app.main_agent.session_grants.items.len);
                    try std.testing.expectEqual(grants[1], inst2.session_grants.items.len);
                    try std.testing.expectEqual(state_syncs[0], app.main_agent.worker.state_sync_count);
                    try std.testing.expectEqual(state_syncs[1], inst2.worker.state_sync_count);
                    try std.testing.expectEqual(@as(usize, 0), sub1.worker.state_sync_count);
                    try std.testing.expectEqual(@as(usize, 0), sub2.worker.state_sync_count);
                    try std.testing.expectEqual(@as(usize, 0), sub_i2.worker.state_sync_count);
                    try std.testing.expectEqual(pref_count, app.pref_persist_count);
                    try std.testing.expectEqual(last_pref, app.last_pref_mode);
                    try std.testing.expectEqual(accepted_count, app.accepted_persist_count);
                    try std.testing.expectEqual(last_accepted, app.last_accepted_mode);
                }
            }
        }
    };

    try F.testTryResetPairs();
    try F.testSubagentResetAndPersistence();
    try F.testSecondInstanceAndScreenSwitchDrop();
    try F.testFuzzInvariants();
}

test "app_permission_runtime resolver fallback and reset without holding authority lock" {
    const FakeResolver = struct {
        mutex: *std.Io.Mutex,
        calls: usize = 0,
        locked_seen: bool = false,

        pub fn currentMode(self: *@This(), _: std.mem.Allocator, _: []const u8) error{Unavailable}!types.PermissionMode {
            self.calls += 1;
            if (!self.mutex.tryLock()) {
                self.locked_seen = true;
                return error.Unavailable;
            }
            self.mutex.unlock(io_mod.getIo());
            return error.Unavailable;
        }
    };
    const FakeChildRun = struct {
        child_id: []const u8 = "child-1",
        admission: struct { permission_mode: types.PermissionMode } = .{ .permission_mode = .yolo },
        authority_resolver: *FakeResolver,
    };
    const ResolverAgent = struct {
        role: agents.Role = .instance,
        root_instance: ?*@This() = null,
        permission_mode: ?types.PermissionMode = .ask,
        session_grants: std.ArrayList(types.PermissionGrant) = .empty,
        child_run: ?FakeChildRun = null,
        worker: TestWorker = .{},
    };
    const ResolverApp = struct {
        alloc: std.mem.Allocator,
        permission_engine: permissions.PermissionEngine = .{},
        permission_state: State = .{},
        main_agent: ResolverAgent = .{},
        screen_owner: ?*ResolverAgent = null,
        shell: struct { render_requests: render_request.RenderRequestState = .{} } = .{},
        pref_mode: ?types.PermissionMode = null,
        pub fn persistPermissionModePreference(self: *@This(), mode: types.PermissionMode) !void {
            self.pref_mode = mode;
        }
    };
    const ResRt = Runtime(ResolverApp);
    var rapp = ResolverApp{ .alloc = std.testing.allocator };
    var resolver = FakeResolver{ .mutex = &rapp.permission_state.authority_mutex };
    var rsub = ResolverAgent{
        .role = .subagent,
        .root_instance = &rapp.main_agent,
        .permission_mode = null,
        .child_run = .{ .authority_resolver = &resolver },
    };
    defer {
        ResRt.deinitSessionGrants(&rapp, &rapp.main_agent);
        ResRt.deinitSessionGrants(&rapp, &rsub);
        rapp.permission_engine.deinit(rapp.alloc);
    }
    try std.testing.expectEqual(types.PermissionMode.ask, ResRt.modeOf(&rapp, &rsub));
    try std.testing.expectEqual(@as(usize, 1), resolver.calls);
    try std.testing.expect(!resolver.locked_seen);

    // Owner already yolo short-circuits modeOf(sub) in tryReset and stays ask on resolver error.
    rapp.main_agent.permission_mode = .yolo;
    try std.testing.expectEqual(ModeChange.applied, try ResRt.tryReset(&rapp, &rsub, .typed));
    try std.testing.expectEqual(@as(usize, 1), resolver.calls);
    try std.testing.expect(!resolver.locked_seen);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), rapp.main_agent.permission_mode);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), rapp.pref_mode);
    try std.testing.expectEqual(types.PermissionMode.ask, ResRt.modeOf(&rapp, &rsub));
    try std.testing.expectEqual(@as(usize, 2), resolver.calls);

    // Clearing an explicit ask override when admission was yolo also fails closed to ask.
    rapp.main_agent.permission_mode = .yolo;
    rsub.permission_mode = .ask;
    try std.testing.expectEqual(ModeChange.applied, try ResRt.tryReset(&rapp, &rsub, .typed));
    try std.testing.expectEqual(@as(?types.PermissionMode, null), rsub.permission_mode);
    try std.testing.expectEqual(types.PermissionMode.ask, ResRt.modeOf(&rapp, &rsub));
    try std.testing.expectEqual(@as(usize, 3), resolver.calls);

    // Owner auto calls resolver (fails closed to ask) without holding lock.
    rapp.main_agent.permission_mode = .auto;
    try std.testing.expectEqual(ModeChange.applied, try ResRt.tryReset(&rapp, &rsub, .typed));
    try std.testing.expectEqual(@as(usize, 4), resolver.calls);
    try std.testing.expect(!resolver.locked_seen);
    try std.testing.expectEqual(types.PermissionMode.ask, ResRt.modeOf(&rapp, &rsub));
    try std.testing.expectEqual(@as(usize, 5), resolver.calls);
}

test "app_permission_runtime nested subagent tree reset, gating, resolver, and fuzz" {
    const T = struct {
        const Rt = Runtime(TreeApp);

        const FakeSessionId = struct {
            value: []const u8,
            pub fn id(self: @This()) []const u8 {
                return self.value;
            }
        };

        const FakeSessionPersistence = struct {
            v2: ?FakeSessionId = .{ .value = "sess-1" },
            js_host_session: ?struct { state: struct { id: []const u8 } } = null,
        };

        const FakeHookGate = struct {
            const HookLifecycle = @typeInfo(@TypeOf(app_hook_gate_runtime.State.begin)).@"fn".param_types[1].?;
            const HookView = @FieldType(HookLifecycle, "view");
            const HookResult = @FieldType(app_hook_gate_runtime.Taken, "result");
            const HookOutcome = @FieldType(HookResult, "outcome");

            enabled: bool = false,
            begin_count: usize = 0,
            last_change: ?app_hook_gate_runtime.PermissionModeChange = null,
            last_agent_key: ?usize = null,
            last_session_id: ?[]const u8 = null,

            pub fn begin(
                self: *FakeHookGate,
                _: HookLifecycle,
                change: app_hook_gate_runtime.Change,
                agent_key: usize,
                session_id: ?[]const u8,
            ) !bool {
                if (!self.enabled) return false;
                self.begin_count += 1;
                self.last_change = change.permission_mode;
                self.last_agent_key = agent_key;
                self.last_session_id = session_id;
                return true;
            }

            fn take(self: *const FakeHookGate, outcome: HookOutcome) app_hook_gate_runtime.Taken {
                return .{
                    .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
                    .change = .{ .permission_mode = self.last_change.? },
                    .agent_key = self.last_agent_key,
                    .session_id = self.last_session_id,
                    .result = .{
                        .outcome = outcome,
                        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
                    },
                };
            }
        };

        const TreeAgent = struct {
            role: agents.Role = .instance,
            root_instance: ?*TreeAgent = null,
            permission_mode: ?types.PermissionMode = .ask,
            permission_mode_chosen: bool = false,
            session_grants: std.ArrayList(types.PermissionGrant) = .empty,
            child_run: ?agents.ChildRun = null,
            worker: TestWorker = .{},
            session_persistence: FakeSessionPersistence = .{},
        };

        const TreeChild = struct {
            agent: TreeAgent = .{},
        };

        const TreeApp = struct {
            alloc: std.mem.Allocator,
            permission_engine: permissions.PermissionEngine = .{},
            permission_state: State = .{},
            main_agent: TreeAgent = .{},
            child_agents: std.ArrayList(*TreeChild) = .empty,
            screen_owner: ?*TreeAgent = null,
            workspace_root: []const u8 = "/tmp/workspace",
            lifecycle_view: FakeHookGate.HookView = FakeHookGate.HookView.empty(),
            hook_gate: FakeHookGate = .{},
            shell: struct {
                render_requests: render_request.RenderRequestState = .{},
            } = .{},

            fn deinit(self: *TreeApp) void {
                Rt.deinitSessionGrants(self, &self.main_agent);
                for (self.child_agents.items) |child| Rt.deinitSessionGrants(self, &child.agent);
                self.child_agents.deinit(self.alloc);
                self.permission_engine.deinit(self.alloc);
            }

            pub fn persistPermissionModePreference(_: *TreeApp, _: types.PermissionMode) !void {}

            pub fn writeDomainNotice(_: *TreeApp, _: types.SemanticNotice, _: bool) !void {}
        };

        fn modeRank(mode: types.PermissionMode) u8 {
            return switch (mode) {
                .ask => 0,
                .auto => 1,
                .yolo => 2,
            };
        }

        fn looserMode(a: types.PermissionMode, b: types.PermissionMode) types.PermissionMode {
            return if (modeRank(a) >= modeRank(b)) a else b;
        }

        fn effectiveMode(node_agents: []const *TreeAgent, parents: []const ?usize, idx: usize) types.PermissionMode {
            var cur = idx;
            while (true) {
                if (node_agents[cur].permission_mode) |own| return own;
                cur = parents[cur] orelse return .ask;
            }
        }

        fn finishFakeGate(app: *TreeApp, outcome: FakeHookGate.HookOutcome) !void {
            var taken = app.hook_gate.take(outcome);
            defer taken.deinit();
            try Rt.finishGatedChange(app, &taken);
        }

        fn testNestedMixedReset() !void {
            const Target = enum { main, child_a, child_b };
            const targets = [_]Target{ .child_b, .main, .child_a };
            for (targets) |which| {
                var trace = try debug_trace.TestTraceFile.start(std.testing.allocator, "perm-reset-nested.log", "permission");
                defer trace.deinit(std.testing.allocator);

                var app = TreeApp{
                    .alloc = std.testing.allocator,
                    .hook_gate = .{ .enabled = true },
                };
                defer app.deinit();

                app.main_agent.permission_mode = .ask;
                var child_a = TreeChild{ .agent = .{
                    .role = .subagent,
                    .root_instance = &app.main_agent,
                    .permission_mode = .yolo,
                    .session_persistence = .{ .v2 = .{ .value = "a-sess" } },
                } };
                var child_b = TreeChild{ .agent = .{
                    .role = .subagent,
                    .root_instance = &app.main_agent,
                    .permission_mode = .ask,
                    .session_persistence = .{ .v2 = .{ .value = "b-sess" } },
                } };
                var inst2 = TreeChild{ .agent = .{
                    .role = .instance,
                    .permission_mode = .yolo,
                    .session_persistence = .{ .v2 = .{ .value = "inst2-sess" } },
                } };
                var inst2_child = TreeChild{ .agent = .{
                    .role = .subagent,
                    .root_instance = &inst2.agent,
                    .permission_mode = .auto,
                    .session_persistence = .{ .v2 = .{ .value = "inst2-child-sess" } },
                } };
                try app.child_agents.appendSlice(app.alloc, &.{ &child_a, &child_b, &inst2, &inst2_child });
                try Rt.allowForSession(&app, &app.main_agent, "run_command", "/tmp/workspace::main", 0);
                try Rt.allowForSession(&app, &inst2.agent, "run_command", "/tmp/workspace::inst2", 0);

                const node_agents = [_]*TreeAgent{ &app.main_agent, &child_a.agent, &child_b.agent, &inst2.agent, &inst2_child.agent };
                const parents = [_]?usize{ null, 0, 1, null, 3 };
                const target_agent: *TreeAgent = switch (which) {
                    .main => &app.main_agent,
                    .child_a => &child_a.agent,
                    .child_b => &child_b.agent,
                };
                app.screen_owner = target_agent;

                // Hook gate observes the loosest override across the owner's tree (.yolo from child_a).
                try std.testing.expectEqual(ModeChange.pending, try Rt.tryReset(&app, target_agent, .typed));
                try std.testing.expectEqual(@as(usize, 1), app.hook_gate.begin_count);
                try std.testing.expectEqual(types.PermissionMode.yolo, app.hook_gate.last_change.?.old);
                try std.testing.expectEqual(types.PermissionMode.ask, app.hook_gate.last_change.?.target);
                try std.testing.expect(app.hook_gate.last_change.?.reset);

                // Refusing the hook leaves both trees and grants unchanged.
                try finishFakeGate(&app, .refused);
                try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.main_agent.permission_mode);
                try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), child_a.agent.permission_mode);
                try std.testing.expectEqual(@as(?types.PermissionMode, .ask), child_b.agent.permission_mode);
                try std.testing.expectEqual(@as(usize, 1), app.main_agent.session_grants.items.len);

                // Allowing the hook clears all subagent overrides under main without touching inst2.
                try std.testing.expectEqual(ModeChange.pending, try Rt.tryReset(&app, target_agent, .typed));
                try std.testing.expectEqual(types.PermissionMode.yolo, app.hook_gate.last_change.?.old);
                try finishFakeGate(&app, .allowed);

                try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.main_agent.permission_mode);
                try std.testing.expectEqual(@as(?types.PermissionMode, null), child_a.agent.permission_mode);
                try std.testing.expectEqual(@as(?types.PermissionMode, null), child_b.agent.permission_mode);
                for (0..3) |i| {
                    try std.testing.expectEqual(types.PermissionMode.ask, effectiveMode(&node_agents, &parents, i));
                    try std.testing.expectEqual(types.PermissionMode.ask, Rt.modeOf(&app, node_agents[i]));
                }
                try std.testing.expectEqual(@as(usize, 0), app.main_agent.session_grants.items.len);

                try std.testing.expectEqual(@as(?types.PermissionMode, .yolo), inst2.agent.permission_mode);
                try std.testing.expectEqual(@as(?types.PermissionMode, .auto), inst2_child.agent.permission_mode);
                try std.testing.expectEqual(@as(usize, 1), inst2.agent.session_grants.items.len);

                // A second reset once main's tree is ask is not gated by inst2 and records override_cleared=false.
                try std.testing.expectEqual(ModeChange.applied, try Rt.tryReset(&app, target_agent, .typed));
                try std.testing.expectEqual(@as(usize, 2), app.hook_gate.begin_count);

                const log = try trace.finish(std.testing.allocator, 64 * 1024);
                defer std.testing.allocator.free(log);
                const first_needle = if (which == .main)
                    "event=permission_reset v=1 subagent=false override_cleared=true"
                else
                    "event=permission_reset v=1 subagent=true override_cleared=true";
                const second_needle = if (which == .main)
                    "event=permission_reset v=1 subagent=false override_cleared=false"
                else
                    "event=permission_reset v=1 subagent=true override_cleared=false";
                const first_idx = std.mem.find(u8, log, first_needle) orelse return error.TestUnexpectedResult;
                const second_idx = std.mem.find(u8, log, second_needle) orelse return error.TestUnexpectedResult;
                try std.testing.expect(first_idx < second_idx);
            }
        }

        fn testNestedYoloResetAndInherit() !void {
            const init_modes = [_]types.PermissionMode{ .ask, .auto, .yolo };
            for (init_modes) |main_init| {
                var app = TreeApp{ .alloc = std.testing.allocator };
                defer app.deinit();

                app.main_agent.permission_mode = main_init;
                var child_a = TreeChild{ .agent = .{
                    .role = .subagent,
                    .root_instance = &app.main_agent,
                    .permission_mode = .yolo,
                } };
                var child_b = TreeChild{ .agent = .{
                    .role = .subagent,
                    .root_instance = &app.main_agent,
                    .permission_mode = .yolo,
                } };
                try app.child_agents.appendSlice(app.alloc, &.{ &child_a, &child_b });
                app.screen_owner = &child_b.agent;

                const node_agents = [_]*TreeAgent{ &app.main_agent, &child_a.agent, &child_b.agent };
                const parents = [_]?usize{ null, 0, 1 };

                try std.testing.expectEqual(ModeChange.applied, try Rt.tryReset(&app, &child_b.agent, .typed));
                try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.main_agent.permission_mode);
                try std.testing.expectEqual(@as(?types.PermissionMode, null), child_a.agent.permission_mode);
                try std.testing.expectEqual(@as(?types.PermissionMode, null), child_b.agent.permission_mode);
                for (0..3) |i| {
                    try std.testing.expectEqual(types.PermissionMode.ask, effectiveMode(&node_agents, &parents, i));
                    try std.testing.expectEqual(types.PermissionMode.ask, Rt.modeOf(&app, node_agents[i]));
                }

                // Raising main to auto lets both cleared subagents inherit auto instead of staying pinned.
                Rt.setMode(&app, &app.main_agent, .auto);
                try std.testing.expectEqual(@as(?types.PermissionMode, null), child_a.agent.permission_mode);
                try std.testing.expectEqual(@as(?types.PermissionMode, null), child_b.agent.permission_mode);
                for (0..3) |i| {
                    try std.testing.expectEqual(types.PermissionMode.auto, effectiveMode(&node_agents, &parents, i));
                    try std.testing.expectEqual(types.PermissionMode.auto, Rt.modeOf(&app, node_agents[i]));
                }
            }
        }

        fn testNestedResolverResetWithoutLock() !void {
            const R = struct {
                const FakeResolver = struct {
                    mutex: *std.Io.Mutex,
                    node_agents: []const *ResolverAgent,
                    parents: []const ?usize,
                    calls: usize = 0,
                    locked_seen: bool = false,

                    pub fn currentMode(self: *@This(), _: std.mem.Allocator, child_id: []const u8) error{Unavailable}!types.PermissionMode {
                        self.calls += 1;
                        if (!self.mutex.tryLock()) {
                            self.locked_seen = true;
                            return error.Unavailable;
                        }
                        self.mutex.unlock(io_mod.getIo());
                        const idx: usize = child_id[0] - '0';
                        var cur = self.parents[idx] orelse return .ask;
                        while (true) {
                            if (self.node_agents[cur].permission_mode) |own| return own;
                            cur = self.parents[cur] orelse return .ask;
                        }
                    }
                };
                const FakeChildRun = struct {
                    child_id: []const u8,
                    admission: struct { permission_mode: types.PermissionMode } = .{ .permission_mode = .yolo },
                    authority_resolver: *FakeResolver,
                };
                const ResolverAgent = struct {
                    role: agents.Role = .instance,
                    root_instance: ?*@This() = null,
                    permission_mode: ?types.PermissionMode = .ask,
                    session_grants: std.ArrayList(types.PermissionGrant) = .empty,
                    child_run: ?FakeChildRun = null,
                    worker: TestWorker = .{},
                };
                const ResolverChild = struct {
                    agent: ResolverAgent = .{},
                };
                const ResolverApp = struct {
                    alloc: std.mem.Allocator,
                    permission_engine: permissions.PermissionEngine = .{},
                    permission_state: State = .{},
                    main_agent: ResolverAgent = .{},
                    child_agents: std.ArrayList(*ResolverChild) = .empty,
                    screen_owner: ?*ResolverAgent = null,
                    shell: struct { render_requests: render_request.RenderRequestState = .{} } = .{},
                    pub fn persistPermissionModePreference(_: *@This(), _: types.PermissionMode) !void {}
                };
            };
            const ResRt = Runtime(R.ResolverApp);
            var rapp = R.ResolverApp{ .alloc = std.testing.allocator };
            var child_a = R.ResolverChild{ .agent = .{
                .role = .subagent,
                .root_instance = &rapp.main_agent,
                .permission_mode = .yolo,
            } };
            var child_b = R.ResolverChild{ .agent = .{
                .role = .subagent,
                .root_instance = &rapp.main_agent,
                .permission_mode = .ask,
            } };
            defer {
                ResRt.deinitSessionGrants(&rapp, &rapp.main_agent);
                ResRt.deinitSessionGrants(&rapp, &child_a.agent);
                ResRt.deinitSessionGrants(&rapp, &child_b.agent);
                rapp.child_agents.deinit(rapp.alloc);
                rapp.permission_engine.deinit(rapp.alloc);
            }
            const node_agents = [_]*R.ResolverAgent{ &rapp.main_agent, &child_a.agent, &child_b.agent };
            const parents = [_]?usize{ null, 0, 1 };
            var resolver = R.FakeResolver{
                .mutex = &rapp.permission_state.authority_mutex,
                .node_agents = &node_agents,
                .parents = &parents,
            };
            child_a.agent.child_run = .{ .child_id = "1", .authority_resolver = &resolver };
            child_b.agent.child_run = .{ .child_id = "2", .authority_resolver = &resolver };
            try rapp.child_agents.appendSlice(rapp.alloc, &.{ &child_a, &child_b });
            rapp.screen_owner = &child_b.agent;

            // Resetting child_b (.ask) under child_a (.yolo) must not escalate child_b via inheritance.
            try std.testing.expectEqual(ModeChange.applied, try ResRt.tryReset(&rapp, &child_b.agent, .typed));
            try std.testing.expectEqual(types.PermissionMode.ask, ResRt.modeOf(&rapp, &child_b.agent));
            try std.testing.expectEqual(types.PermissionMode.ask, ResRt.modeOf(&rapp, &child_a.agent));
            try std.testing.expect(!resolver.locked_seen);

            // When child_a is .auto and child_b inherits (null), tryReset resolves child_b without holding the lock.
            child_a.agent.permission_mode = .auto;
            const calls_before = resolver.calls;
            try std.testing.expectEqual(ModeChange.applied, try ResRt.tryReset(&rapp, &child_b.agent, .typed));
            try std.testing.expect(resolver.calls > calls_before);
            try std.testing.expect(!resolver.locked_seen);
            try std.testing.expectEqual(types.PermissionMode.ask, ResRt.modeOf(&rapp, &child_b.agent));
        }

        fn testNestedTreeResetFuzz() !void {
            const max_nodes = 16;
            const seeds = [_]u64{ 0x2468_ace0, 0x1357_9bdf, 0xcafe_babe, 0x8bad_f00d };
            const opt_modes = [_]?types.PermissionMode{ null, .ask, .auto, .yolo };
            var seen_depths = [_]bool{ false, false, false, false };

            for (seeds) |seed| {
                var prng = std.Random.DefaultPrng.init(seed);
                const rng = prng.random();

                for (0..64) |_| {
                    var app = TreeApp{ .alloc = std.testing.allocator };
                    defer app.deinit();

                    var pool: [max_nodes]TreeChild = undefined;
                    var node_agents: [max_nodes]*TreeAgent = undefined;
                    var parents: [max_nodes]?usize = undefined;
                    var levels: [max_nodes]usize = undefined;
                    var valid_parents: [max_nodes]usize = undefined;

                    // First root instance and a random tree of depth 1..4.
                    const main_depth = 1 + rng.uintLessThan(usize, 4);
                    seen_depths[main_depth - 1] = true;
                    const main_children = if (main_depth == 1) 0 else (main_depth - 1) + rng.uintLessThan(usize, 5);
                    app.main_agent.permission_mode = opt_modes[rng.uintLessThan(usize, opt_modes.len)];
                    node_agents[0] = &app.main_agent;
                    parents[0] = null;
                    levels[0] = 1;
                    var total: usize = 1;

                    for (0..main_children) |c| {
                        const parent_idx = if (c < main_depth - 1) c else blk: {
                            var vp_len: usize = 0;
                            for (0..total) |cand| {
                                if (levels[cand] < main_depth) {
                                    valid_parents[vp_len] = cand;
                                    vp_len += 1;
                                }
                            }
                            break :blk valid_parents[rng.uintLessThan(usize, vp_len)];
                        };
                        pool[total] = .{ .agent = .{
                            .role = .subagent,
                            .root_instance = &app.main_agent,
                            .permission_mode = opt_modes[rng.uintLessThan(usize, opt_modes.len)],
                        } };
                        node_agents[total] = &pool[total].agent;
                        parents[total] = parent_idx;
                        levels[total] = levels[parent_idx] + 1;
                        try app.child_agents.append(app.alloc, &pool[total]);
                        total += 1;
                    }

                    // Independent second root instance and random children (depth 1..4).
                    const inst2_idx = total;
                    const inst2_children = rng.uintLessThan(usize, 5);
                    pool[inst2_idx] = .{ .agent = .{
                        .role = .instance,
                        .permission_mode = opt_modes[rng.uintLessThan(usize, opt_modes.len)],
                        .session_persistence = .{ .v2 = .{ .value = "inst2-sess" } },
                    } };
                    node_agents[inst2_idx] = &pool[inst2_idx].agent;
                    parents[inst2_idx] = null;
                    levels[inst2_idx] = 1;
                    try app.child_agents.append(app.alloc, &pool[inst2_idx]);
                    total += 1;

                    for (0..inst2_children) |_| {
                        var vp_len: usize = 0;
                        for (inst2_idx..total) |cand| {
                            if (levels[cand] < 4) {
                                valid_parents[vp_len] = cand;
                                vp_len += 1;
                            }
                        }
                        const parent_idx = valid_parents[rng.uintLessThan(usize, vp_len)];
                        pool[total] = .{ .agent = .{
                            .role = .subagent,
                            .root_instance = &pool[inst2_idx].agent,
                            .permission_mode = opt_modes[rng.uintLessThan(usize, opt_modes.len)],
                            .session_persistence = .{ .v2 = .{ .value = "inst2-sub-sess" } },
                        } };
                        node_agents[total] = &pool[total].agent;
                        parents[total] = parent_idx;
                        levels[total] = levels[parent_idx] + 1;
                        try app.child_agents.append(app.alloc, &pool[total]);
                        total += 1;
                    }

                    // Shuffle child_agents order so reset does not rely on parent-before-child ordering.
                    const items = app.child_agents.items;
                    if (items.len > 1) {
                        var i = items.len - 1;
                        while (i > 0) : (i -= 1) {
                            const j = rng.uintLessThan(usize, i + 1);
                            const tmp = items[i];
                            items[i] = items[j];
                            items[j] = tmp;
                        }
                    }

                    var before_raw: [max_nodes]?types.PermissionMode = undefined;
                    var before_eff: [max_nodes]types.PermissionMode = undefined;
                    for (0..total) |i| {
                        before_raw[i] = node_agents[i].permission_mode;
                        before_eff[i] = effectiveMode(node_agents[0..total], parents[0..total], i);
                    }

                    const target = rng.uintLessThan(usize, total);
                    const target_in_main = target < inst2_idx;
                    const target_owner_idx: usize = if (target_in_main) 0 else inst2_idx;
                    var expected_old: types.PermissionMode = before_raw[target_owner_idx] orelse .ask;
                    for (0..total) |i| {
                        if ((i < inst2_idx) != target_in_main or i == target_owner_idx) continue;
                        if (before_raw[i]) |own| expected_old = looserMode(expected_old, own);
                    }

                    app.hook_gate.enabled = rng.uintLessThan(u8, 2) == 0;
                    app.screen_owner = node_agents[target];
                    const outcome = try Rt.tryReset(&app, node_agents[target], .typed);
                    if (app.hook_gate.enabled and expected_old != .ask) {
                        try std.testing.expectEqual(ModeChange.pending, outcome);
                        try std.testing.expectEqual(@as(usize, 1), app.hook_gate.begin_count);
                        try std.testing.expectEqual(expected_old, app.hook_gate.last_change.?.old);
                        if (rng.uintLessThan(u8, 2) == 0) {
                            try finishFakeGate(&app, .refused);
                            for (0..total) |i| {
                                try std.testing.expectEqual(before_raw[i], node_agents[i].permission_mode);
                            }
                            try std.testing.expectEqual(ModeChange.pending, try Rt.tryReset(&app, node_agents[target], .typed));
                            try std.testing.expectEqual(expected_old, app.hook_gate.last_change.?.old);
                        }
                        try finishFakeGate(&app, .allowed);
                    } else {
                        try std.testing.expectEqual(ModeChange.applied, outcome);
                        try std.testing.expectEqual(@as(usize, 0), app.hook_gate.begin_count);
                    }

                    for (0..total) |i| {
                        const after_eff = effectiveMode(node_agents[0..total], parents[0..total], i);
                        try std.testing.expect(modeRank(after_eff) <= modeRank(before_eff[i]));
                        if ((i < inst2_idx) == target_in_main) {
                            try std.testing.expectEqual(types.PermissionMode.ask, after_eff);
                            try std.testing.expectEqual(types.PermissionMode.ask, Rt.modeOf(&app, node_agents[i]));
                            if (i == target_owner_idx) {
                                try std.testing.expectEqual(@as(?types.PermissionMode, .ask), node_agents[i].permission_mode);
                            } else {
                                try std.testing.expectEqual(@as(?types.PermissionMode, null), node_agents[i].permission_mode);
                            }
                        } else {
                            try std.testing.expectEqual(before_raw[i], node_agents[i].permission_mode);
                            try std.testing.expectEqual(before_eff[i], after_eff);
                        }
                    }
                }
            }

            for (seen_depths) |seen| try std.testing.expect(seen);
        }
    };

    try T.testNestedMixedReset();
    try T.testNestedYoloResetAndInherit();
    try T.testNestedResolverResetWithoutLock();
    try T.testNestedTreeResetFuzz();
}
