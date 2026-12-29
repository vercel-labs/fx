const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const monitor_supported = @import("../monitor/monitor.zig").supported;
const agents = @import("../agents/agents.zig");
const profiles = @import("../profiles/profiles.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const runtime_deps = @import("../agent/runtime/deps.zig");
const agent_stream_provider = @import("../agent/stream_provider.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const command_admission = @import("../permissions/command_admission.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const shared_theme = @import("../shared/theme.zig");
const code_highlight = @import("../agent/presentation/code_highlight.zig");
const code_highlight_languages = @import("../agent/presentation/code_highlight_languages.zig");
const app_callbacks = @import("app_callbacks.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const runtime_lifecycle = @import("../agent/runtime/lifecycle.zig");
const runtime_user_hooks = @import("../agent/runtime/user_hooks.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_hook_gate_runtime = @import("app_hook_gate_runtime.zig");
const setting_change = @import("../config/setting_change.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const hooks = @import("../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const cond_wait = @import("../shared/cond_wait.zig");
const settings_catalog = @import("../config/settings_catalog.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const mcp_elicitation_interaction = @import("../mcp/elicitation_interaction.zig");
const permissions = @import("../permissions/permissions.zig");
const prompt_policy_contract = @import("../config/prompt_policy.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const session_runtime = @import("../session/session.zig");
const session_usage = @import("../session_usage/session_usage.zig");
const result_store = @import("../session/result_store.zig");
const session_child_store = @import("../session/session_child_store.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const subagent_agent_adapter = @import("../subagent/agent_adapter.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_intercom_runtime = @import("app_intercom_runtime.zig");
const subagent_domain = @import("../subagent/domain.zig");
const subagent_execution = @import("../subagent/execution.zig");
const subagent_authority = @import("../subagent/authority.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const diff = @import("../output/diff.zig");
const tool_args = @import("../tooling/tool_args.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const tool_projection_mod = @import("../tooling/tool_projection.zig");
const model_tool_schema = @import("../tooling/model_tool_schema.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const context_contract = @import("../workspace/context_contract.zig");
const provider_set = @import("../gateway/provider_set.zig");
const test_builtin_gateway = if (@import("builtin").is_test)
    @import("../../builtins/gateway.zig")
else
    struct {};
const test_builtin_tools = if (@import("builtin").is_test)
    @import("../../builtins/tools.zig")
else
    struct {};
const tool_presentation = @import("../tooling/tool_presentation.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const mcp_call_capability = @import("../tool_bridge/tool_bridge.zig").capability;
const session_permission_state = @import("../permissions/session_permission_state.zig");
const permission_prompter = @import("../permissions/permission_prompter.zig");
const permission_request = @import("../permissions/permission_request.zig");
const toolbox = @import("../tooling/toolbox.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const skill_invocation = @import("../skills/skill_invocation.zig");
const web_fetch_runtime = @import("../tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("../tooling/web_search_runtime.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const js_host_workspace = @import("../hosts/js_host_workspace.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;

/// Holds a setting change for its ConfigChange hooks (RULES H3, RULES S1). True when the change must not apply now: its check
/// waits, or the check could not start (a notice says so). False when no trusted hook would run for it: the caller
/// applies the change now. A refusal arrives when the check finishes (`finishGatedSetting`). An App without a hook gate
/// never asks. The gate copies the change, so its strings may go away once this returns.
pub fn holdConfigChange(app: anytype, agent: anytype, change: setting_change.SettingChange) !bool {
    if (comptime !experiment_build.included or !@hasField(@TypeOf(app.*), "hook_gate")) return false;
    const lifecycle = Runtime(@TypeOf(app.*)).lifecycleContext(app, agent);
    const session_id = app_session_runtime.Runtime(@TypeOf(app.*)).activeSessionId(agent);
    const started = app.hook_gate.begin(lifecycle, .{ .setting = change }, @intFromPtr(agent), session_id) catch |err| {
        switch (err) {
            error.HookGateBusy => app_permission_runtime.Runtime(@TypeOf(app.*)).writeChangeNotice(app, "A hook check is still running. Press Esc twice to stop it."),
            else => {
                debug_trace.logf("hooks", "refused the setting change: its hook check could not start: {t}", .{err});
                app_permission_runtime.Runtime(@TypeOf(app.*)).writeChangeNotice(app, "The setting change was refused: its hook check could not start.");
            },
        }
        return true;
    };
    return started;
}

/// `holdConfigChange` for the screen agent, which the settings, statusline, sound, and history commands act on. The guard
/// comes first, so an App without a hook gate never reaches `screenAgentOf`.
pub fn holdScreenConfigChange(app: anytype, change: setting_change.SettingChange) !bool {
    if (comptime !experiment_build.included or !@hasField(@TypeOf(app.*), "hook_gate")) return false;
    return holdConfigChange(app, agents.screenAgentOf(app), change);
}

/// Holds an on/off change of a screen setting for its ConfigChange hooks (RULES H3). True when it must not apply now. The
/// settings menu, the typed settings commands, and the picker's speed all ask through this one shape.
pub fn holdOnOffSetting(app: anytype, setting: settings_catalog.SettingId, enabled: bool) !bool {
    return holdScreenConfigChange(app, setting_change.onOffSettingChange(setting, enabled));
}

/// Shows the notices of a settings or model hook, each under the `hooks` topic with its tone. A
/// notice that cannot be shown is traced; the change's decision stands either way.
pub fn showHookNotices(app: anytype, notices: []const runtime_user_hooks.HookNotice, change: []const u8) void {
    for (notices) |notice| {
        app.writeDomainNotice(.{
            .topic = "hooks",
            .tone = switch (notice.tone) {
                .neutral => .neutral,
                .warning => .warning,
            },
            .body = notice.text,
        }, true) catch |err| {
            debug_trace.logf("hooks", "dropped {s} hook notice: tone={s} bytes={d}: {t}", .{ change, @tagName(notice.tone), notice.text.len, err });
        };
    }
}

/// Starts the PostModelSwitch check for a model change that already applied, on the hook gate (RULES H3). Its notices show
/// when the check ends, and its context waits for the session's next turn. The gate is idle here, because the model
/// change either applied with no check pending or finished its own check first. An App without a hook gate never asks.
pub fn announceModelSwitch(app: anytype, agent: anytype, old_model: []const u8, new_model: []const u8) void {
    if (comptime !@hasField(@TypeOf(app.*), "hook_gate")) return;
    const lifecycle = Runtime(@TypeOf(app.*)).lifecycleContext(app, agent);
    const session_id = app_session_runtime.Runtime(@TypeOf(app.*)).activeSessionId(agent);
    const change: app_hook_gate_runtime.Change = .{ .model_switched = .{ .from = old_model, .to = new_model } };
    _ = app.hook_gate.begin(lifecycle, change, @intFromPtr(agent), session_id) catch |err| {
        debug_trace.logf("hooks", "could not start the PostModelSwitch check: {t}", .{err});
        return;
    };
}

/// What a finished hook check reaches: the agent it is for, or why it reaches none (`Reach`).
fn GatedTarget(comptime Agent: type) type {
    return union(enum) {
        agent: Agent,
        dropped: app_hook_gate_runtime.Reach,
    };
}

/// The one decision of where a finished hook check lands (RULES H3), so every finish applies it to the right agent or
/// names why it was dropped. A screen change is the screen agent's, in the session it was made in. A pick and the
/// PostModelSwitch check of a switch are the agent the check started for (`Taken.agent_key`), whatever opened, closed,
/// or showed while its hooks ran, found by the one lookup of open agents (`openAgentAt`); an agent or instance that
/// closed took its check with it (`forgetAgent`). One exception: main's model choice is the screen's selection, so
/// main's pick applies only while main is on screen. A subagent keeps its own choice in its session, and a switch's
/// notices and context need no screen, so those reach their agent wherever the screen is.
pub fn gatedTarget(app: anytype, taken: *const app_hook_gate_runtime.Taken) GatedTarget(@TypeOf(agents.screenAgentOf(app))) {
    const App = @TypeOf(app.*);
    const owner = taken.change.owner();
    const key = taken.agent_key orelse return .{ .dropped = .agent_closed };
    const screen = agents.screenAgentOf(app);
    const agent = switch (owner) {
        .screen => screen,
        .pick, .switched => (if (comptime @hasDecl(App, "openAgentAt"))
            app.openAgentAt(key)
        else if (@intFromPtr(screen) == key) screen else null) orelse return .{ .dropped = .agent_closed },
    };
    if (@intFromPtr(agent) != key) return .{ .dropped = .screen_changed };
    if (comptime @hasField(App, "main_agent")) {
        if (owner == .pick and agent == &app.main_agent and agent != screen) return .{ .dropped = .screen_changed };
    }
    if (!app_hook_gate_runtime.sameSession(taken, app_session_runtime.Runtime(App).activeSessionId(agent))) {
        return .{ .dropped = .session_changed };
    }
    return .{ .agent = agent };
}

/// The instruction filter state for a context gather on this agent: the lifecycle that the user's
/// InstructionsLoaded hooks run with. An App without user hooks gets no filter.
fn instructionFilterState(app: anytype, agent: anytype) runtime_user_hooks.InstructionFilterState {
    if (comptime !@hasField(@TypeOf(app.*), "user_hooks")) return .{};
    return .{ .lifecycle = Runtime(@TypeOf(app.*)).lifecycleContext(app, agent) };
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        const ToolAuthorityView = struct {
            mode: PermissionMode,
            grants: []const PermissionGrant,
            rules: types.PermissionRuleSet,
        };

        fn appAccessScope(app: *const App) ?workspace_access.AccessScope {
            if (comptime @hasDecl(App, "workspaceAccessScope")) {
                return app.workspaceAccessScope();
            }
            return null;
        }

        fn appHostWorkspaceInfo(app: *const App) ?*const js_host_workspace.Info {
            if (comptime @hasDecl(App, "workspaceHostInfo")) {
                return app.workspaceHostInfo();
            }
            return null;
        }

        const TurnWorkspace = struct {
            root: []const u8,
            access_scope: ?workspace_access.AccessScope,
        };

        /// A host workspace owns the root that tools, turns, and project
        /// context use; otherwise the app's local workspace does.
        fn turnWorkspace(app: *const App) TurnWorkspace {
            if (appHostWorkspaceInfo(app)) |info| return .{
                .root = info.root(),
                .access_scope = workspace_access.AccessScope.primaryOnly(info.root()),
            };
            return .{ .root = app.workspace_root, .access_scope = appAccessScope(app) };
        }

        fn modelVisibleProjectContext(app: *App, agent: *AppAgent) []const u8 {
            if (comptime @hasField(App, "context_enabled")) {
                if (!app.context_enabled) return "";
            }
            if (agent.worker.active_context_snapshot) |snapshot| return snapshot.modelVisibleBytes();
            return agent.context_snapshot.modelVisibleBytes();
        }

        /// `agent`'s tool context. A subagent's reads its run's admission. An
        /// instance's reads a copy of the permission rules taken now, in
        /// `rules_arena`, which must outlive every use of the context: an
        /// `/allowlist` reload frees the live rules on the UI thread while
        /// a worker's call reads them.
        pub fn toolContext(
            app: *App,
            agent: *AppAgent,
            rules_arena: Allocator,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) Allocator.Error!tool_runtime.Context {
            return toolContextInner(app, agent, rules_arena, ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url, true);
        }

        fn toolContextInner(
            app: *App,
            agent: *AppAgent,
            rules_arena: Allocator,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
            resolve_child_authority: bool,
        ) Allocator.Error!tool_runtime.Context {
            const authority = childToolAuthorityInner(app, agent, rules_arena, resolve_child_authority) orelse ToolAuthorityView{
                .mode = app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent).mode,
                // An instance's approvals sit in a list that every agent's
                // worker adds to, so a call that reads them takes a copy
                // with `mergeLiveGrants`.
                .grants = &.{},
                .rules = try app_permission_runtime.Runtime(App).rulesCopy(app, rules_arena),
            };
            const selection: model_provider.ProviderSelection = if (childRun(agent)) |run| .{ .provider = run.admission.provider, .model = run.admission.model } else try provider_runtime.selectionCopy(app, agent, rules_arena);
            if (childRun(agent) != null) debug_trace.eventf("provider", "selection.snapshot", .{}, "v=1 source=admission locked=false owned=false reads=0", .{});
            var ctx = toolContextWithAuthority(
                app,
                agent,
                ignored_list_entries,
                max_list_entries,
                max_read_file_lines,
                max_read_file_line_len,
                max_command_output_bytes,
                gateway_retry_count,
                gateway_chat_url,
                authority,
                selection,
            );
            if (resolve_child_authority) {
                if (childRun(agent)) |run| {
                    if (childIsPeerTainted(agent, run)) {
                        try refreshTaintedChildToolContext(app, agent, &ctx, run, rules_arena);
                    }
                }
            }
            return ctx;
        }

        /// The current run of the agent this thread works for, when it is a
        /// subagent.
        /// The tools a turn may be shown. A subagent's come from its
        /// admission's permission mode and rules, fixed when it was admitted;
        /// in its own context it has no subagent host, so `subagent` is left
        /// out. Main's come from the job's permission mode.
        fn turnToolProjection(
            app: *App,
            agent: *AppAgent,
            alloc: Allocator,
            permission_mode: types.PermissionMode,
        ) !tool_projection_mod.EffectiveToolProjection {
            if (comptime @hasDecl(App, "snapshotSubagentModelToolProjection")) {
                if (childRun(agent)) |run| return app.snapshotSubagentModelToolProjection(
                    agent,
                    alloc,
                    run.admission.permission_mode,
                    run.admission.rules,
                );
            }
            return app.snapshotModelToolProjection(agent, alloc, permission_mode);
        }

        fn admittedTool(run: *const agents.ChildRun, name: []const u8) bool {
            for (run.admission.tool_names) |tool| if (std.mem.eql(u8, tool, name)) return true;
            return false;
        }

        fn childRun(agent: *AppAgent) ?*agents.ChildRun {
            if (comptime !agents.hasAgentField(App, "child_run")) return null;
            return if (agent.child_run) |*run| run else null;
        }

        /// The approvals a check or an execution by `agent`'s turn reads: the
        /// turn's own list, `own`, followed by a copy of its instance's taken
        /// under the authority lock at that moment, in `arena`. The turn's list
        /// holds what it was given when it began and what it answered itself;
        /// an agent's worker adds to the instance's list while the turn runs,
        /// and the list moves when it grows, so a call that reads the
        /// instance's approvals holds a copy and never the list. The caller
        /// gives an arena that ends with the check or the execution, so a
        /// turn keeps no copy of it. A subagent's own tools read the run's
        /// approvals, which its authority resolves from the instance at every
        /// call. When the copy cannot be made the call sees `own` alone and
        /// asks for the rest.
        pub fn mergeLiveGrants(app: *App, agent: *AppAgent, arena: Allocator, own: []const PermissionGrant) []const PermissionGrant {
            if (childRun(agent) != null) return own;
            return app_permission_runtime.Runtime(App).copyGrantsAfter(app, agent, arena, own) catch own;
        }

        /// The request an execution of `request` runs under: the call's own
        /// approvals, followed by a copy of its instance's taken now, in
        /// `arena`. `executeToolCallAuthorized` takes the list a call runs
        /// under from the request and overwrites any list set on the context,
        /// so the nested check of a command's own `fx mcp call` reads this one.
        fn requestForExecution(app: *App, agent: *AppAgent, arena: Allocator, request: agent_runtime.ToolExecutionRequest) agent_runtime.ToolExecutionRequest {
            var execution = request;
            execution.session_grants = mergeLiveGrants(app, agent, arena, request.session_grants);
            execution.call.mcp_tool = request.call.mcp_tool orelse executionMcpToolName(app, agent, arena, request.call);
            return execution;
        }

        /// The names of the MCP tool `call` runs, from the catalog or the
        /// session's record of the tools it called
        /// (`app_session_runtime.Runtime.liveMcpToolName`), so its result
        /// names it for the person even when the tool went away. Only the
        /// person's line reads them, so a failed lookup leaves the guess from
        /// the alias. Lives in `arena`.
        fn executionMcpToolName(app: *App, agent: *AppAgent, arena: Allocator, call: types.ToolCall) ?types.McpToolName {
            if (comptime !@hasField(App, "main_agent")) return null;
            return app_session_runtime.Runtime(App).liveMcpToolName(app, agent, arena, call.name, call.arguments_json) catch null;
        }

        fn childIsPeerTainted(agent: *AppAgent, run: *const agents.ChildRun) bool {
            return run.isPeerTainted() or (if (comptime agents.hasAgentField(App, "worker")) agent.worker.activeTurnIsPeerTainted() else false);
        }

        fn agentIsPeerTainted(agent: *AppAgent) bool {
            if (childRun(agent)) |run| return childIsPeerTainted(agent, run);
            return if (comptime agents.hasAgentField(App, "worker")) agent.worker.activeTurnIsPeerTainted() else false;
        }

        fn taintedChildBaseMode(app: *App, agent: *AppAgent, run: *const agents.ChildRun) PermissionMode {
            const own = app_permission_runtime.Runtime(App).screenModeOf(app, agent);
            return if (own) |mode| subagent_authority.capChildMode(run.admission.permission_mode, mode) else run.admission.permission_mode;
        }

        /// Caps a peer-tainted subagent against its live parent mode (via
        /// `authority_resolver.liveModeWithTaint`), its admission mode, and any
        /// mode chosen on its own screen, failing closed to `.ask` on error.
        fn taintedChildMode(run: *const agents.ChildRun, own: ?PermissionMode, arena: Allocator) PermissionMode {
            const admitted = if (own) |mode| subagent_authority.capChildMode(run.admission.permission_mode, mode) else run.admission.permission_mode;
            const resolved = run.authority_resolver.liveModeWithTaint(
                arena,
                run.child_id,
                userPermissionMode(run, true),
                true,
            ) catch return .ask;
            return subagent_authority.capChildMode(resolved, admitted);
        }

        fn resolveChildAuthoritySnapshot(run: *const agents.ChildRun, arena: Allocator, peer_tainted: bool) subagent_authority.Error!subagent_authority.Snapshot {
            if (userPermissionMode(run, peer_tainted)) |mode| {
                return run.authority_resolver.resolveForUser(arena, run.child_id, mode, peer_tainted);
            }
            return run.authority_resolver.resolveWithTaint(arena, run.child_id, peer_tainted);
        }

        /// A subagent's tools work under its run's admission, never main's
        /// permission engine, in the mode chosen on its own screen if any.
        /// Once peer-tainted, the mode is capped against the live parent mode.
        fn childToolAuthority(app: *App, agent: *AppAgent, arena: Allocator) ?ToolAuthorityView {
            return childToolAuthorityInner(app, agent, arena, true);
        }

        fn childToolAuthorityInner(app: *App, agent: *AppAgent, arena: Allocator, resolve_child_authority: bool) ?ToolAuthorityView {
            const run = childRun(agent) orelse return null;
            const own = app_permission_runtime.Runtime(App).screenModeOf(app, agent);
            const mode = if (resolve_child_authority and childIsPeerTainted(agent, run))
                taintedChildMode(run, own, arena)
            else
                own orelse run.admission.permission_mode;
            return .{
                .mode = mode,
                .grants = run.admission.grants,
                .rules = run.admission.rules,
            };
        }

        fn applyChildAuthoritySnapshot(
            app: *App,
            agent: *AppAgent,
            ctx: *tool_runtime.Context,
            run: *const agents.ChildRun,
            arena: Allocator,
            snapshot: subagent_authority.Snapshot,
        ) Allocator.Error!void {
            ctx.permission_mode = subagent_authority.capChildMode(snapshot.permission_mode, taintedChildBaseMode(app, agent, run));
            ctx.permission_rules = snapshot.rules;
            ctx.permission_grants = &.{};
            ctx.session_grants = &.{};
            if (snapshot.mcp_view) |view| {
                const copy = try arena.create(mcp_access.View);
                copy.* = view;
                ctx.mcp_access = .{ .scoped = .{ .captured = copy } };
            } else {
                ctx.mcp_access = .disabled;
            }
            const state = try arena.create(session_permission_state.State);
            state.* = snapshot.permission_state;
            ctx.permission_state_override = state;
            ctx.advertised_dynamic_tool_names = snapshot.view().integrations;
        }

        fn failClosedTaintedChildToolContext(ctx: *tool_runtime.Context) void {
            ctx.permission_mode = .ask;
            ctx.permission_grants = &.{};
            ctx.session_grants = &.{};
            ctx.mcp_access = .disabled;
            ctx.advertised_dynamic_tool_names = &.{};
        }

        fn refreshTaintedChildToolContext(
            app: *App,
            agent: *AppAgent,
            ctx: *tool_runtime.Context,
            run: *const agents.ChildRun,
            arena: Allocator,
        ) Allocator.Error!void {
            const snapshot = resolveChildAuthoritySnapshot(run, arena, true) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            };
            try applyChildAuthoritySnapshot(app, agent, ctx, run, arena, snapshot);
        }

        /// Narrows a tool context to a subagent's run: its own provider, model,
        /// and credential, web search only when its provider has it, and no
        /// subagent host, so a subagent never starts subagents. Its auto-mode
        /// reviewer runs as main's does, on the user's requests the run
        /// carries, never on main's messages to it. Hiding a tool from the model does
        /// not stop a call to it; `childLiveToolAuthority` refuses any tool
        /// outside the admission.
        fn applyChildToolContext(app: *App, agent: *AppAgent, ctx: *tool_runtime.Context, run: *agents.ChildRun) void {
            ctx.remote_setup_allowed = false;
            ctx.permission_state_override = &run.admission.permission_state;
            if (childIsPeerTainted(agent, run)) {
                failClosedTaintedChildToolContext(ctx);
            } else {
                ctx.session_grants = run.admission.grants;
                ctx.advertised_dynamic_tool_names = run.admission.integration_names;
                ctx.mcp_access = if (run.admission.mcp_view) |*view|
                    .{ .scoped = .{ .captured = view } }
                else
                    .disabled;
            }
            // A child's `subagent` calls go to its own host, which the tool
            // context already holds, as main's go to main's.
            // A run main started asks through its turn, so the request is
            // registered and main is told; it still waits on this child's own
            // worker, whose screen shows it too. A turn the person typed has no
            // turn of main's, so it keeps the worker's prompter and stays with
            // the person (`tests/tla/subagent/TuiParentApproval.tla`
            // TypedStaysWithPerson).
            if (run.turn) |turn| {
                if (run.startedByParent()) ctx.permission_prompter = turn.permissionPrompter();
            }
            ctx.interactive = false;
            // Its questions go to its parent, never to the user
            // (`tests/tla/subagent/QuestionRoute.tla` NoChildAsksUser).
            ctx.questions_go_to_parent = true;
            ctx.provider = run.admission.provider;
            ctx.model = run.admission.model;
            if (comptime @hasDecl(App, "providerSet")) {
                const bundle = app.providerSet().select(run.admission.provider);
                ctx.provider_capabilities = bundle.capabilities;
                ctx.agent_stream_provider = bundle.agent_stream_or_unavailable();
                ctx.permission_reviewer_provider = bundle.permission_reviewer;
            }
            if (run.credential) |credential| {
                ctx.api_key = credential.token;
                ctx.gateway_team = credential.gatewayTeam();
                ctx.credential_source = credential.source;
                ctx.account_id = credential.accountId();
            }
            if (!ctx.provider_capabilities.fx_search) {
                ctx.web_search_backend = null;
                ctx.web_search_runtime_ready = false;
            }
        }

        /// A subagent turn's live tool authority: every tool call is decided
        /// against the child's admission, resolved fresh for each call.
        fn childLiveToolAuthority(agent: *AppAgent) runtime_deps.LiveToolAuthorityProvider {
            return .{ .context = agent, .resolve_fn = resolveChildLiveToolAction, .permission_mode_fn = childLivePermissionMode };
        }

        fn childLivePermissionMode(raw: *anyopaque, alloc: Allocator) anyerror!types.PermissionMode {
            const agent: *AppAgent = @ptrCast(@alignCast(raw));
            const run = childRun(agent) orelse return error.ChildNotAttached;
            const peer_tainted = childIsPeerTainted(agent, run);
            return subagent_execution.livePermissionModeWithTaint(run.authority_resolver, run.child_id, userPermissionMode(run, peer_tainted), peer_tainted, alloc);
        }

        /// The permission mode a turn on the child decides its tools with when
        /// no work of main's is in flight: a turn the user typed, or steering
        /// left over after main's run ended. Null while main's run is in
        /// flight, whose own work decides. When peer-tainted, falls back to
        /// `.ask` if the live parent mode is unavailable rather than keeping a
        /// looser clean-turn admission mode.
        fn userPermissionMode(run: *const agents.ChildRun, peer_tainted: bool) ?types.PermissionMode {
            if (run.inFlight()) return null;
            return if (peer_tainted) .ask else run.admission.permission_mode;
        }

        fn resolveChildLiveToolAction(
            raw: *anyopaque,
            alloc: Allocator,
            call: ToolCall,
            workspace_root: []const u8,
            target: []const u8,
            target_kind: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const agent: *AppAgent = @ptrCast(@alignCast(raw));
            const run = childRun(agent) orelse return error.ChildNotAttached;
            const peer_tainted = childIsPeerTainted(agent, run);
            return subagent_execution.resolveLiveToolActionWithTaint(
                run.authority_resolver,
                run.child_id,
                userPermissionMode(run, peer_tainted),
                peer_tainted,
                alloc,
                call,
                workspace_root,
                target,
                target_kind,
            );
        }

        pub fn toolContextForSubagent(
            app: *App,
            agent: *AppAgent,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
            admission: subagent_domain.AdmissionSnapshot,
        ) tool_runtime.Context {
            debug_trace.eventf("provider", "selection.snapshot", .{}, "v=1 source=admission locked=false owned=false reads=0", .{});
            return toolContextWithAuthority(
                app,
                agent,
                ignored_list_entries,
                max_list_entries,
                max_read_file_lines,
                max_read_file_line_len,
                max_command_output_bytes,
                gateway_retry_count,
                gateway_chat_url,
                .{
                    .mode = admission.permission_mode,
                    .grants = admission.grants,
                    .rules = admission.rules,
                },
                .{ .provider = admission.provider, .model = admission.model },
            );
        }

        fn toolContextWithAuthority(
            app: *App,
            agent: *AppAgent,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
            authority: ToolAuthorityView,
            selection: model_provider.ProviderSelection,
        ) tool_runtime.Context {
            const host_workspace = appHostWorkspaceInfo(app);
            const workspace = turnWorkspace(app);
            const agent_settings = agent.worker.effectiveAgentTurnSettings();
            const child_capability =
                if (comptime agents.hasAgentField(App, "session_persistence"))
                    app_session_runtime.Runtime(App).childCapability(agent)
                else
                    null;
            const selected_provider = selection.provider;
            const provider_bundle = if (comptime @hasDecl(App, "providerSet")) app.providerSet().select(selected_provider) else {};
            const provider_capabilities = if (comptime @hasDecl(App, "providerSet"))
                provider_bundle.capabilities
            else if (selected_provider == .gateway)
                provider_set.Bundle.Capabilities{ .fx_search = true, .vision_fallback = true }
            else
                provider_set.Bundle.Capabilities{};
            var ctx: tool_runtime.Context = .{
                .workspace_root = workspace.root,
                .sandbox_policy = if (comptime @hasField(App, "sandbox_policy")) app.sandbox_policy else null,
                .access_scope = workspace.access_scope,
                .ignored_list_entries = ignored_list_entries,
                .max_list_entries = max_list_entries,
                .max_read_file_lines = max_read_file_lines,
                .max_read_file_line_len = max_read_file_line_len,
                .max_command_output_bytes = max_command_output_bytes,
                .agent_settings = agent_settings,
                // The call's own sign-in comes from its lease
                // (`applyCredentialLease`): the app replaces and frees the one
                // it holds on its own thread (`src/core/app/app_agent_runtime.zig`
                // "a tool call keeps the sign-in a refresh replaces, and web
                // search follows the app's").
                .api_key = "",
                .agent_stream_provider = if (comptime @hasDecl(App, "providerSet")) provider_bundle.agent_stream_or_unavailable() else if (comptime @hasDecl(App, "agentStreamProvider")) app.agentStreamProvider(agent) else agent_stream_provider.unavailable_provider,
                .gateway_team = null,
                .credential_source = app.auth.credentialSource(),
                .account_id = null,
                .provider = selected_provider,
                .provider_capabilities = provider_capabilities,
                .oauth_transport = app.auth.oauthTransport(),
                .secret_store = if (comptime @hasDecl(@TypeOf(app.auth), "secretStore"))
                    app.auth.secretStore()
                else
                    host.unavailable_secret_store,
                .model = selection.model,
                .gateway_retry_count = gateway_retry_count,
                .gateway_chat_url = gateway_chat_url,
                .agent_step_limit = app.agent_step_limit,
                .tool_registry = if (comptime @hasDecl(App, "toolRegistry")) app.toolRegistry(agent) else .{},
                .subagent_host = if (comptime agents.hasAgentField(App, "session_persistence"))
                    app_session_runtime.Runtime(App).ownSubagentHost(agent)
                else
                    null,
                .subagent_caller_id = if (comptime agents.hasAgentField(App, "session_persistence"))
                    app_session_runtime.Runtime(App).activeSessionId(agent)
                else
                    null,
                .permission_mode = authority.mode,
                .permission_grants = authority.grants,
                .permission_rules = authority.rules,
                .worker = &agent.worker,
                .permission_prompter = tool_admission.workerPrompter(&agent.worker),
                .cancel_flag = &agent.worker.worker_cancel_requested,
                .session_child_capability = child_capability,
                .terminal_client = if (comptime @hasField(App, "terminal_client"))
                    &app.terminal_client
                else
                    null,
                .managed_executions = if (comptime agents.hasAgentField(App, "managed_executions"))
                    &agent.managed_executions
                else
                    null,
                .ephemeral_command_replay = if (comptime agents.hasAgentField(App, "managed_executions"))
                    agent.managed_executions.replayStore()
                else
                    null,
                .monitors = if (comptime monitor_supported and agents.hasAgentField(App, "monitors") and @hasDecl(App, "runsMonitors"))
                    (if (app.runsMonitors(agent)) &agent.monitors else null)
                else
                    null,
                .session_message = if (comptime tool_dispatch.session_message_supported)
                    (if (comptime app_intercom_runtime.supported and @hasField(App, "intercom") and @FieldType(App, "intercom") != void and @hasDecl(App, "offersSessionMessage"))
                        (if (childRun(agent) == null and app.offersSessionMessage(agent))
                            app_intercom_runtime.Runtime(App).sessionMessageHandle(app, agent)
                        else
                            null)
                    else
                        null)
                else {},
                .session = &agent.session,
                .session_allocator = app.alloc,
                .skills_dir = app.skills.dir,
                .context_limits = if (comptime @hasField(App, "context_limits")) app.context_limits else .{},
                .output_chunk_ctx = @ptrCast(agent),
                .on_output_chunk = app_callbacks.Bindings(App).onCommandOutputChunk,
                .workspace_executor = if (comptime @hasDecl(App, "workspaceExecutor")) app.workspaceExecutor() else null,
                .host_sandbox_default = if (host_workspace) |info| switch (info.permission) {
                    .allow_sandboxed => .allow_sandboxed,
                    .prompt => .prompt,
                } else .none,
                .permission_reviewer_provider = if (comptime @hasDecl(App, "providerSet")) provider_bundle.permission_reviewer else if (comptime @hasDecl(App, "permissionReviewerProvider")) app.permissionReviewerProvider(agent) else null,
                .tracker = &agent.change_tracker,
                .mcp_progress = .{ .context = @ptrCast(agent), .show_fn = app_callbacks.Bindings(App).onMcpProgress },
                .command_status = if (comptime experiment_build.included) .{ .context = @ptrCast(agent), .show_fn = app_callbacks.Bindings(App).onCommandStatus } else null,
                .tool_progress = .{ .context = @ptrCast(agent), .show_fn = app_callbacks.Bindings(App).onToolProgress },
                .nested_tool_lifecycle = .{
                    .context = @ptrCast(agent),
                    .push_fn = app_callbacks.Bindings(App).pushNestedToolLifecycle,
                    .save_bridge_call_fn = app_callbacks.Bindings(App).saveNestedBridgeCall,
                },
                .subagent_status_renderer = app_callbacks.Bindings(App).subagentStatusRenderer(agent),
                .lifecycle_scope = lifecycleContext(app, agent).scope,
                .trace_chat = traceChat(app, agent),
                .program_identity = if (childRun(agent)) |run| run.programIdentity() else null,
                .agent_trace = lifecycleContext(app, agent).agentTrace(),
                .user_turn_id = agent.worker.activeTurnId(),
            };
            if (comptime @hasField(App, "web_fetch_runtime")) {
                ctx.web_fetch_runtime = &app.web_fetch_runtime;
                ctx.web_fetch_artifact_store = agent.session.webFetchArtifactStore();
                ctx.web_fetch_artifact_error = agent.session.webFetchArtifactError();
                ctx.web_fetch_progress = .{ .context = @ptrCast(agent), .on_progress = app_callbacks.Bindings(App).onWebFetchProgress };
            }
            if (comptime @hasField(App, "web_search_runtime")) {
                if (provider_capabilities.fx_search and !(childRun(agent) != null or (if (comptime agents.hasAgentField(App, "role")) agent.role == .subagent else false))) {
                    ctx.web_search_backend = app.web_search_runtime.dispatchBackend();
                }
                ctx.web_search_runtime_ready = false;
                ctx.web_search_progress = .{ .context = @ptrCast(agent), .on_progress = app_callbacks.Bindings(App).onWebSearchProgress };
            }
            if (comptime runtime_profile.allows(App, .mcp)) app.wireMcp(&ctx);
            if (comptime runtime_profile.allows(App, .mcp) and
                @hasDecl(@TypeOf(agent.worker), "requestMcpElicitationAnswerBlocking") and
                @hasDecl(App, "urlOpener"))
            {
                ctx.mcp_input_responder = .{
                    .context = @ptrCast(agent),
                    .capabilities = .{ .form = true, .url = true },
                    .legacy_url_manual_completion = true,
                    .callback = respondToMcpInput,
                    .declined_notice = if (comptime @hasDecl(App, "addMcpHostNotice")) tellMcpDeclined else null,
                };
            }
            ctx.model_capability_resolver = app_callbacks.Bindings(App).modelCapabilityResolver(agent);
            ctx.model_override_resolver = app_callbacks.Bindings(App).modelOverrideResolver(agent);
            // An instance whose profile names its MCP servers uses only those.
            // A subagent's run replaces this with its own view below.
            if (instanceMcpProfile(agent)) |profile| {
                ctx.mcp_access = .{ .servers = .{ .context = @ptrCast(profile), .allows_fn = profileAllowsMcpServer } };
            }
            if (comptime agents.hasAgentField(App, "mcp_call")) ctx.mcp_call_agent = mcpCallAgent(agent);
            if (childRun(agent)) |run| applyChildToolContext(app, agent, &ctx, run);
            return ctx;
        }

        const ToolboxMcpMenu = struct {
            servers: []const []const u8 = &.{},
            tools: ?toolbox.MenuTools = null,
        };

        /// What the toolbox menu of `agent`'s turn lists: the MCP servers the
        /// agent may call, by name, and where a first menu reads their tools
        /// its rules let it see. All of it lives in `arena`. A subagent's come from its run's
        /// admission, its captured MCP view and its rules under its own mode,
        /// as its calls are decided (`RULES.md` S7); a headless subagent's
        /// menu names the same servers (`subagent_agent_adapter.viewServerNames`).
        fn toolboxMcpMenu(app: *App, agent: *AppAgent, arena: Allocator) !ToolboxMcpMenu {
            if (comptime !@hasDecl(App, "mcpServerNames")) return .{};
            var menu: ToolboxMcpMenu = .{};
            if (childRun(agent)) |run| {
                if (childIsPeerTainted(agent, run)) {
                    const snapshot = resolveChildAuthoritySnapshot(run, arena, true) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => null,
                    };
                    const mode: PermissionMode = if (snapshot) |value|
                        subagent_authority.capChildMode(value.permission_mode, taintedChildBaseMode(app, agent, run))
                    else
                        .ask;
                    menu.servers = if (snapshot) |*value|
                        try subagent_agent_adapter.viewServerNames(arena, if (value.mcp_view) |*view| view else null)
                    else
                        &.{};
                    if (comptime @hasDecl(App, "mcpMenuTools")) {
                        const rules = if (snapshot) |value| value.rules else run.admission.rules;
                        menu.tools = .{ .reader = .{ .context = app, .read_fn = readMenuTools }, .rules = permissions.mcpRules(mode, rules) };
                    }
                    return menu;
                }
            }
            const child_authority = childToolAuthority(app, agent, arena);
            menu.servers = if (childRun(agent)) |run|
                try subagent_agent_adapter.viewServerNames(arena, if (run.admission.mcp_view) |*view| view else null)
            else
                try allowedMcpServers(arena, try app.mcpServerNames(arena), instanceMcpProfile(agent));
            if (comptime @hasDecl(App, "mcpMenuTools")) {
                // A run's admission rules stay fixed while the run lasts, so
                // its menu reads them in place.
                const menu_rules = if (child_authority) |authority|
                    permissions.mcpRules(authority.mode, authority.rules)
                else
                    try app_permission_runtime.Runtime(App).mcpRulesCopy(app, agent, arena);
                menu.tools = .{ .reader = .{ .context = app, .read_fn = readMenuTools }, .rules = menu_rules };
            }
            return menu;
        }

        fn readMenuTools(raw: *anyopaque, arena: Allocator, servers: []const []const u8, rules: types.PermissionRuleSet) []const toolbox.ServerTools {
            const app: *App = @ptrCast(@alignCast(raw));
            return app.mcpMenuTools(arena, servers, rules);
        }

        /// The profile of an instance that names its MCP servers; null otherwise.
        fn instanceMcpProfile(agent: *const AppAgent) ?*const profiles.Profile {
            if (comptime !(agents.hasAgentField(App, "profile") and agents.hasAgentField(App, "role"))) return null;
            if (agent.role != .instance or !profiles.setsMcpServers(&agent.profile.profile)) return null;
            return &agent.profile.profile;
        }

        /// The servers in `names` that `profile` allows; all of them without one.
        fn allowedMcpServers(arena: Allocator, names: []const []const u8, profile: ?*const profiles.Profile) ![]const []const u8 {
            const value = profile orelse return names;
            var kept: std.ArrayList([]const u8) = .empty;
            for (names) |name| if (profiles.allowsMcpServer(value, name)) try kept.append(arena, name);
            return kept.items;
        }

        /// Whether the instance profile at `raw` allows MCP server `server`.
        /// The profile is fixed once the instance launches, so worker threads
        /// read it as it is.
        fn profileAllowsMcpServer(raw: *const anyopaque, server: []const u8) bool {
            const profile: *const profiles.Profile = @ptrCast(@alignCast(raw));
            return profiles.allowsMcpServer(profile, server);
        }

        /// A question fx declined, in the notice row the host's other warnings use.
        fn tellMcpDeclined(raw_ctx: *anyopaque, text: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            app_agents_runtime.appOf(App, agent).addMcpHostNotice(text);
        }

        fn respondToMcpInput(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            origin: tool_mcp_runtime.InputOrigin,
            required: tool_mcp_runtime.InputRequired,
        ) anyerror![]const u8 {
            return mcp_elicitation_interaction.respond(alloc, origin, required, .{
                .questioner = .{ .context = raw_ctx, .ask_fn = askMcpQuestion },
                .browser = .{ .context = raw_ctx, .open_fn = openMcpUrl },
                .compact_forms = true,
                .capabilities = .{ .form = true, .url = true },
            });
        }

        fn askMcpQuestion(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            entries: []const types.QuestionBatchEntry,
            deadline_ms: i64,
            lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
        ) anyerror!?[][]u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            var watch = DeadlineWatch{
                .agent = agent,
                .deadline_ms = deadline_ms,
                .lifecycle_cancel_flag = lifecycle_cancel_flag,
            };
            const watcher = try std.Thread.spawn(.{}, DeadlineWatch.run, .{&watch});
            defer {
                watch.done.store(true, .release);
                watcher.join();
            }

            const c_alloc = std.heap.c_allocator;
            const answers = try agent.worker.requestMcpElicitationAnswerBlocking(c_alloc, entries) orelse {
                if (watch.timed_out.load(.acquire)) return error.McpInputTimedOut;
                return null;
            };
            defer freeMcpAnswers(c_alloc, answers);
            const copy = try alloc.alloc([]u8, answers.len);
            errdefer alloc.free(copy);
            var copied: usize = 0;
            errdefer for (copy[0..copied]) |answer| alloc.free(answer);
            while (copied < answers.len) : (copied += 1) {
                copy[copied] = try alloc.dupe(u8, answers[copied]);
            }
            return copy;
        }

        fn openMcpUrl(
            raw_ctx: ?*anyopaque,
            alloc: Allocator,
            url: []const u8,
        ) anyerror!bool {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx.?));
            return app_agents_runtime.appOf(App, agent).urlOpener().open(alloc, url);
        }

        fn freeMcpAnswers(alloc: Allocator, answers: [][]u8) void {
            for (answers) |answer| alloc.free(answer);
            alloc.free(answers);
        }

        /// Watches one agent's cancel flag while its MCP question waits. It
        /// runs on its own thread, so it holds the agent it watches.
        const DeadlineWatch = struct {
            agent: *AppAgent,
            deadline_ms: i64,
            lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
            done: std.atomic.Value(bool) = .init(false),
            timed_out: std.atomic.Value(bool) = .init(false),

            fn run(self: *DeadlineWatch) void {
                while (!self.done.load(.acquire)) {
                    const cancelled = self.agent.worker.worker_cancel_requested.load(.acquire);
                    const lifecycle_cancelled = if (self.lifecycle_cancel_flag) |flag|
                        flag.load(.acquire)
                    else
                        false;
                    const timed_out = currentAwakeMillis() >= self.deadline_ms;
                    if (cancelled or lifecycle_cancelled or timed_out) {
                        if (timed_out and !cancelled and !lifecycle_cancelled) {
                            self.timed_out.store(true, .release);
                        }
                        if (self.agent.worker.cancelPendingQuestionBatch()) return;
                    }
                    io_mod.sleep(20 * std.time.ns_per_ms);
                }
            }
        };

        fn currentAwakeMillis() i64 {
            const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
            const milliseconds = @divFloor(now.raw.nanoseconds, std.time.ns_per_ms);
            return std.math.cast(i64, milliseconds) orelse if (milliseconds < 0)
                std.math.minInt(i64)
            else
                std.math.maxInt(i64);
        }

        pub fn resolveToolActionDisplayTarget(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !?[]const u8 {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            const ctx = try toolContext(app, agent, rules.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url);
            // A wait, or a status that names no agent, concerns every
            // subagent this agent runs, so its row names them as its host
            // lists them now: `waiting for reviewer, builder`.
            if (try tool_presentation.subagentRoster(call)) |roster| {
                const subagent_host = ctx.subagent_host orelse return null;
                return subagent_host.rosterNames(arena, roster == .working) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => blk: {
                        debug_trace.logf("subagent", "roster unavailable for row call_id={s} err={t}", .{ call.id, err });
                        break :blk null;
                    },
                };
            }
            if (comptime tool_dispatch.session_message_supported) {
                if (std.mem.eql(u8, call.name, "session_message")) {
                    if (ctx.session_message) |sm| {
                        const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch null;
                        if (args) |obj| {
                            if (tool_args.optionalStringArg(obj, "to")) |to| {
                                const info = sm.inspectTarget(to, ctx.permission_mode.label());
                                const shown = info.displayName();
                                if (shown.len > 0) return try arena.dupe(u8, shown);
                            }
                        }
                    }
                    return null;
                }
            }
            return tool_presentation.resolveTerminalDisplayTarget(
                arena,
                ctx.tool_registry,
                ctx.workspace_root,
                ctx.terminal_client,
                ctx.managed_executions,
                call,
            );
        }

        pub fn resolveCommandPlacement(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !?types.CommandPlacement {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            const ctx = try toolContext(app, agent, rules.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url);
            return tool_admission.runCommandPlacement(ctx.admissionInput(), arena, call);
        }

        pub fn releaseAgentTerminalLease(
            app: *App,
            agent: *AppAgent,
            session_id: []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !void {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            return tool_runtime.release_agent_terminal_lease(
                try toolContext(
                    app,
                    agent,
                    rules.allocator(),
                    ignored_list_entries,
                    max_list_entries,
                    max_read_file_lines,
                    max_read_file_line_len,
                    max_command_output_bytes,
                    gateway_retry_count,
                    gateway_chat_url,
                ),
                session_id,
            );
        }

        pub fn stopSteeringDetachedCommands(
            app: *App,
            agent: *AppAgent,
            turn_id: u64,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !void {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            return tool_runtime.stop_steering_detached_commands(
                try toolContext(
                    app,
                    agent,
                    rules.allocator(),
                    ignored_list_entries,
                    max_list_entries,
                    max_read_file_lines,
                    max_read_file_line_len,
                    max_command_output_bytes,
                    gateway_retry_count,
                    gateway_chat_url,
                ),
                turn_id,
            );
        }

        pub fn describeToolAction(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            display_target: ?[]const u8,
            state: ToolActionState,
            denied_label: ?[]const u8,
            advertised_dynamic_tool_names: []const []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) ![]const u8 {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            const ctx = tool_runtime.withAdvertisedDynamicToolNames(try toolContext(app, agent, rules.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), advertised_dynamic_tool_names);
            return formatToolAction(ctx, arena, call, display_target, state, denied_label);
        }

        pub fn requestToolPermissionSync(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            review_turn: permission_auto_classifier.ReviewTurnContext,
            permission_mode: PermissionMode,
            local_grants: []const PermissionGrant,
            live_authority: ?agent_runtime.LiveToolAuthority,
            revalidation: ?agent_runtime.LivePermissionRevalidation,
            advertised_dynamic_tool_names: []const []const u8,
            mcp_review_schema_json: ?[]const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !command_admission.PermissionOutcome {
            // The outcome holds nothing of the rules or approvals, so the copies end with the check.
            var copy = std.heap.ArenaAllocator.init(app.alloc);
            defer copy.deinit();
            var ctx = tool_runtime.withAdvertisedDynamicToolNames(try toolContext(app, agent, copy.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), advertised_dynamic_tool_names);
            applyCredentialLease(app, agent, &ctx, review_turn.credential, gateway_retry_count, gateway_chat_url);
            ctx.permission_review_turn = review_turn;
            ctx.mcp_review_schema_json = mcp_review_schema_json;
            const admission = ctx.admissionInputWithLiveAuthority(live_authority);
            const grants = mergeLiveGrants(app, agent, copy.allocator(), local_grants);
            return if (revalidation) |request| switch (request) {
                .action => |action| tool_admission.revalidateLiveActionPermissionOutcome(
                    admission,
                    arena,
                    call,
                    permission_mode,
                    grants,
                    action.authority,
                    action.human_approval,
                ),
            } else tool_admission.requestPermissionOutcome(
                admission,
                arena,
                call,
                permission_mode,
                grants,
            );
        }

        pub fn instructionReadAllowed(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            path: []const u8,
            permission_mode: PermissionMode,
            local_grants: []const PermissionGrant,
            live_authority: ?agent_runtime.LiveToolAuthority,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !bool {
            // The answer holds nothing of the rules or approvals, so the copies end with the check.
            var copy = std.heap.ArenaAllocator.init(app.alloc);
            defer copy.deinit();
            var ctx = try toolContext(app, agent, copy.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url);
            ctx.peer_tainted = ctx.peer_tainted or agentIsPeerTainted(agent);
            const admission = ctx.admissionInputWithLiveAuthority(live_authority);
            const grants = mergeLiveGrants(app, agent, copy.allocator(), local_grants);
            return tool_admission.instructionReadAllowed(admission, arena, path, permission_mode, grants);
        }

        /// Noninteractively rechecks whether `agent`'s current authority allows
        /// starting `call` as a monitor, without invoking an agent, review model,
        /// prompt, transient session grants, or bypassing PreToolUse hooks.
        ///
        /// A cached hook list cannot prove which hooks apply now. Only an
        /// ordinary tool call can refresh and run them off the UI thread.
        ///
        /// Memory: all slices returned inside `PermissionOutcome` live in the
        /// caller's `arena` (or borrow `call` / static literals) and never point
        /// into the internal `copy` arena used for rule and session-state
        /// snapshots.
        pub fn monitorStartReadmissionOutcome(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            expected_placement: ?tool_admission.ExpectedPlacement,
        ) !command_admission.PermissionOutcome {
            if (comptime !@hasField(App, "permission_engine")) return tool_admission.monitorReadmissionHold();
            if (childRun(agent) != null) return tool_admission.monitorReadmissionHold();
            if (comptime agents.hasAgentField(App, "role")) {
                if (agent.role != .instance) return tool_admission.monitorReadmissionHold();
            }
            if (comptime @hasDecl(App, "runsMonitors")) {
                if (!app.runsMonitors(agent)) return tool_admission.monitorReadmissionHold();
            }
            if (appHostWorkspaceInfo(app) != null) return tool_admission.monitorReadmissionHold();
            const workspace = turnWorkspace(app);

            // `copy` owns only policy snapshots (`rules` and `session_state`)
            // consumed as enum verdicts inside `requestPermissionOutcome`;
            // every allocated slice in `outcome` comes from the caller's `arena`.
            var copy = std.heap.ArenaAllocator.init(app.alloc);
            defer copy.deinit();

            const mode = app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent).mode;
            const rules = try app_permission_runtime.Runtime(App).rulesCopy(app, copy.allocator());
            var session_state: ?session_permission_state.State = null;
            defer if (session_state) |*state| state.deinit(copy.allocator());
            if (comptime @hasDecl(@TypeOf(agent.session), "snapshotPermissionState")) {
                session_state = agent.session.snapshotPermissionState(copy.allocator()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return tool_admission.monitorReadmissionHold(),
                };
            }

            const outcome = try tool_admission.monitorStartReadmissionOutcome(.{
                .workspace_root = workspace.root,
                .access_scope = workspace.access_scope,
                .permission_mode = mode,
                .permission_rules = rules,
                .session_permission_state = if (session_state) |*state| state else null,
                .tool_registry = if (comptime @hasDecl(App, "toolRegistry")) app.toolRegistry(agent) else .{},
                .worker = &agent.worker,
                .sandbox_policy = if (comptime @hasField(App, "sandbox_policy")) app.sandbox_policy else null,
                .host_sandbox_default = .none,
                .expected_placement = expected_placement,
            }, arena, call);

            if (!outcome.decision.isDenied() and outcome.tool_failure == null and monitorNeedsHookCheck(app)) {
                return tool_admission.monitorReadmissionHold();
            }
            return outcome;
        }

        pub fn monitorNeedsHookCheck(app: *App) bool {
            if (comptime @hasField(App, "lifecycle_view")) {
                if (app.lifecycle_view.hasPreToolUse()) return true;
            }
            if (comptime !host_target.is_wasm and @hasField(App, "user_hooks")) {
                // A missing native runtime means setup failed, not that hooks are off.
                const rt = userHooks(app) orelse return true;
                return rt.enabled or rt.wants(.pre_tool_use, "monitor", true);
            }
            return false;
        }

        pub fn requestPreparedFileMutationPermissionSync(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            prepared: *tool_admission.PreparedFileMutationCall,
            review_turn: permission_auto_classifier.ReviewTurnContext,
            permission_mode: PermissionMode,
            local_grants: []const PermissionGrant,
            live_authority: ?agent_runtime.LiveToolAuthority,
            advertised_dynamic_tool_names: []const []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !command_admission.PermissionOutcome {
            // The outcome holds nothing of the rules or approvals, so the copies end with the check.
            var copy = std.heap.ArenaAllocator.init(app.alloc);
            defer copy.deinit();
            var ctx = tool_runtime.withAdvertisedDynamicToolNames(
                try toolContext(
                    app,
                    agent,
                    copy.allocator(),
                    ignored_list_entries,
                    max_list_entries,
                    max_read_file_lines,
                    max_read_file_line_len,
                    max_command_output_bytes,
                    gateway_retry_count,
                    gateway_chat_url,
                ),
                advertised_dynamic_tool_names,
            );
            applyCredentialLease(app, agent, &ctx, review_turn.credential, gateway_retry_count, gateway_chat_url);
            ctx.permission_review_turn = review_turn;
            const admission = ctx.admissionInputWithLiveAuthority(live_authority);
            return tool_admission.requestPreparedFileMutationPermissionOutcome(
                admission,
                arena,
                call,
                prepared,
                permission_mode,
                mergeLiveGrants(app, agent, copy.allocator(), local_grants),
            );
        }

        pub fn validateToolCallTexts(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !agent_runtime.ToolCallValidationTexts {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            return tool_runtime.validateToolCallTexts(try toolContext(app, agent, rules.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), arena, call);
        }

        /// The current definition of a live MCP tool the model called without
        /// loading it this turn, or null when no permitted tool has that name.
        pub fn resolveUnselectedMcpTool(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            name: []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !?tool_mcp_runtime.SelectedTool {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            return tool_runtime.resolveUnselectedMcpTool(try toolContext(app, agent, rules.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), arena, name);
        }

        /// Whether the tool `name` the model was shown is still the one `known`
        /// describes, as the agent's own tool context sees MCP.
        pub fn snapshotMcpDefinition(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            name: []const u8,
            known: tool_mcp_runtime.Binding,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !tool_mcp_runtime.DefinitionSnapshot {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            return tool_runtime.snapshotMcpDefinition(try toolContext(app, agent, rules.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), arena, name, known);
        }

        pub fn checkToolAvailability(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !?[]const u8 {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            return tool_runtime.checkToolAvailability(try toolContext(app, agent, rules.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), arena, call);
        }

        pub fn mcpPermissionForCall(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            advertised_dynamic_tool_names: []const []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !?types.McpPermission {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            const ctx = tool_runtime.withAdvertisedDynamicToolNames(try toolContext(app, agent, rules.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), advertised_dynamic_tool_names);
            return tool_admission.mcpPermissionForCall(ctx.admissionInput(), arena, call);
        }

        pub fn permissionTargetForCall(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            advertised_dynamic_tool_names: []const []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) ![]const u8 {
            var rules = std.heap.ArenaAllocator.init(app.alloc);
            defer rules.deinit();
            const ctx = tool_runtime.withAdvertisedDynamicToolNames(try toolContext(app, agent, rules.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), advertised_dynamic_tool_names);
            return tool_admission.permissionTargetForCall(ctx.admissionInput(), arena, call);
        }

        pub fn executeToolCall(
            app: *App,
            agent: *AppAgent,
            request: agent_runtime.ToolExecutionRequest,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !agent_runtime.ToolExecutionResult {
            // The execution reads the rules and the approvals the call began
            // with, and the copies end with the call. A command's
            // `fx mcp call` never reads them: each request reads the agent's
            // own then (`serviceMcpCallBuilds`).
            var copy = std.heap.ArenaAllocator.init(app.alloc);
            defer copy.deinit();
            var ctx = try toolContext(app, agent, copy.allocator(), ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url);
            applyCredentialLease(app, agent, &ctx, request.credential, gateway_retry_count, gateway_chat_url);
            ctx.root_user_intent_context = request.root_user_intent_context;
            ctx.root_user_evidence_complete = request.root_user_evidence_complete;
            ctx.advertised_dynamic_tool_names = request.advertised_dynamic_tool_names;
            ctx.agent_settings = request.agent_settings;
            const result = try tool_runtime.executeToolCallAuthorized(ctx, requestForExecution(app, agent, copy.allocator(), request));
            // A server starts on its first call, so only now may its list,
            // and with it the names the session records for the tool, be
            // known: a later call of a tool that went away, and a resume,
            // read them from that record.
            _ = executionMcpToolName(app, agent, copy.allocator(), request.call);
            return result;
        }

        fn applyCredentialLease(
            app: *App,
            agent: *AppAgent,
            ctx: *tool_runtime.Context,
            credential: types.CredentialLease,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) void {
            // The turn owns this sign-in (`TurnSignIn`), so the call sends
            // bytes that outlive an adoption on the app's thread. A
            // host-managed credential keeps no local key.
            const credential_secret = credential.secret() orelse "";
            const credential_source = credential.credentialSource();
            ctx.api_key = credential_secret;
            ctx.credential_source = credential_source;
            ctx.account_id = credential.accountId();
            ctx.gateway_team = credential.tenant();
            if (comptime @hasField(App, "web_search_runtime") and agents.hasAgentField(App, "session")) {
                const child = childRun(agent) != null or (if (comptime agents.hasAgentField(App, "role")) agent.role == .subagent else false);
                if (ctx.provider_capabilities.fx_search and !child) {
                    app.web_search_runtime.configure(.{
                        .api_key = credential_secret,
                        .credential_source = credential_source,
                        .gateway_team = credential.tenant(),
                        .worker_model = ctx.model,
                        .gateway_retry_count = gateway_retry_count,
                        .gateway_chat_url = gateway_chat_url,
                    });
                    ctx.web_search_backend = app.web_search_runtime.dispatchBackend();
                } else if (child) ctx.web_search_backend = null;
                debug_trace.eventf("provider", "selection.lease_apply", .{}, "v=1 child={} web_search={} source={s}", .{ child, ctx.provider_capabilities.fx_search and !child, if (ctx.provider_capabilities.fx_search and !child) @as([]const u8, "snapshot") else "none" });
            }
        }

        /// What `agent` lends its commands' `fx mcp call` for their whole life:
        /// a check and a call built for each request on the app's thread, from
        /// the agent's state then (`serviceMcpCallBuilds`).
        fn mcpCallAgent(agent: *AppAgent) mcp_call_capability.AgentCapability {
            return .{ .context = @ptrCast(agent), .id = agent.mcp_call.agentId(), .open_fn = openMcpCall };
        }

        const ChildResolve = struct {
            resolver: *subagent_authority.Resolver,
            child_id: []const u8,
            user_mode: ?PermissionMode,
            turn_id: u64,
            tainted_base_mode: PermissionMode,
            peer_tainted: bool,
        };
        const BuiltCall = struct { bridge: tool_runtime.BridgeContext, child: ?ChildResolve = null };

        /// Runs on a bridge thread: waits for the app's thread to capture the
        /// request's inputs without blocking, resolves a subagent's live
        /// authority off the input loop while its turn is still running, then
        /// opens its check and call over it.
        fn openMcpCall(raw: *anyopaque, arena: Allocator, opening: mcp_call_capability.Opening) anyerror!mcp_call_capability.Capability {
            const agent: *AppAgent = @ptrCast(@alignCast(raw));
            var build: agents.McpCallBuild = .{ .arena = arena, .peer_tainted = opening.peer_tainted };
            try agent.mcp_call.request(&build);
            if (build.failure) |err| return err;
            const built: *const BuiltCall = @ptrCast(@alignCast(build.result.?));
            var bridge = built.bridge;
            const effective_tainted = opening.peer_tainted or bridge.ctx.peer_tainted or (if (built.child) |child| child.peer_tainted else false);
            if (effective_tainted) bridge.ctx.peer_tainted = true;
            if (built.child) |child| try resolveChildMcpCall(agent, arena, &bridge.ctx, child, opening.cancel);
            if (effective_tainted) {
                bridge.ctx.peer_tainted = true;
                bridge.ctx.permission_grants = &.{};
                bridge.ctx.session_grants = &.{};
                if (opening.peer_tainted and !build.agent_peer_tainted and bridge.ctx.lifecycle_scope.kind == .subagent) {
                    bridge.ctx.permission_mode = .ask;
                }
            }
            return tool_runtime.openBridgeRequest(arena, bridge, opening);
        }

        /// Runs on a bridge thread, off the input loop: checks cancellation and
        /// that `child.turn_id` still runs before and after resolving a
        /// subagent's live authority snapshot into `arena`.
        fn resolveChildMcpCall(agent: *AppAgent, arena: Allocator, ctx: *tool_runtime.Context, child: ChildResolve, cancel: ?*std.atomic.Value(bool)) !void {
            var peer_tainted = child.peer_tainted or ctx.peer_tainted or agent.worker.turnWasPeerTainted(child.turn_id);
            var snap: subagent_authority.Snapshot = undefined;
            while (true) {
                if ((cancel != null and cancel.?.load(.acquire)) or !agent.worker.turnRuns(child.turn_id)) return error.AgentEnded;
                snap = (if (child.user_mode) |m|
                    child.resolver.resolveForUser(arena, child.child_id, if (peer_tainted) .ask else m, peer_tainted)
                else
                    child.resolver.resolveWithTaint(arena, child.child_id, peer_tainted)) catch |err|
                    return if (err == error.ChildNotAttached) error.AgentEnded else err;
                if ((cancel != null and cancel.?.load(.acquire)) or !agent.worker.turnRuns(child.turn_id)) return error.AgentEnded;
                const now_tainted = peer_tainted or agent.worker.turnWasPeerTainted(child.turn_id);
                if (now_tainted == peer_tainted) break;
                peer_tainted = true;
            }
            ctx.permission_rules = snap.rules;
            if (peer_tainted) {
                ctx.peer_tainted = true;
                ctx.permission_mode = subagent_authority.capChildMode(snap.permission_mode, child.tainted_base_mode);
                ctx.permission_grants = &.{};
                ctx.session_grants = &.{};
                ctx.mcp_access = if (snap.mcp_view) |view| blk: {
                    const copy = try arena.create(mcp_access.View);
                    copy.* = view;
                    break :blk .{ .scoped = .{ .captured = copy } };
                } else .disabled;
            } else {
                ctx.permission_mode = snap.permission_mode;
                ctx.permission_grants = snap.grants;
                ctx.session_grants = snap.grants;
                if (snap.mcp_view == null) ctx.mcp_access = .disabled;
            }
            const state = try arena.create(session_permission_state.State);
            state.* = snap.permission_state;
            ctx.permission_state_override = state;
            ctx.advertised_dynamic_tool_names = snap.integrations;
        }

        /// On the app's thread, at each pass of its loop: builds the context of
        /// every `fx mcp call` request of `agent` that waits for one.
        pub fn serviceMcpCallBuilds(
            app: *App,
            agent: *AppAgent,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) void {
            var next = agent.mcp_call.take();
            while (next) |build| {
                // Read before `finish`: the waiting request owns `build`.
                next = build.next;
                const owned: anyerror!*BuiltCall = owned: {
                    // Defer subagent authority resolution to `resolveChildMcpCall` off the input loop (ownMcpCallContext replaces it).
                    var ctx = toolContextInner(app, agent, build.arena, ignored_list_entries, max_list_entries, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url, false) catch |err| break :owned err;
                    build.agent_peer_tainted = ctx.peer_tainted or agentIsPeerTainted(agent);
                    ctx.peer_tainted = build.agent_peer_tainted or build.peer_tainted;
                    break :owned ownMcpCallContext(app, agent, build.arena, ctx);
                };
                if (owned) |built| {
                    build.result = built;
                } else |err| {
                    debug_trace.logf("mcp-call", "agent context not built err={t}; the call is denied", .{err});
                    build.failure = err;
                }
                agent.mcp_call.finish(build);
            }
        }

        /// Captures `base` into `arena` on the input loop without blocking on
        /// subagent authority resolution: copies the model, settings, sign-in,
        /// and any values the app or run can change or free. For a subagent,
        /// requires an active run or user turn with a live, non-compaction
        /// worker turn (reading `activeTurnId` before `contextCompactionStatus`;
        /// `resolveChildMcpCall` re-checks `turnRuns` so a compaction finishing
        /// between the reads cannot pass), seeds fail-closed defaults, clones
        /// the admitted MCP view, and never retains `*ChildRun`.
        fn ownMcpCallContext(app: *App, agent: *AppAgent, arena: Allocator, base: tool_runtime.Context) !*BuiltCall {
            var ctx = base;
            const run = childRun(agent);
            const peer_tainted = ctx.peer_tainted or agentIsPeerTainted(agent);
            ctx.peer_tainted = peer_tainted;
            var child: ?ChildResolve = null;
            if (run != null or if (comptime agents.hasAgentField(App, "role")) agent.role == .subagent else false) {
                const active_run = run orelse return error.AgentEnded;
                const turn_id = agent.worker.activeTurnId();
                if (active_run.ended_as != null or turn_id == 0 or agent.worker.contextCompactionStatus() == .running) return error.AgentEnded;
                if (!active_run.inFlight() and active_run.turn_work_id.len == 0) return error.AgentEnded;
                const user_mode = userPermissionMode(active_run, peer_tainted);
                ctx.permission_mode = .ask;
                ctx.permission_rules = .{};
                ctx.permission_grants = &.{};
                ctx.session_grants = &.{};
                ctx.permission_state_override = null;
                ctx.advertised_dynamic_tool_names = &.{};
                ctx.mcp_access = if (!peer_tainted) if (active_run.admission.mcp_view) |*view| blk: {
                    const copy = try arena.create(@TypeOf(view.*));
                    copy.* = try view.clone(arena);
                    break :blk .{ .scoped = .{ .captured = copy } };
                } else .disabled else .disabled;
                child = .{
                    .resolver = active_run.authority_resolver,
                    .child_id = try arena.dupe(u8, active_run.child_id),
                    .user_mode = user_mode,
                    .turn_id = turn_id,
                    .tainted_base_mode = taintedChildBaseMode(app, agent, active_run),
                    .peer_tainted = peer_tainted,
                };
            } else {
                ctx.permission_rules = try types.dupePermissionRuleSet(arena, ctx.permission_rules);
                ctx.permission_grants = if (peer_tainted) &.{} else try types.dupePermissionGrantSlice(arena, ctx.permission_grants);
                // The instance's approvals now, so an approval given for one
                // request reaches its command's next one (`retainMcpCallGrant`).
                ctx.session_grants = if (peer_tainted) &.{} else try types.dupePermissionGrantSlice(arena, try app_permission_runtime.Runtime(App).copyGrantsAfter(app, agent, arena, ctx.session_grants));
            }
            ctx.model = try arena.dupe(u8, ctx.model);
            ctx.agent_settings = try ctx.agent_settings.clone(arena);
            ctx.cancel_flag = null;
            ctx.observer = null;
            ctx.permission_prompter = mcpCallPrompter(agent);
            // A subagent with a credential of its own provider uses it; any
            // other uses main's, as its turns do (`main.zig` queued prompt).
            if (if (run) |active_run| active_run.credential else null) |credential| {
                ctx.api_key = try arena.dupe(u8, credential.token);
                ctx.gateway_team = if (credential.gatewayTeam()) |team| try arena.dupe(u8, team) else null;
                ctx.credential_source = credential.source;
                ctx.account_id = if (credential.accountId()) |id| try arena.dupe(u8, id) else null;
            } else if (comptime @hasField(App, "auth") and @hasDecl(@TypeOf(app.auth), "queuedPromptCredential")) {
                if (app.auth.queuedPromptCredential()) |credential| {
                    ctx.api_key = if (credential.api_key) |key| try arena.dupe(u8, key) else "";
                    ctx.gateway_team = if (credential.gateway_team) |team| try arena.dupe(u8, team) else null;
                    ctx.credential_source = credential.source;
                    ctx.account_id = if (app.auth.accountId()) |id| try arena.dupe(u8, id) else null;
                }
            }
            const built = try arena.create(BuiltCall);
            built.* = .{ .bridge = .{ .ctx = ctx }, .child = child };
            return built;
        }

        /// The prompter of a command's `fx mcp call` of `agent` in the
        /// terminal app: the person is asked on the agent's own screen at
        /// once, and a subagent's prompt shows on its instance's screen too,
        /// even in a run its parent started. A subagent opens requests only
        /// while its run or turn is active. "Allow for this session" is kept
        /// as the agent's direct call keeps it. The agent outlives the
        /// request: its end waits for the request (`mcp_call_bridge.agentEnded`,
        /// `managed_executions.shutdown`).
        fn mcpCallPrompter(agent: *AppAgent) permission_prompter.Prompter {
            return .{
                .context = @ptrCast(agent),
                .request_fn = requestMcpCallPermission,
                .retain_grant_fn = retainMcpCallGrant,
                .person_answers = true,
            };
        }

        fn requestMcpCallPermission(
            raw: *anyopaque,
            alloc: Allocator,
            request: permission_request.PermissionRequest,
            _: ToolCall,
            review: ?*const diff.FileReview,
            _: ?[]const PermissionGrant,
        ) anyerror!permission_request.OwnedPermissionResponse {
            const agent: *AppAgent = @ptrCast(@alignCast(raw));
            return agent.worker.requestPermissionAnyTime(alloc, request, review);
        }

        /// On the request's bridge thread: records the approval on the
        /// agent's instance at once, as a direct call's always approval is
        /// (`app_worker_runtime` propagateGrant), so the command's next
        /// request and every agent of the instance read it.
        fn retainMcpCallGrant(raw: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(raw));
            try app_worker_runtime.Runtime(App).propagateGrant(app_agents_runtime.appOf(App, agent), agent, tool_name, target_path, shell_epoch);
        }

        pub fn appendStaticContextMessage(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            messages: *std.ArrayList(ChatMessage),
        ) !void {
            try app.contextRegistry().appendDefaultStatic(.{
                .project_context = modelVisibleProjectContext(app, agent),
            }, arena, messages);
            // The toolbox menu lists the MCP servers (config.toolbox_mcp_servers),
            // so there is no MCP block here, and no per-request status that
            // would change what earlier requests sent.
        }

        pub fn appendTransientRuntimeContextMessage(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            model: []const u8,
            messages: *std.ArrayList(ChatMessage),
        ) !void {
            const permission_snapshot = app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent);
            const host_workspace = appHostWorkspaceInfo(app);
            const workspace = turnWorkspace(app);
            // The agent's own subagents, as its turn started with them.
            const subagents: ?[]const u8 = if (comptime agents.hasAgentField(App, "session_persistence"))
                if (app_session_runtime.Runtime(App).ownSubagentHost(agent)) |team_host| try team_host.teamNote(arena, agent.worker.activeTurnId()) else null
            else
                null;
            // The turn's own provider, effort, and speed, copied from its queued
            // prompt when the turn started, so the turn context names what its
            // requests use. Null between turns.
            const turn_selection = agent.worker.activeTurnSelection();
            // The level those requests run at for the turn's effort, read as
            // the request reads the model's levels (`model_capabilities.effectiveEffort`).
            var runs_at: types.ReasoningEffort = .auto;
            if (turn_selection) |selection| {
                runs_at = model_capabilities.effectiveEffort(app_callbacks.Bindings(App).agentAvailableModelCapabilities(@ptrCast(agent), model), selection.effort);
            }
            try app.contextRegistry().appendDefaultTransient(.{
                .workspace_root = workspace.root,
                .host_workspace = if (host_workspace) |info| .{
                    .root = info.root(),
                    .cwd = info.cwd(),
                    .home = info.home(),
                } else null,
                .access_scope = workspace.access_scope,
                .interactive = true,
                .permission_mode = permission_snapshot.mode,
                .model = model,
                .subagents = subagents,
                .turn_selection = if (turn_selection) |*selection| .{
                    .provider = selection.provider.label(),
                    .effort = runs_at.label(),
                    .fast_mode = selection.fast_mode,
                    .ultrafast_mode = selection.ultrafast_mode,
                } else null,
            }, arena, messages);
        }

        /// Gathers the instructions' project context for the next turn. It
        /// names no target: rules for a folder a turn reaches arrive as notes
        /// in the conversation, never here, so the instructions do not change
        /// from turn to turn.
        pub fn refreshProjectContext(app: *App, agent: *AppAgent) context_contract.ProviderError!void {
            agent.context_snapshot.deinit(app.alloc);
            if (!app.context_enabled) return;

            const workspace = turnWorkspace(app);
            var instructions = instructionFilterState(app, agent);
            var rules_arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer rules_arena_state.deinit();
            const read_rules: permissions.InstructionReadRules = .{
                .mode = if (comptime @hasField(App, "permission_engine")) app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent).mode else .auto,
                .rules = if (comptime @hasField(App, "permission_engine")) try app_permission_runtime.Runtime(App).rulesCopy(app, rules_arena_state.allocator()) else .{},
                .workspace_root = workspace.root,
            };
            agent.context_snapshot = app.contextRegistry().gatherDefaultSnapshot(app.alloc, .{
                .workspace_root = workspace.root,
                .access_scope = workspace.access_scope,
                .instruction_filter = instructions.filter(),
                .read_policy = read_rules.policy(),
                .context_limits = if (comptime @hasField(App, "context_limits")) app.context_limits else .{},
            }) catch |err| {
                debug_trace.logf("context", "gather failed err={t}", .{err});
                return err;
            };
            if (comptime @hasDecl(App, "writeDomainNotice")) {
                for (agent.context_snapshot.notices) |notice| {
                    const should_emit = if (comptime @hasDecl(@TypeOf(agent.session), "claimContextNotice"))
                        try agent.session.claimContextNotice(app.alloc, notice)
                    else
                        true;
                    if (should_emit) {
                        const body = try types.renderContextNoticeBody(app.alloc, notice);
                        defer app.alloc.free(body);
                        app.writeDomainNotice(.{
                            .topic = "context",
                            .tone = .warning,
                            .body = body,
                            .visibility = .full_only,
                        }, true) catch return error.WriteFailed;
                    }
                }
            }
        }

        /// Gathers the project context only when the agent has none yet,
        /// as for a subagent's report that starts the first turn after a
        /// relaunch or a resume. In a running session the turn keeps the
        /// instructions of the last user turn, so a report never changes
        /// the prompt before earlier signed thinking blocks.
        fn ensureProjectContext(app: *App, agent: *AppAgent) context_contract.ProviderError!void {
            if (agent.context_snapshot.contribution != null) return;
            try refreshProjectContext(app, agent);
        }

        /// `ensureProjectContext` for a turn fx starts for an agent's mail,
        /// such as a subagent's report. A failed read does not hold the
        /// mail back: the turn goes out without the instructions, and a
        /// notice names the error and what the person can do.
        pub fn ensureProjectContextForMail(app: *App, agent: *AppAgent) void {
            ensureProjectContext(app, agent) catch |err| {
                debug_trace.logf("context", "message turn has no project instructions err={t}", .{err});
                if (comptime !@hasDecl(App, "writeDomainNotice")) return;
                var buffer: [256]u8 = undefined;
                const body = std.mem.print(&buffer, "fx could not read the project instructions ({s}); this turn goes out without them. Check the workspace instruction files, then send a message to go on.", .{@errorName(err)}) catch "fx could not read the project instructions; this turn goes out without them. Check the workspace instruction files, then send a message to go on.";
                app.writeDomainNotice(.{ .topic = "context", .tone = .neutral, .body = body }, true) catch |write_err|
                    debug_trace.logf("context", "event=missing_instructions_notice_failed err={t}", .{write_err});
            };
        }

        pub fn processQueuedPrompt(
            app: *App,
            agent: *AppAgent,
            queued_job: worker_runtime.QueuedPrompt,
            gateway_retry_count: usize,
            failure_provenance: ?*?compaction_activity.ErrorProvenance,
        ) !void {
            if (failure_provenance) |out| out.* = null;
            var job = queued_job;
            var snapshot_ownership = worker_runtime.ActivePromptSnapshotOwnership.init(job.images);
            agent.worker.beginActivePromptSnapshots(&snapshot_ownership);
            defer agent.worker.endActivePromptSnapshots(&snapshot_ownership);
            agent.worker.active_context_snapshot = &job.context_snapshot;
            defer agent.worker.active_context_snapshot = null;
            agent.worker.setActiveAgentTurnSettings(job.agent_settings);
            defer agent.worker.clearActiveAgentTurnSettings();
            agent.worker.setActiveTurnSelection(worker_runtime.ActiveTurnSelection.init(job.provider, job.agent_settings));
            defer agent.worker.clearActiveTurnSelection();
            var preflight_context_notices: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
            defer preflight_context_notices.deinit();
            for (job.context_snapshot.notices) |notice| {
                try appendClaimedContextNotice(agent, &preflight_context_notices.writer, notice);
            }

            var skill_catalog = app.skills.acquireCatalog();
            defer skill_catalog.deinit();
            const explicit_bindings = try std.heap.c_allocator.alloc(skill_invocation.ExplicitBinding, job.skill_bindings.len);
            defer std.heap.c_allocator.free(explicit_bindings);
            for (job.skill_bindings, 0..) |binding, index| {
                explicit_bindings[index] = .{ .name = binding.name, .path = binding.path };
            }
            if (preflight_context_notices.written().len > 0) {
                try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                    .topic = "context",
                    .tone = .warning,
                    .body = preflight_context_notices.written(),
                    .visibility = .full_only,
                });
            }
            var tool_projection = try turnToolProjection(app, agent, std.heap.c_allocator, job.permission_mode);
            defer tool_projection.deinit(std.heap.c_allocator);
            const session_child_capability =
                if (comptime agents.hasAgentField(App, "session_persistence"))
                    app_session_runtime.Runtime(App).childCapability(agent)
                else
                    null;

            var deps = app_callbacks.Bindings(App).agentRuntimeDeps(app, agent);
            if (comptime @hasDecl(App, "providerSet")) deps.agent_stream_provider = app.providerSet().select(job.provider).agent_stream_or_unavailable();
            deps.cache_warmer = cacheWarmerFor(app, agent);
            deps.cache_warmer_epoch = job.warming_epoch;
            deps.compaction_failure = failure_provenance;
            watchPersonCancel(agent, &deps, job.turn_id);
            // Hiding a tool does not stop a call to it: a subagent's calls are
            // decided against its admission, so `subagent` and any tool or
            // integration outside it are refused.
            if (childRun(agent)) |run| {
                deps.live_tool_authority = childLiveToolAuthority(agent);
                if (job.peer_tainted or job.author == .peer or agent.worker.turnWasPeerTainted(job.turn_id)) {
                    run.markPeerTainted();
                    _ = run.authority_resolver.markRunningPeerTainted(run.child_id, null);
                }
            }
            const semantic_presentation = app_callbacks.Bindings(App).semanticPresentationSink(agent);
            var config = buildQueuedPromptConfig(
                app,
                agent,
                job,
                .{ .skills = skill_catalog.items, .diagnostics = skill_catalog.diagnostics },
                explicit_bindings,
                gateway_retry_count,
                &tool_projection,
                session_child_capability,
            );
            var toolbox_arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer toolbox_arena_state.deinit();
            const menu = try toolboxMcpMenu(app, agent, toolbox_arena_state.allocator());
            config.toolbox_mcp_servers = menu.servers;
            config.toolbox_mcp_tools = menu.tools;
            if (comptime @hasField(App, "toolbox_behind")) config.toolbox_behind = tool_projection.toolbox_builtins;
            // A subagent is shown only the built-in tools its run was admitted
            // with, the ones its live authority lets it call.
            var child_tools = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer child_tools.deinit();
            if (childRun(agent)) |run| {
                const shown: subagent_agent_adapter.Shown = .{ .admitted = .{
                    .tools = run.admission.tool_names,
                    .starts_subagents = app_session_runtime.Runtime(App).ownSubagentHost(agent) != null,
                } };
                config.advertised_tool_names = try subagent_agent_adapter.childToolNames(
                    child_tools.allocator(),
                    config.advertised_tool_names,
                    deps.tool_registry,
                    shown,
                );
                config.advertised_functions = try subagent_agent_adapter.childFunctions(
                    child_tools.allocator(),
                    config.advertised_functions,
                    deps.tool_registry,
                    shown,
                );
                // Its toolbox lists, finds, and opens only the tools behind it
                // that the run was admitted with.
                if (comptime @hasField(App, "toolbox_behind")) config.toolbox_behind = try subagent_agent_adapter.childToolNames(
                    child_tools.allocator(),
                    config.toolbox_behind,
                    deps.tool_registry,
                    shown,
                );
                // The vision fallback is offered as a tool, so a run not
                // admitted with `vision` is not offered it.
                if (!admittedTool(run, "vision")) config.provider_capabilities.vision_fallback = false;
            }
            const process_result = agent_runtime.processAgentPrompt(&agent.session.agent, &deps, semantic_presentation, lifecycleContext(app, agent), config, job);
            try process_result;
        }

        /// `agent`'s session's cache warmer, when the profile keeps it on.
        /// Unit tests share the real provider bundles and never ping.
        fn cacheWarmerFor(app: *App, agent: *AppAgent) ?*@import("../agent/runtime/cache_warmer.zig").Warmer {
            if (comptime @import("builtin").is_test or !@hasField(App, "cache_warming")) return null;
            if (!app.cache_warming.load(.acquire)) return null;
            return agent.session.cacheWarmer();
        }

        /// Gives the turn's session the worker's record of cancels, so the
        /// session writes a cancel's durable mark into the log turn of the
        /// turn it names and reports there each turn that can never resume,
        /// and tells the session that the writes from now on are turn
        /// `turn_id`'s. The turn's request reads that turn's own cancel, so a
        /// close saves no clean record for it (D108). Main's agent and each
        /// subagent's have a worker and a session of their own, so a child's
        /// mark goes in the child's own log
        /// (`tests/tla/turn_cancel/TurnCancel.tla` SyncedMarkNamesItsTurn).
        fn watchPersonCancel(agent: *AppAgent, deps: *runtime_deps.AgentRuntimeDeps, turn_id: u64) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.worker), "turn_marks")) return;
            const v2 = agent.session_persistence.v2 orelse return;
            v2.watchTurns(&agent.worker.turn_marks);
            v2.turnBegins(turn_id);
            deps.turn_cancel = .{ .marks = &agent.worker.turn_marks, .turn = turn_id };
        }

        pub fn processContextCompaction(
            app: *App,
            agent: *AppAgent,
            job: worker_runtime.ContextCompactionTask,
            gateway_retry_count: usize,
            failure_provenance: ?*?compaction_activity.ErrorProvenance,
        ) anyerror!void {
            if (failure_provenance) |out| out.* = null;
            const operation_id = job.operation_id orelse agent.worker.beginCompactionActivity(.manual, job.turn_id);
            agent.worker.runCompactionActivity(operation_id, .preparation);
            // Covers early cancellation before compaction starts; acknowledged settlement wins.
            defer if (agent.worker.isCancelRequested()) {
                agent.worker.settleCompactionActivity(operation_id, .{ .outcome = .cancelled });
            };
            compactWithActivity(app, agent, job, gateway_retry_count, operation_id) catch |err| {
                agent.worker.settleCompactionActivity(operation_id, compaction_activity.failure(err, .preparation, agent.worker.isCancelRequested()));
                if (failure_provenance) |out| out.* = .{ .operation_id = operation_id, .turn_id = job.turn_id, .err = err };
                return err;
            };
        }

        /// A compaction that runs at once shows its note once the compactor
        /// has found turns to compact, before any request: one that finds
        /// none drops nothing, so it shows none.
        const ManualCompactionNote = struct {
            arena: std.mem.Allocator,
            deps: *const runtime_deps.AgentRuntimeDeps,
            model: []const u8,

            fn show(context: *anyopaque) anyerror!void {
                const self: *const ManualCompactionNote = @ptrCast(@alignCast(context));
                showManualCompactionNote(self.arena, self.deps, self.model);
            }
        };

        /// Records each completed manual `/compact` request in the session's
        /// usage ledger, attributed to the provider and billing mode that ran it.
        const ManualCompactionUsage = struct {
            deps: *const runtime_deps.AgentRuntimeDeps,
            provider: model_provider.ProviderId,
            credential_source: ?types.CredentialSource,

            fn sink(self: *ManualCompactionUsage) agent_runtime.UsageSink {
                return .{
                    .context = self,
                    .record_fn = record,
                    .record_stopped_fn = if (comptime experiment_build.included) record else null,
                };
            }

            fn record(context: *anyopaque, receipt: *const session_usage.Receipt) void {
                const self: *ManualCompactionUsage = @ptrCast(@alignCast(context));
                const write = self.deps.record_usage orelse return;
                write(self.deps.ctx, receipt.reply(self.provider.label(), types.billingOf(self.credential_source))) catch |err| {
                    debug_trace.logf("session", "event=manual_compact_usage_record_failed surface=tui err={t}", .{err});
                };
            }
        };

        /// Shows before the compaction sends anything, so the Esc it names
        /// still cancels it with nothing lost. The note is display only.
        fn showManualCompactionNote(arena: std.mem.Allocator, deps: *const runtime_deps.AgentRuntimeDeps, model: []const u8) void {
            const note = agent_runtime.manualCompactionNote(arena, deps.agent_stream_provider, model, .escape_key) catch |err| {
                debug_trace.logf("context_compaction", "manual compaction note not built: {t}", .{err});
                return;
            } orelse return;
            deps.pushContextInformation(note) catch |err| {
                debug_trace.logf("context_compaction", "manual compaction note not shown: bytes={d} err={t}", .{ note.len, err });
            };
        }

        /// Asks `compaction_note.local_compaction_question`. True only for
        /// its Yes: No, or a dismissed question, leaves the conversation as
        /// it was.
        fn askLocalCompaction(agent: *AppAgent) !bool {
            const options = [_]types.QuestionOption{
                .{ .label = agent_runtime.local_compaction_yes },
                .{ .label = agent_runtime.local_compaction_no },
            };
            const entry: types.QuestionBatchEntry = .{ .question = agent_runtime.local_compaction_question, .options = &options };
            const answers = try agent.worker.requestCompactionAnswerBlocking(std.heap.c_allocator, &.{entry}) orelse return false;
            defer {
                for (answers) |label| std.heap.c_allocator.free(label);
                std.heap.c_allocator.free(answers);
            }
            return answers.len > 0 and std.mem.eql(u8, answers[0], agent_runtime.local_compaction_yes);
        }

        fn compactWithActivity(
            app: *App,
            agent: *AppAgent,
            job: worker_runtime.ContextCompactionTask,
            gateway_retry_count: usize,
            operation_id: compaction_activity.OperationId,
        ) anyerror!void {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            var deps = app_callbacks.Bindings(App).agentRuntimeDeps(app, agent);
            // The compaction stops the warmer before its summary request.
            deps.cache_warmer = cacheWarmerFor(app, agent);
            const provider_capabilities: provider_set.Bundle.Capabilities = if (comptime @hasDecl(App, "providerSet")) blk: {
                const bundle = app.providerSet().select(job.provider);
                deps.agent_stream_provider = bundle.agent_stream_or_unavailable();
                break :blk bundle.capabilities;
            } else .{};
            // A model whose provider writes the compaction block compacts by
            // itself as requests go. A typed /compact there writes fx's own
            // summary instead, so fx asks first, and the question replaces
            // the note about saved thinking.
            const asked = deps.agent_stream_provider.providerCompaction(job.model) != null;
            const capabilities = agent_runtime.manualCompactionCapabilities(&deps, arena, job.model);
            const settings = agent.worker.effectiveAgentTurnSettings();
            var provider_options = model_capabilities.resolveProviderOptionsForCapabilities(capabilities, settings.effort, settings.fast_mode);
            provider_options.prompt_caching = provider_capabilities.gateway_prompt_caching;
            // The summary carries the whole conversation, so it is routed as
            // the agent's own requests are.
            provider_options = model_capabilities.GatewayRouting.on(job.provider, settings.provider_order, settings.provider_strict).apply(provider_options, .agent);
            var manual_usage: ManualCompactionUsage = .{
                .deps = &deps,
                .provider = job.provider,
                .credential_source = job.credential_source,
            };
            var summary_model: agent_runtime.CompactorCaller = .{
                .stream_provider = deps.agent_stream_provider,
                .cooperative_transport_pulse = deps.cooperative_transport_pulse,
                .provider = job.provider,
                .model = job.model,
                .api_key = job.api_key,
                .credential_source = job.credential_source,
                .account_id = job.account_id,
                .gateway_team = job.gateway_team,
                .session_id = app_session_runtime.Runtime(App).activeSessionId(agent),
                .agent_trace = lifecycleContext(app, agent).agentTrace(),
                .retry_count = gateway_retry_count,
                .provider_options = provider_options,
                .max_output_tokens = model_capabilities.requestOutputTokens(capabilities),
                .capabilities_context = deps.ctx,
                .capabilities_fn = deps.available_model_capabilities,
                .usage_sink = manual_usage.sink(),
                // A sign-in another fx process renewed since `/compact`
                // started gets one more send, as an agent turn does.
                .renewal_deps = &deps,
            };
            defer summary_model.deinit();
            // A hosted child's hooks report its own live mode, as its turns' do.
            if (childRun(agent) != null) deps.live_tool_authority = childLiveToolAuthority(agent);
            const root_mode = app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent).mode;
            var user_hooks = runtime_user_hooks.TurnHooks.init(lifecycleContext(app, agent), &deps, job.turn_id, &agent.worker.worker_cancel_requested, root_mode);
            // The manual compaction runs outside a turn, so it reads the hook files itself (no turn's refresh ran yet).
            if (comptime experiment_build.included and !host_target.is_wasm) {
                if (user_hooks.runtime) |rt| rt.refresh();
            }
            // Raw turns fx's own summary kept with reasoning this route binds
            // go into a new summary with every other turn, however small, as
            // the next turn would compact them.
            const refold = try agent_runtime.keptReasoningToRefold(arena, deps.agent_stream_provider, job.history);
            // Restores the conversation's calibration, which tells the size
            // of the last request its model took.
            const size = try agent_runtime.manualCompactionSize(arena, &agent.session.agent, job.history, capabilities, settings.auto_compact_percent, job.provider, job.model);
            if (asked) {
                // A /compact with nothing to compact says so, and asks nothing.
                if (!try agent_runtime.compactionFindsTurns(arena, job.history, size, .{ .provider = job.provider, .model = job.model }, refold != null, .{ .turn_id = job.turn_id, .chat = traceChat(app, agent) })) {
                    agent.worker.settleCompactionActivity(operation_id, .{ .outcome = .no_op });
                    return;
                }
                if (!try askLocalCompaction(agent)) {
                    if (agent.worker.isCancelRequested()) return;
                    agent.worker.settleCompactionActivity(operation_id, .{ .outcome = .no_op, .declined = true });
                    return;
                }
                if (agent.worker.isCancelRequested()) return;
            }
            const pre_compact = user_hooks.preCompact(arena, "manual");
            // A cancel stops the PreCompact hooks early, so their answer is not a check, and the compaction does not start.
            // This matches the quiet return on a cancelled compaction below.
            if (agent.worker.worker_cancel_requested.load(.seq_cst)) return;
            if (pre_compact.blocked_notice) |notice| {
                deps.pushHookNotice(.warning, notice) catch |err| {
                    debug_trace.logf("hooks", "compaction block notice dropped: {t}", .{err});
                };
                // The hook's notice above already says why, so the activity shows no row of its own
                // instead of "No context to compact.", which is false when the history has turns to compact.
                agent.worker.settleCompactionActivity(operation_id, .{ .outcome = .no_op, .stopped_by_hook = true });
                return;
            }
            var note: ManualCompactionNote = .{ .arena = arena, .deps = &deps, .model = job.model };
            summary_model.last_taken_bytes = agent.session.agent.lastTakenRequestBytes(job.provider.label(), job.model);
            // The summary works in the allocator under the arena, which
            // frees as the summary goes (`compactor.compact`).
            const result = agent_runtime.compactContext(arena, std.heap.c_allocator, &deps, .{
                .operation_id = operation_id,
                .activity_origin = .manual,
                .before_summary = if (asked) null else .{ .context = &note, .run_fn = ManualCompactionNote.show },
                .instructions = pre_compact.instructions,
                .compactor = .{
                    .history = job.history,
                    .append_messages = agent_runtime.appendCompactionHistoryMessages,
                    .size = size,
                    .caller = summary_model.caller(),
                    .records = if (app_session_runtime.Runtime(App).childCapability(agent)) |capability| result_store.compactorStore(capability) else null,
                    .cancel_flag = &agent.worker.worker_cancel_requested,
                    .trace_ctx = .{ .turn_id = job.turn_id, .chat = traceChat(app, agent) },
                    .toolbox_menu = try agent.session.agent.compactionToolboxMenu(app.alloc, arena, job.history),
                    .toolbox_name = toolbox.call_name,
                    .toolbox_opened = toolbox.resultKind,
                    .fold_every_turn = refold != null,
                },
            }) catch |err| {
                if (err == error.Cancelled and agent.worker.worker_cancel_requested.load(.seq_cst)) return;
                return @as(anyerror!void, err);
            };
            if (result) |value| user_hooks.postCompact(arena, "manual", value.cut.turns, value.model_text.len);
            if (result == null) agent.worker.settleCompactionActivity(operation_id, .{ .outcome = .no_op });
        }

        pub fn lifecycleContext(app: *App, agent: *AppAgent) agent_runtime.LifecycleContext {
            if (childRun(agent)) |run| return .{
                .view = app.lifecycle_view,
                .scope = .{
                    .kind = .subagent,
                    .workspace_root = app.workspace_root,
                    .session_id = run.child_id,
                    .subagent_id = run.subagent_id,
                },
                .outcome_allocator = app.alloc,
                .user_hooks = userHooks(app),
                .trust_required = true,
                .parent_session_id = run.admission.parent_id,
                .program_identity = run.programIdentity(),
            };
            return .{
                .view = app.lifecycle_view,
                .scope = .{
                    .kind = .interactive,
                    .workspace_root = app.workspace_root,
                    .session_id = if (comptime agents.hasAgentField(App, "session_persistence"))
                        app_session_runtime.Runtime(App).activeSessionId(agent)
                    else
                        null,
                },
                .outcome_allocator = app.alloc,
                .user_hooks = userHooks(app),
                .trust_required = true,
            };
        }

        /// The app's hooks runtime, or null when this build or host has none.
        fn userHooks(app: *App) ?*runtime_lifecycle.UserHooksRuntime {
            if (comptime !experiment_build.included or host_target.is_wasm) {
                return null;
            } else if (comptime @hasField(App, "user_hooks")) {
                return if (app.user_hooks) |*rt| rt else null;
            } else {
                return null;
            }
        }

        /// Binds a child's run to the child's own agent, started on first use,
        /// so its turn runs on that agent's worker. Runs on the run's slot
        /// thread and waits for the main loop.
        pub fn bindSubagentWorker(
            raw: ?*anyopaque,
            turn: *subagent_execution.TurnContext,
            cancel: *std.atomic.Value(bool),
        ) subagent_execution.ServiceError!void {
            const app: *App = @ptrCast(@alignCast(raw.?));
            var post = app_agents_runtime.Post{ .turn = turn };
            app_agents_runtime.postAndWait(&app.child_handoffs, &post, cancel) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Cancelled => error.Cancelled,
                error.Failed => error.ProviderFailed,
                error.ReceiverRestarting => error.ReceiverRestarting,
            };
        }

        /// Runs one child turn on the child's own agent, which runs main's
        /// code: the run is handed to the main loop, which sends the message
        /// to the agent as if typed, and this waits until its turn is saved to
        /// the child's log or ends. Runs on the run's slot thread, after
        /// `bindSubagentWorker`.
        pub fn runSubagentChild(
            raw: ?*anyopaque,
            turn: *subagent_execution.TurnContext,
            message: subagent_domain.QueuedMessage,
            admission: subagent_domain.AdmissionSnapshot,
            cancel: *std.atomic.Value(bool),
        ) subagent_execution.ServiceError!subagent_execution.RunOutcome {
            const app: *App = @ptrCast(@alignCast(raw.?));
            if (turn.hosted_worker == null) return error.ProviderFailed;
            var run = try prepareChildRun(app, turn, message, admission, cancel);
            var completion: agents.ChildRunCompletion = .{};
            run.completion = &completion;
            var post = app_agents_runtime.Post{
                .turn = turn,
                .run = run,
                .message = message.content,
                .continues_yielded = if (comptime runtime_profile.allows(App, .auto_upgrade)) message.continues_yielded else false,
            };
            defer if (post.run) |*unsent| {
                unsent.completion = null;
                unsent.turn = null;
                unsent.deinit(app.alloc);
            };
            app_agents_runtime.postAndWait(&app.child_handoffs, &post, cancel) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Cancelled => error.Cancelled,
                error.Failed => error.ProviderFailed,
                error.ReceiverRestarting => error.ReceiverRestarting,
            };
            return switch (app_agents_runtime.waitForCompletion(&completion)) {
                .completed => .completed,
                .cancelled => error.Cancelled,
                .failed => error.ProviderFailed,
            };
        }

        /// What a child's run takes from its admission alone: the admission,
        /// the system prompt with the child's profile and `overlay`, and the
        /// credential for the admission's provider when main's does not
        /// authorize it. A run's turn context, when there is one, records why
        /// a credential could not be had.
        const ChildRunBase = struct {
            admission: subagent_domain.AdmissionSnapshot,
            system_prompt: []u8,
            subagent_context: []u8,
            credential: ?credentials.Credential,
        };

        fn prepareChildRunBase(
            app: *App,
            child_id: []const u8,
            resolver: *subagent_authority.Resolver,
            overlay: []const u8,
            admission: subagent_domain.AdmissionSnapshot,
            turn: ?*subagent_execution.TurnContext,
            cancel: ?*std.atomic.Value(bool),
        ) subagent_execution.ServiceError!ChildRunBase {
            const alloc = app.alloc;
            // The tool context and prompt are those of the instance at the
            // top of the child's tree, so a launched instance's subagents use
            // its provider and approvals, not the first instance's.
            const root = rootInstanceOfChild(app, child_id);
            const base_context = app.subagentToolContextForAdmission(root, admission);
            var credential: ?credentials.Credential = null;
            errdefer if (credential) |*value| value.deinit(alloc);
            if (admission.provider == .configured or
                !model_provider.authorizesCredential(admission.provider, base_context.credential_source))
            {
                // A child run's cancel ends its refresh before the refresh sends.
                // The own-turn path has no cancel in reach, so it keeps the raw transport.
                var refresh_transport: oauth_transport.Cancellable = undefined;
                const transport: oauth_transport.Provider = if (cancel) |flag| blk: {
                    refresh_transport = .{ .inner = base_context.oauth_transport, .cancel_flag = flag, .cancel_until_sent = true };
                    break :blk refresh_transport.provider();
                } else base_context.oauth_transport;
                credential = auth_runtime.prepareCredential(
                    alloc,
                    transport,
                    base_context.secret_store,
                    admission.provider,
                    base_context.credential_source,
                ) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (err == error.Cancelled) return error.Cancelled;
                    if (turn) |value| value.setFailureDiagnostic("model_credential_resolution_failed", @errorName(err));
                    return error.ProviderFailed;
                };
                if (credential == null) {
                    if (turn) |value| value.setFailureDiagnostic("model_credential_missing", admission.model);
                    return error.ProviderFailed;
                }
            }
            var prompt_arena = std.heap.ArenaAllocator.init(alloc);
            defer prompt_arena.deinit();
            const child_prompt = try subagent_agent_adapter.childPrompt(
                prompt_arena.allocator(),
                subagent_agent_adapter.childProfile(resolver, child_id),
                app.promptPolicy(root).system_prompt,
                try childRole(app, prompt_arena.allocator(), child_id, resolver, turn),
                overlay,
            );
            const system_prompt = try alloc.dupe(u8, child_prompt.system_prompt);
            errdefer alloc.free(system_prompt);
            const subagent_context = try alloc.dupe(u8, child_prompt.subagent_context);
            errdefer alloc.free(subagent_context);
            const owned_admission = admission.clone(alloc) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.AdmissionFailed,
            };
            return .{
                .admission = owned_admission,
                .system_prompt = system_prompt,
                .subagent_context = subagent_context,
                .credential = credential,
            };
        }

        /// The instance at the top of child `child_id`'s tree, or the first
        /// instance while the child is not yet bound to the host that
        /// started it. Takes the authority lock, which guards the list.
        /// A subagent's name and its parent's, for its system prompt. The
        /// parent is the agent whose own subagent host has `resolver`: `main`
        /// for main or an instance, otherwise that subagent. Names belong to
        /// `arena`.
        fn childRole(
            app: *App,
            arena: Allocator,
            child_id: []const u8,
            resolver: *subagent_authority.Resolver,
            turn: ?*subagent_execution.TurnContext,
        ) Allocator.Error!subagent_agent_adapter.Role {
            var role: subagent_agent_adapter.Role = .{
                .name = if (turn) |value| value.child_name orelse child_id else child_id,
                .parent = profiles.main_name,
            };
            if (comptime !@hasField(App, "child_agents")) return role;
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            for (app.child_agents.items) |child| {
                if (std.mem.eql(u8, child.id, child_id) and child.name.len > 0) role.name = try arena.dupe(u8, child.name);
                if (child.agent.role != .subagent) continue;
                const own_host = child.agent.session_persistence.subagent_host orelse continue;
                if (own_host.authorityResolver() == resolver) role.parent = try arena.dupe(u8, child.displayName());
            }
            return role;
        }

        fn rootInstanceOfChild(app: *App, child_id: []const u8) *AppAgent {
            if (comptime !@hasField(App, "child_agents")) return &app.main_agent;
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            for (app.child_agents.items) |child| {
                if (std.mem.eql(u8, child.id, child_id)) return child.agent.root_instance orelse &app.main_agent;
            }
            return &app.main_agent;
        }

        fn freeChildRunBase(alloc: Allocator, base: *ChildRunBase) void {
            base.admission.deinit(alloc);
            alloc.free(base.system_prompt);
            alloc.free(base.subagent_context);
            if (base.credential) |*value| value.deinit(alloc);
        }

        /// Everything a child agent's turns read from this run, prepared off
        /// the main loop: its admission, system prompt, and credential
        /// (`prepareChildRunBase`), and the root user's request for the
        /// permission reviewer.
        fn prepareChildRun(
            app: *App,
            turn: *subagent_execution.TurnContext,
            message: subagent_domain.QueuedMessage,
            admission: subagent_domain.AdmissionSnapshot,
            cancel: *std.atomic.Value(bool),
        ) subagent_execution.ServiceError!agents.ChildRun {
            const alloc = app.alloc;
            const child_id = turn.child_id orelse return error.AdmissionFailed;
            const work_id = turn.active_work_id orelse return error.AdmissionFailed;
            const resolver = turn.live_authority orelse return error.AdmissionFailed;
            var base = try prepareChildRunBase(app, child_id, resolver, message.system_prompt_overlay, admission, turn, cancel);
            errdefer freeChildRunBase(alloc, &base);
            const owned_child_id = try alloc.dupe(u8, child_id);
            errdefer alloc.free(owned_child_id);
            const owned_work_id = try alloc.dupe(u8, work_id);
            errdefer alloc.free(owned_work_id);
            const intent = try alloc.dupe(u8, message.root_user_intent_context);
            errdefer alloc.free(intent);
            const messages = try alloc.alloc([]u8, message.root_user_messages.len);
            var copied: usize = 0;
            errdefer {
                for (messages[0..copied]) |value| alloc.free(value);
                alloc.free(messages);
            }
            for (message.root_user_messages) |value| {
                messages[copied] = try alloc.dupe(u8, value);
                copied += 1;
            }
            return .{
                .child_id = owned_child_id,
                .admission = base.admission,
                .authority_resolver = resolver,
                .system_prompt = base.system_prompt,
                .subagent_context = base.subagent_context,
                .credential = base.credential,
                .root_user_intent_context = intent,
                .root_user_messages = messages,
                .root_user_evidence_complete = message.root_user_evidence_complete,
                .peer_tainted = message.peer_tainted,
                .work_id = owned_work_id,
                .turn = turn,
            };
        }

        /// The run the turns the user starts on a subagent's own screen read:
        /// built as main's runs are, from `admission`, with the child's
        /// `instructions` as its overlay. It has no work id, since no request
        /// of main's started it. The caller owns the run.
        pub fn prepareOwnTurnRun(
            app: *App,
            child_id: []const u8,
            resolver: *subagent_authority.Resolver,
            instructions: []const u8,
            admission: subagent_domain.AdmissionSnapshot,
        ) subagent_execution.ServiceError!agents.ChildRun {
            var base = try prepareChildRunBase(app, child_id, resolver, instructions, admission, null, null);
            errdefer freeChildRunBase(app.alloc, &base);
            return .{
                .child_id = try app.alloc.dupe(u8, child_id),
                .admission = base.admission,
                .authority_resolver = resolver,
                .system_prompt = base.system_prompt,
                .subagent_context = base.subagent_context,
                .credential = base.credential,
            };
        }

        fn appendClaimedContextNotice(agent: *AppAgent, writer: *std.Io.Writer, notice: []const u8) !void {
            const should_emit = if (comptime @hasDecl(@TypeOf(agent.session), "claimContextNotice"))
                try agent.session.claimContextNotice(std.heap.c_allocator, notice)
            else
                true;
            if (!should_emit) return;
            if (writer.buffered().len > 0 and !std.mem.endsWith(u8, writer.buffered(), "\n")) {
                try writer.writeByte('\n');
            }
            const body = try types.renderContextNoticeBody(std.heap.c_allocator, notice);
            defer std.heap.c_allocator.free(body);
            try writer.writeAll(body);
        }

        /// The parent's run that `job` is a turn of, or null. Work the parent
        /// started runs as a subagent turn, as it does without a child agent:
        /// the parent's steering is labeled as its feedback, and the reviewer
        /// judges it against the root user's requests. Its turns carry the
        /// run's work id: the parent's message, and the continuation of a
        /// turn it stopped. A turn that carries none is not the parent's, even
        /// while the run is still installed: the user's prompt that runs after
        /// the parent's turn, such as an image or `$skill` it handed off to,
        /// or a report from the subagent's own child.
        fn parentRunOf(child_run: ?*agents.ChildRun, job: worker_runtime.QueuedPrompt) ?*agents.ChildRun {
            const run = child_run orelse return null;
            if (!run.startedByParent()) return null;
            if (job.work_id) |work_id| {
                return if (std.mem.eql(u8, work_id, run.work_id)) run else null;
            }
            // A grandchild report waking a peer-tainted subagent carries no
            // work_id; keep the subagent origin and peer taint instead of
            // falling back to `.root` and untainted mode.
            if (run.isPeerTainted() and job.author != .user) return run;
            return null;
        }

        fn buildQueuedPromptConfig(
            app: *App,
            agent: *AppAgent,
            job: worker_runtime.QueuedPrompt,
            catalog: skill_invocation.Catalog,
            bindings: []const skill_invocation.ExplicitBinding,
            gateway_retry_count: usize,
            tool_projection: *const tool_projection_mod.EffectiveToolProjection,
            session_child_capability: ?*session_child_store.SessionChildCapability,
        ) agent_runtime.Config {
            const prompt_policy = app.promptPolicy(agent);
            const workspace = turnWorkspace(app);
            const child_run = childRun(agent);
            const parent_run = parentRunOf(child_run, job);
            return .{
                .system_prompt = if (child_run) |run|
                    if (run.system_prompt.len > 0) run.system_prompt else prompt_policy.system_prompt
                else
                    prompt_policy.system_prompt,
                .subagent_context = if (child_run) |run| run.subagent_context else "",
                .model_prompt_overlay = prompt_policy.modelPromptOverlay(job.model),
                .skill_catalog = catalog,
                .skill_bindings = bindings,
                .gateway_retry_count = gateway_retry_count,
                .advertised_tool_names = tool_projection.advertised_names,
                .advertised_functions = tool_projection.advertised_functions,
                .provider_capabilities = if (comptime @hasDecl(App, "providerSet"))
                    app.providerSet().select(job.provider).capabilities
                else if (job.provider == .gateway)
                    .{ .fx_search = true, .vision_fallback = true }
                else
                    .{},
                .custom_tool_guidance = tool_projection.custom_guidance,
                .agent_step_limit = app.agent_step_limit,
                .cancel_flag = &agent.worker.worker_cancel_requested,
                .recovery_continue_flag = &agent.worker.recovery_continue_requested,
                .recovery_retry_budget_ms = null,
                .recovery_sign_in_closed_flag = &agent.worker.recovery_sign_in_closed,
                .recovery_end_flag = &agent.worker.recovery_end_requested,
                .recovery_model_pick_flag = &agent.worker.recovery_model_picked,
                .yield_flag = agent.worker.restartFlag(),
                // Only the main conversation's turn stays open for the next
                // launch when fx exits while its request waits; a subagent's
                // turn belongs to its parent's.
                .exit_flag = if (parent_run != null) null else agent.worker.exitFlag(),
                .resend_wait_flag = if (parent_run != null) null else agent.worker.resendWaitFlag(),
                .workspace_root = workspace.root,
                .access_scope = workspace.access_scope,
                .session_child_capability = session_child_capability,
                // A subagent's screen draws no image, so its images take no
                // file of the main transcript's store.
                .tool_image_display = if (comptime @hasField(App, "tool_image_display"))
                    if (parent_run != null) null else if (app.tool_image_display) |*display| display else null
                else
                    null,
                .context_limits = if (comptime @hasField(App, "context_limits")) app.context_limits else .{},
                .origin = if (parent_run != null) .subagent else .root,
                .fail_uncertain_tool_review = child_run != null,
                .root_user_intent_context = if (parent_run) |run| run.root_user_intent_context else "",
                .root_user_messages = if (parent_run) |run| run.root_user_messages else &.{},
                .root_user_evidence_complete = if (parent_run) |run| run.root_user_evidence_complete else false,
                .peer_tainted = job.peer_tainted or (if (parent_run) |run| run.isPeerTainted() else false),
                .subagent_id = if (parent_run) |run| run.subagent_id else 0,
                .subagent_name = if (parent_run) |run|
                    (if (run.turn) |t| t.child_name orelse run.program_agent_path else run.program_agent_path)
                else
                    "",
                .trace_chat = traceChat(app, agent),
            };
        }

        /// The chat `agent`'s work belongs to for `/trace` (`agents.traceChatOf`).
        fn traceChat(app: *App, agent: *AppAgent) u64 {
            if (comptime !agents.hasAgentField(App, "trace_chat")) return 0;
            return agents.traceChatOf(agent, &app.main_agent);
        }
    };
}

const ToolActionState = enum { active, completed, denied };

fn formatToolAction(
    ctx: tool_runtime.Context,
    arena: Allocator,
    model_call: ToolCall,
    display_target: ?[]const u8,
    state: ToolActionState,
    denied_label: ?[]const u8,
) ![]const u8 {
    // A toolbox run of a built-in tool reads as a direct call of that tool,
    // as a saved call does on resume and the call fx runs for it does live.
    const shown = try toolbox.shownBuiltinRun(arena, ctx.tool_registry, model_call) orelse model_call;
    if (std.mem.eql(u8, shown.name, "web_search") or tool_presentation.isProviderSearchAlias(shown.name)) {
        return formatWebSearchAction(arena, shown, state, denied_label);
    }
    const call = try tool_runtime.withMcpToolName(ctx, arena, shown);
    if (try mcpCallAction(ctx.tool_registry, arena, call, state, denied_label)) |line| return line;
    const spec = ctx.tool_registry.lookup(call.name) orelse
        return formatMissingSpecToolAction(arena, state, denied_label, call.name);
    if (try tool_presentation.formatRunCommandActivity(arena, ctx.tool_registry, ctx.workspace_root, call)) |activity| {
        defer arena.free(activity.detail);
        const base_label = if (activity.compatibility_tool) |compatibility_tool|
            specLabel(compatibility_tool, state, denied_label)
        else if (try ownCommandLabel(arena, spec, call, state, denied_label)) |own|
            own
        else switch (state) {
            .active => "Running",
            .completed => "Ran",
            .denied => denied_label.?,
        };
        const label = if (activity.compatibility_tool == null)
            try tool_presentation.formatCommandPlacementLabel(arena, base_label, call.command_placement)
        else
            base_label;
        return formatCommandActionValue(
            arena,
            label,
            activity.detail,
        );
    }
    if (file_mutation_contract.isToolName(call.name)) {
        return formatToolActionValue(
            arena,
            specLabel(spec, state, denied_label),
            display_target orelse try mutationPathFromArgs(arena, ctx.workspace_root, call) orelse spec.label_arg_default,
        );
    }
    // The subagents a call that concerns them all names reach its row as
    // the call's resolved target.
    var subagent_call = call;
    if (display_target) |target| subagent_call.resolved_display_target = target;
    if (try tool_presentation.subagentAction(arena, subagent_call, switch (state) {
        .active => .active,
        .completed => .completed,
        .denied => .{ .stopped = denied_label.? },
    })) |action| {
        defer action.deinit(arena);
        return formatToolActionValue(arena, action.label, action.detail);
    }
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch {
        return formatInvalidArgsToolAction(arena, state, denied_label);
    };

    const action = try tool_presentation.shownAction(arena, ctx.tool_registry, spec, args, subagent_call);
    const value = if (comptime tool_dispatch.session_message_supported)
        (if (action.presentation.label_arg_kind == .to) action.value else display_target orelse call.resolved_display_target orelse action.value) orelse action.presentation.label_arg_default
    else
        display_target orelse call.resolved_display_target orelse action.value orelse action.presentation.label_arg_default;
    const label = presentationLabel(action.presentation, state, denied_label);
    if (toolbox.isCall(call.name) and std.mem.eql(u8, label, "Cancelled")) {
        const active = action.presentation.action_label;
        if (active.len != 0) {
            const cancelled = try arena.print("Cancelled {c}{s}", .{ std.ascii.toLower(active[0]), active[1..] });
            return formatToolActionValue(arena, cancelled, value);
        }
    }
    return formatToolActionValue(arena, label, value);
}

/// The line of a call of an MCP tool, made directly or through a toolbox
/// run, in its words (`tool_presentation.mcpCallLine`). Null for any other
/// call.
fn mcpCallAction(registry: tool_dispatch.Registry, arena: Allocator, call: ToolCall, state: ToolActionState, denied_label: ?[]const u8) !?[]const u8 {
    if (registry.lookup(call.name) != null and !toolbox.isCall(call.name)) return null;
    const words = try tool_presentation.mcpRunWords(arena, call) orelse return null;
    const line = try tool_presentation.mcpCallLine(arena, switch (state) {
        .active => .active,
        .completed => .completed,
        .denied => .{ .ended = denied_label.? },
    }, words);
    return try formatToolActionValue(arena, line.label, line.value);
}

/// The path a write or edit call names, as its live row names it: relative
/// to the workspace when it is inside it, and terminal-safe. A live call
/// brings this as its display target; a saved call, as on resume, brings
/// only its arguments. Null when they name no path.
fn mutationPathFromArgs(arena: Allocator, workspace_root: []const u8, call: ToolCall) !?[]const u8 {
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch return null;
    const path = tool_args.optionalStringArg(args, "path") orelse return null;
    if (path.len == 0) return null;
    const shown = try permissions.displayTargetForPolicy(arena, workspace_root, path, .path_create_parent);
    return (try text_utils.encodeTerminalSafe(arena, shown, diff.max_encoded_label_bytes)).bytes;
}

fn formatWebSearchAction(arena: Allocator, call: ToolCall, state: ToolActionState, denied_label: ?[]const u8) ![]const u8 {
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch {
        return formatInvalidArgsToolAction(arena, state, denied_label);
    };
    const label = switch (state) {
        .active => "Searching",
        .completed => "Searched",
        .denied => denied_label.?,
    };
    return formatToolActionValue(arena, label, try tool_presentation.formatWebSearchActionDetail(arena, args));
}

/// The row of a call no spec describes. Live, such a call is one fx doesn't
/// have. A completed one did run, through a route the registry doesn't
/// list, such as an MCP server that no longer names its tool or a tool of an
/// older fx in a saved session, so it reads as used.
fn formatMissingSpecToolAction(arena: Allocator, state: ToolActionState, denied_label: ?[]const u8, name: []const u8) ![]const u8 {
    const shown = try arena.print("{f}", .{text_utils.terminalSafe(name)});
    return switch (state) {
        .active => formatToolActionValue(arena, tool_presentation.unknown_tool_active_label, shown),
        .completed => formatToolActionValue(arena, "Used", shown),
        .denied => formatToolActionValue(arena, denied_label.?, shown),
    };
}

test "a tool fx doesn't have says so in words, with its name terminal-safe" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const active = try formatMissingSpecToolAction(arena, .active, null, "frob\x1b[2Jnicate");
    try std.testing.expect(std.mem.find(u8, active, "Trying a tool fx doesn't have:") != null);
    try std.testing.expect(std.mem.find(u8, active, "frob\\x1b[2Jnicate") != null);
    try std.testing.expect(std.mem.find(u8, active, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, active, "Working") == null);

    // A completed call ran, so it is not one fx doesn't have.
    const completed = try formatMissingSpecToolAction(arena, .completed, null, "frob\x1b[2Jnicate");
    try std.testing.expectEqualStrings("● Used\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "frob\\x1b[2Jnicate\x1b[0m", completed);
    const failed = try formatMissingSpecToolAction(arena, .denied, "Couldn't run", "frob\x1b[2Jnicate");
    try std.testing.expectEqualStrings("● Couldn't run\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "frob\\x1b[2Jnicate\x1b[0m", failed);
}

fn formatInvalidArgsToolAction(arena: Allocator, state: ToolActionState, denied_label: ?[]const u8) ![]const u8 {
    return switch (state) {
        .active => arena.print("● Working…\x1b[0m", .{}),
        .completed => formatToolActionValue(arena, "Completed", "tool call"),
        .denied => formatToolActionValue(arena, denied_label.?, "tool call"),
    };
}

fn formatToolActionValue(arena: Allocator, label: []const u8, value: []const u8) ![]const u8 {
    return tool_presentation.formatToolActionValue(arena, label, value);
}

/// Command rows keep the muted tool-text base and add shell syntax colors for
/// quoted strings, numbers, comments, and keywords.
fn formatCommandActionValue(arena: Allocator, label: []const u8, command: []const u8) ![]const u8 {
    const theme = shared_theme.current();
    const profile = code_highlight_languages.resolve("sh") orelse
        return formatToolActionValue(arena, label, command);
    const highlighted = try code_highlight.highlight(
        arena,
        command,
        profile,
        if (theme.light) .light else .dark,
        theme.tool_stdout_style,
    );
    return arena.print("● {s}\x1b[0m {s}\x1b[0m", .{ label, highlighted });
}

/// The label of a command that a tool other than `shell` runs, such as a
/// monitor's start, from that tool's own presentation, so its row does not
/// read like a shell run. Null for the shell itself and for a tool with none.
fn ownCommandLabel(
    arena: Allocator,
    spec: *const tool_dispatch.Tool,
    call: ToolCall,
    state: ToolActionState,
    denied_label: ?[]const u8,
) !?[]const u8 {
    if (std.mem.eql(u8, call.name, "shell") or spec.presentation_fn == null) return null;
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return presentationLabel(tool_dispatch.presentationForArgs(spec.*, args), state, denied_label);
}

fn specLabel(spec: *const tool_dispatch.Tool, state: ToolActionState, denied_label: ?[]const u8) []const u8 {
    return switch (state) {
        .active => spec.action_label,
        .completed => spec.completed_action_label,
        .denied => denied_label.?,
    };
}

fn presentationLabel(presentation: tool_dispatch.CallPresentation, state: ToolActionState, denied_label: ?[]const u8) []const u8 {
    return switch (state) {
        .active => presentation.action_label,
        .completed => presentation.completed_action_label,
        .denied => if (comptime tool_dispatch.session_message_supported)
            if (std.mem.eql(u8, denied_label.?, "Failed"))
                presentation.failed_action_label orelse denied_label.?
            else
                denied_label.?
        else
            denied_label.?,
    };
}

const test_ignored_list_entries = [_][]const u8{ ".git", "zig-out" };
const test_gateway_chat_url = "https://gateway.test/chat";
const test_tools = [_]tool_dispatch.Tool{
    test_builtin_tools.web_search,
    test_builtin_tools.shell,
    test_builtin_tools.grep_files,
    test_builtin_tools.install_skill,
    test_builtin_tools.subagent,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };
const custom_label_tool = tool_dispatch.Tool{
    .name = "custom_registered_tool",
    .description = "Custom registered test tool.",
    .model_schema = .{
        .name = "custom_registered_tool",
        .description = "Custom registered test tool.",
    },
    .action_label = "Custom running",
    .completed_action_label = "Custom ran",
    .label_arg_kind = .name,
    .label_arg_default = "custom fallback",
    .decode = test_builtin_tools.read_file.decode,
    .call = test_builtin_tools.read_file.call,
    .reads_only_fn = test_builtin_tools.read_file.reads_only_fn,
};
const custom_registry_tools = [_]tool_dispatch.Tool{custom_label_tool};
const custom_tool_registry = tool_dispatch.Registry{ .tools = custom_registry_tools[0..] };

fn gatherTestProjectContext(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendTestStaticContext(input: context_contract.StaticContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
    const content = try alloc.print("provider static:{s}", .{input.project_context});
    try messages.append(alloc, .{ .role = .system, .content = content });
}

fn appendTestTransientContext(input: context_contract.TransientContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
    const content = try alloc.print(
        "provider transient:{s}:{s}",
        .{ input.workspace_root, @tagName(input.permission_mode) },
    );
    try messages.append(alloc, .{ .role = .system, .content = content });
}

const test_context_provider = context_contract.Provider{
    .id = "test.default_context",
    .gather_project_context_fn = gatherTestProjectContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendTestStaticContext,
    .append_transient_fn = appendTestTransientContext,
};
const test_context_registry = context_contract.Registry{ .default_provider = test_context_provider };
const test_prompt_policy = prompt_policy_contract.Policy{
    .system_prompt = "test system prompt",
    .model_prompt_overlay_fn = struct {
        fn overlay(model: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, model, "test-model")) "test model overlay" else null;
        }
    }.overlay,
};

var refresh_gather_calls: usize = 0;
var refresh_gather_error: context_contract.ProviderError = error.WriteFailed;

fn gatherFreshProjectContext(alloc: Allocator, input: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    refresh_gather_calls += 1;
    const content = try alloc.print("fresh:{s}", .{input.workspace_root});
    errdefer alloc.free(content);
    const notices = try alloc.alloc([]u8, 1);
    errdefer alloc.free(notices);
    notices[0] = try alloc.dupe(u8, "fresh context notice");
    return .{ .content = content, .notices = notices };
}

fn gatherFailingProjectContext(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    refresh_gather_calls += 1;
    return refresh_gather_error;
}

fn appendNoopStaticContext(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

fn appendNoopTransientContext(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

const fresh_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.fresh_context",
    .gather_project_context_fn = gatherFreshProjectContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendNoopStaticContext,
    .append_transient_fn = appendNoopTransientContext,
} };
const failing_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.failing_context",
    .gather_project_context_fn = gatherFailingProjectContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendNoopStaticContext,
    .append_transient_fn = appendNoopTransientContext,
} };

const RefreshContextApp = struct {
    alloc: Allocator,
    workspace_root: []const u8 = "/tmp/workspace",
    context_enabled: bool,
    main_agent: struct {
        context_snapshot: context_contract.GatheredContextSnapshot,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
    },
    context_registry: context_contract.Registry,
    context_notices: std.ArrayList(u8) = .empty,
    context_notice_tone: ?types.NoticeTone = null,
    context_notice_visibility: ?types.NoticeVisibility = null,
    host_info: ?js_host_workspace.Info = null,

    fn contextRegistry(self: *const RefreshContextApp) context_contract.Registry {
        return self.context_registry;
    }

    pub fn workspaceHostInfo(self: *const RefreshContextApp) ?*const js_host_workspace.Info {
        return if (self.host_info) |*info| info else null;
    }

    fn deinit(self: *RefreshContextApp) void {
        self.agent().context_snapshot.deinit(self.alloc);
        self.context_notices.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
    }

    pub fn writeDomainNotice(self: *RefreshContextApp, notice: types.SemanticNotice, _: bool) !void {
        self.context_notice_tone = notice.tone;
        self.context_notice_visibility = notice.visibility;
        try self.context_notices.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn makeTestContextSnapshot(alloc: Allocator, provider_id: []const u8, content: []const u8) !context_contract.GatheredContextSnapshot {
    const owned_provider_id = try alloc.dupe(u8, provider_id);
    errdefer alloc.free(owned_provider_id);
    return .{ .contribution = .{
        .provider_id = owned_provider_id,
        .content = try alloc.dupe(u8, content),
    } };
}

/// The rules the context copies live in the app's `context_arena`.
fn testToolContext(app: *FakeApp) !tool_runtime.Context {
    return Runtime(FakeApp).toolContext(app, app.agent(), app.context_arena.allocator(), &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
}

/// Holds a projection inside its snapshot until the test releases it.
const ProjectionBarrier = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    entered: bool = false,
    released: bool = false,
    finished: bool = false,

    /// The projection's side: says it is inside, then waits for `release`.
    fn wait(self: *ProjectionBarrier) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.entered = true;
        self.changed.broadcast(io);
        while (!self.released) self.changed.waitUncancelable(io, &self.mutex);
    }

    fn release(self: *ProjectionBarrier) void {
        self.set(&self.released);
    }

    /// The projection's thread ends, inside the barrier first or not.
    fn finish(self: *ProjectionBarrier) void {
        self.set(&self.finished);
    }

    /// Waits until the projection is inside, its thread ends, or `timeout_ms`
    /// passes, and says whether it is inside.
    fn awaitEntered(self: *ProjectionBarrier, timeout_ms: i64) bool {
        const io = io_mod.getIo();
        const deadline = io_mod.milliTimestamp() + timeout_ms;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.entered and !self.finished) {
            const left = deadline - io_mod.milliTimestamp();
            if (left <= 0) break;
            self.changed.waitTimeout(io, &self.mutex, .{
                .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
        }
        return self.entered;
    }

    fn set(self: *ProjectionBarrier, flag: *bool) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        flag.* = true;
        self.changed.broadcast(io);
    }
};

const FakeApp = struct {
    alloc: Allocator,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    workspace_root: []const u8 = "/tmp/workspace",
    auth: auth_runtime.Runtime = .{},
    provider_selection: provider_runtime.Runtime,
    permission_engine: permissions.PermissionEngine = .{},
    agent_step_limit: usize = 8,
    fast_mode: bool = true,
    main_agent: struct {
        role: agents.Role = .instance,
        effort: types.ReasoningEffort = types.ReasoningEffort.literal("high"),
        context_snapshot: context_contract.GatheredContextSnapshot,
        change_tracker: change_tracker.ChangeTracker = .{},
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 4 },
        session_persistence: app_session_runtime.Persistence = .{},
        worker: worker_runtime.WorkerRuntime = .{},
        child_run: ?agents.ChildRun = null,
    },
    skills_dir: []const u8 = "/tmp/skills",
    permission_state: app_permission_runtime.State = .{},
    skills: skill_runtime.Runtime = .{},
    append_context_count: usize = 0,
    snapshot_tools_count: usize = 0,
    snapshot_permission_mode: ?PermissionMode = null,
    snapshot_permission_rule_pattern: ?[]const u8 = null,
    snapshot_barrier: ?*ProjectionBarrier = null,
    snapshot_tools_error: ?anyerror = null,
    snapshot_custom_guidance: []const u8 = "",
    mcp_name: []const u8 = "mcp_lookup",
    mcp_has_tool_calls: usize = 0,
    /// What the fake catalog names `mcp_name` as; null when it names nothing.
    mcp_tool_name: ?types.McpToolName = null,
    mcp_result: []const u8 = "{\"ok\":true}",
    /// What the fake MCP host names as its servers.
    mcp_servers: []const []const u8 = &.{},
    /// Rules an `/allowlist` reload puts in place while the toolbox menu's
    /// or a tool call's MCP request is out, freeing the live ones; null
    /// reloads nothing.
    reload_rules: ?types.PermissionRuleSet = null,
    /// The rules the last tool context wired MCP with.
    wired_rules: types.PermissionRuleSet = .{},
    menu_tools_calls: usize = 0,
    /// The servers the last toolbox menu was asked for, joined by commas.
    menu_servers: std.ArrayList(u8) = .empty,
    read_live_rules: bool = false,
    reload_found_authority_held: bool = false,
    /// The patterns of the rules the MCP request read, after the reload.
    read_rule_patterns: std.ArrayList(u8) = .empty,
    diff_blocks: usize = 0,
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime = web_search_runtime.Runtime.init(.{
        .provider = test_builtin_gateway.default_web_search_provider,
    }),
    web_search_models_path: []const u8 = "/models",
    lifecycle_runtime: hooks.Runtime,
    lifecycle_view: hooks.RuntimeView,
    tool_registry: tool_dispatch.Registry = test_tool_registry,
    context_registry: context_contract.Registry = test_context_registry,
    /// Holds what a test's tool contexts copy, until the app ends.
    context_arena: std.heap.ArenaAllocator,

    fn init(alloc: Allocator) !FakeApp {
        var lifecycle_runtime = hooks.Runtime.init(alloc);
        const lifecycle_view = lifecycle_runtime.freeze();
        var app = FakeApp{
            .alloc = alloc,
            .provider_selection = .init(alloc),
            .lifecycle_runtime = lifecycle_runtime,
            .lifecycle_view = lifecycle_view,
            .main_agent = .{ .context_snapshot = try makeTestContextSnapshot(alloc, "test.default_context", "project context") },
            .context_arena = std.heap.ArenaAllocator.init(alloc),
        };
        errdefer app.agent().context_snapshot.deinit(alloc);
        var credential = credentials.Credential{
            .token = try alloc.dupe(u8, "api-key"),
            .source = .ai_gateway_api_key,
        };
        defer credential.deinit(alloc);
        _ = app.auth.adoptCredential(alloc, &credential);
        errdefer app.auth.deinit(alloc);
        try app.provider_selection.replaceModel("test-model");
        return app;
    }

    pub fn toolRegistry(self: *const FakeApp, _: anytype) tool_dispatch.Registry {
        return self.tool_registry;
    }

    fn contextRegistry(self: *const FakeApp) context_contract.Registry {
        return self.context_registry;
    }

    pub fn mcpServerNames(self: *FakeApp, _: Allocator) ![]const []const u8 {
        return self.mcp_servers;
    }

    pub fn mcpMenuTools(self: *FakeApp, _: Allocator, servers: []const []const u8, rules: types.PermissionRuleSet) []const toolbox.ServerTools {
        self.menu_tools_calls += 1;
        self.menu_servers.clearRetainingCapacity();
        for (servers, 0..) |server, index| {
            // A failed copy leaves the names short, and the test's check of them fails.
            self.menu_servers.print(self.alloc, "{s}{s}", .{ if (index > 0) "," else "", server }) catch {};
        }
        self.readRulesAcrossReload(rules);
        return &.{};
    }

    /// An MCP request that reads `rules` while an `/allowlist` reload on the
    /// UI thread replaces and frees the live ones, as
    /// `session_commands.replaceEffectivePermissionRules` does under the
    /// authority lock.
    fn readRulesAcrossReload(self: *FakeApp, rules: types.PermissionRuleSet) void {
        var reload = self.reload_rules orelse {
            self.appendRulePatterns(rules);
            return;
        };
        self.reload_rules = null;
        if (rules.rules.len > 0 and rules.rules.ptr == self.permission_engine.rules.rules.ptr) {
            // Reading `rules` after the reload would read freed memory.
            self.read_live_rules = true;
            reload.deinit(self.alloc);
            return;
        }
        if (!self.permission_state.authority_mutex.tryLock()) {
            self.reload_found_authority_held = true;
            reload.deinit(self.alloc);
            return;
        }
        self.permission_engine.replaceRules(self.alloc, reload);
        self.permission_state.authority_mutex.unlock(io_mod.getIo());
        self.appendRulePatterns(rules);
    }

    fn appendRulePatterns(self: *FakeApp, rules: types.PermissionRuleSet) void {
        for (rules.rules) |rule| {
            // A failed copy leaves the patterns short, and the test's check of them fails.
            self.read_rule_patterns.appendSlice(self.alloc, rule.pattern) catch {};
        }
    }

    fn promptPolicy(_: *const FakeApp, _: anytype) prompt_policy_contract.Policy {
        return test_prompt_policy;
    }

    pub fn agentStreamProvider(self: *const FakeApp, _: anytype) agent_stream_provider.Provider {
        return self.agent_stream_provider;
    }

    fn deinit(self: *FakeApp) void {
        self.auth.deinit(self.alloc);
        self.provider_selection.deinit();
        self.read_rule_patterns.deinit(self.alloc);
        self.menu_servers.deinit(self.alloc);
        if (self.reload_rules) |*rules| rules.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        self.agent().context_snapshot.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.web_fetch_runtime.deinit(self.alloc);
        self.web_search_runtime.deinit();
        self.agent().session.deinit(self.alloc);
        self.agent().change_tracker.deinit(self.alloc);
        self.lifecycle_runtime.deinit();
        self.context_arena.deinit();
    }

    fn wireMcp(self: *FakeApp, tc: *tool_runtime.Context) void {
        tc.mcp_ctx = @ptrCast(self);
        tc.mcp_has_tool = fakeHasTool;
        tc.mcp_call_tool = fakeCallTool;
        tc.mcp_tool_name = fakeToolName;
        self.wired_rules = tc.permission_rules;
    }

    fn fakeToolName(raw: *anyopaque, _: Allocator, name: []const u8) Allocator.Error!?types.McpToolName {
        const self: *FakeApp = @ptrCast(@alignCast(raw));
        return if (std.mem.eql(u8, name, self.mcp_name)) self.mcp_tool_name else null;
    }

    fn fakeHasTool(raw: *anyopaque, name: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
        const self: *FakeApp = @ptrCast(@alignCast(raw));
        self.mcp_has_tool_calls += 1;
        return if (std.mem.eql(u8, name, self.mcp_name)) .available else .absent;
    }

    fn fakeCallTool(raw: *anyopaque, arena: Allocator, name: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        const self: *FakeApp = @ptrCast(@alignCast(raw));
        if ((try fakeHasTool(raw, name, .unrestricted, null)) != .available) return null;
        if (self.reload_rules != null) self.readRulesAcrossReload(self.wired_rules);
        return .{ .model_output = try arena.dupe(u8, self.mcp_result) };
    }

    fn subagentToolContextForAdmission(
        self: *FakeApp,
        _: anytype,
        admission: subagent_domain.AdmissionSnapshot,
    ) tool_runtime.Context {
        return Runtime(FakeApp).toolContextForSubagent(
            self,
            self.agent(),
            &test_ignored_list_entries,
            100,
            40,
            120,
            2048,
            2,
            test_gateway_chat_url,
            admission,
        );
    }

    fn snapshotModelToolProjection(
        self: *FakeApp,
        _: anytype,
        alloc: Allocator,
        permission_mode: PermissionMode,
    ) !tool_projection_mod.EffectiveToolProjection {
        self.snapshot_tools_count += 1;
        self.snapshot_permission_mode = permission_mode;
        if (self.snapshot_barrier) |barrier| barrier.wait();
        self.snapshot_permission_rule_pattern = if (self.permission_engine.rules.rules.len > 0)
            self.permission_engine.rules.rules[0].pattern
        else
            null;
        if (self.snapshot_tools_error) |err| return err;
        const advertised_names = try alloc.alloc([]const u8, 0);
        errdefer alloc.free(advertised_names);
        const advertised_functions = try alloc.alloc(model_tool_schema.FunctionSchema, 0);
        errdefer alloc.free(advertised_functions);
        const toolbox_builtins = try alloc.alloc([]const u8, 0);
        errdefer alloc.free(toolbox_builtins);
        return .{
            .advertised_names = advertised_names,
            .advertised_functions = advertised_functions,
            .custom_guidance = try alloc.dupe(u8, self.snapshot_custom_guidance),
            .toolbox_builtins = toolbox_builtins,
        };
    }

    pub fn snapshotSubagentModelToolProjection(
        self: *FakeApp,
        _: anytype,
        alloc: Allocator,
        permission_mode: PermissionMode,
        permission_rules: types.PermissionRuleSet,
    ) !tool_projection_mod.EffectiveToolProjection {
        self.snapshot_tools_count += 1;
        self.snapshot_permission_mode = permission_mode;
        if (self.snapshot_barrier) |barrier| barrier.wait();
        self.snapshot_permission_rule_pattern = if (permission_rules.rules.len > 0)
            permission_rules.rules[0].pattern
        else
            null;
        if (self.snapshot_tools_error) |err| return err;
        const advertised_names = try alloc.alloc([]const u8, 0);
        errdefer alloc.free(advertised_names);
        const advertised_functions = try alloc.alloc(model_tool_schema.FunctionSchema, 0);
        errdefer alloc.free(advertised_functions);
        const toolbox_builtins = try alloc.alloc([]const u8, 0);
        errdefer alloc.free(toolbox_builtins);
        return .{
            .advertised_names = advertised_names,
            .advertised_functions = advertised_functions,
            .custom_guidance = try alloc.dupe(u8, self.snapshot_custom_guidance),
            .toolbox_builtins = toolbox_builtins,
        };
    }

    pub fn appendRuntimeContextMessage(self: *FakeApp, _: anytype, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
        self.append_context_count += 1;
        try Runtime(FakeApp).appendTransientRuntimeContextMessage(self, self.agent(), arena, model, messages);
    }

    pub fn requestToolPermissionSync(self: *FakeApp, arena: Allocator, call: ToolCall, permission_mode: PermissionMode, local_grants: []const PermissionGrant) !command_admission.PermissionOutcome {
        return Runtime(FakeApp).requestToolPermissionSync(self, self.agent(), arena, call, "", permission_mode, local_grants, null, null, &.{}, null, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn requestToolPermissionSyncWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
        return Runtime(FakeApp).requestToolPermissionSync(self, self.agent(), arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn requestPreparedFileMutationPermissionSyncWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
        return Runtime(FakeApp).requestPreparedFileMutationPermissionSync(self, self.agent(), arena, call, prepared, review_turn, permission_mode, local_grants, live_authority, advertised_dynamic_tool_names, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn validateToolCallTexts(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
        return Runtime(FakeApp).validateToolCallTexts(self, self.agent(), arena, call, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn checkToolAvailability(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) !?[]const u8 {
        return Runtime(FakeApp).checkToolAvailability(self, self.agent(), arena, call, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolAction(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) ![]const u8 {
        return Runtime(FakeApp).describeToolAction(self, self.agent(), arena, call, null, .active, null, &.{}, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolActionWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return Runtime(FakeApp).describeToolAction(self, self.agent(), arena, call, display_target, .active, null, advertised_dynamic_tool_names, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolActionCompleted(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) ![]const u8 {
        return Runtime(FakeApp).describeToolAction(self, self.agent(), arena, call, null, .completed, null, &.{}, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolActionCompletedWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return Runtime(FakeApp).describeToolAction(self, self.agent(), arena, call, display_target, .completed, null, advertised_dynamic_tool_names, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolActionDenied(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, label: []const u8) ![]const u8 {
        return Runtime(FakeApp).describeToolAction(self, self.agent(), arena, call, null, .denied, label, &.{}, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolActionDeniedWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return Runtime(FakeApp).describeToolAction(self, self.agent(), arena, call, display_target, .denied, label, advertised_dynamic_tool_names, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn permissionTargetForCall(self: *FakeApp, arena: Allocator, call: ToolCall) ![]const u8 {
        return Runtime(FakeApp).permissionTargetForCall(self, self.agent(), arena, call, &.{}, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn permissionTargetForCallWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return Runtime(FakeApp).permissionTargetForCall(self, self.agent(), arena, call, advertised_dynamic_tool_names, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn executeToolCall(self: *FakeApp, _: anytype, request: agent_runtime.ToolExecutionRequest) !agent_runtime.ToolExecutionResult {
        return Runtime(FakeApp).executeToolCall(self, self.agent(), request, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn executeToolCallWithAdvertised(self: *FakeApp, _: anytype, request: agent_runtime.ToolExecutionRequest) !agent_runtime.ToolExecutionResult {
        return self.executeToolCall(&self.main_agent, request);
    }

    pub fn registerAndEmitDiffBlock(self: *FakeApp, payload: agent_runtime.DiffEntryPayload) !void {
        _ = payload;
        self.diff_blocks += 1;
    }

    pub fn formatToolExecutionErrorForAgent(self: *FakeApp, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
        _ = self;
        return arena.print("Tool {s} failed: {s}", .{ tool_name, @errorName(err) });
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn testAgentStreamProvider(stream_fn: agent_stream_provider.StreamFn) agent_stream_provider.Provider {
    var provider = test_builtin_gateway.agent_stream_provider;
    provider.stream_fn = stream_fn;
    return provider;
}

test "a saved write or edit call names the path its arguments give" {
    // Resume describes a saved call with no display target, so its row
    // names the file the way the live row did, not the tool's "file".
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { args: []const u8, want: ?[]const u8 }{
        .{ .args = "{\"path\":\"README.md\",\"old_string\":\"a\",\"new_string\":\"b\"}", .want = "README.md" },
        .{ .args = "{\"path\":\"/tmp/workspace/src/a.zig\",\"content\":\"x\"}", .want = "src/a.zig" },
        .{ .args = "{\"path\":\"/etc/hosts\"}", .want = "/etc/hosts" },
        .{ .args = "{\"old_string\":\"a\"}", .want = null },
        .{ .args = "{\"path\":\"\"}", .want = null },
        .{ .args = "{", .want = null },
    };
    for (cases) |case| {
        const call: ToolCall = .{ .id = "saved", .name = "edit_file", .arguments_json = case.args };
        const got = try mutationPathFromArgs(arena, "/tmp/workspace", call);
        if (case.want) |want| {
            try std.testing.expectEqualStrings(want, got orelse return error.TestExpectedEqual);
        } else {
            try std.testing.expect(got == null);
        }
    }
    // A control byte in the path shows escaped, never raw.
    const hostile: ToolCall = .{ .id = "hostile", .name = "edit_file", .arguments_json = "{\"path\":\"a\\u001b[2J.zig\"}" };
    const shown = (try mutationPathFromArgs(arena, "/tmp/workspace", hostile)).?;
    try std.testing.expect(std.mem.findScalar(u8, shown, 0x1b) == null);
}

test "a merge of approvals makes one copy of the instance's list: a slice and two strings for each" {
    var app = try FakeApp.init(std.testing.allocator);
    defer app.deinit();
    const own = [_]PermissionGrant{
        .{ .tool_name = @constCast("read_file"), .target_path = @constCast("/tmp/a"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("read_file"), .target_path = @constCast("/tmp/b"), .shell_epoch = 0 },
    };
    var held: usize = 0;
    for ([_]usize{ 1, 20, 200 }) |count| {
        while (held < count) : (held += 1) {
            var buf: [24]u8 = undefined;
            try app.permission_engine.allow(std.testing.allocator, "skill", try std.mem.print(&buf, "t-{d}", .{held}), 0);
        }
        var counting = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
        const alloc = counting.allocator();
        const merged = try app_permission_runtime.Runtime(FakeApp).copyGrantsAfter(&app, app.agent(), alloc, &own);
        // The turn's own entries are not copied: the merge allocates for the instance's alone.
        try std.testing.expectEqual(@as(usize, 1 + 2 * count), counting.alloc_index);
        try std.testing.expectEqual(own.len + count, merged.len);
        for (merged[own.len..]) |grant| {
            types.freePermissionGrant(alloc, grant);
        }
        alloc.free(merged);
    }
}

/// Runs 50 checks and 50 executions of a call, with `count` approvals in the
/// instance's list, against a turn's arena that cannot grow past `limit` bytes.
/// What the checks and the executions copy goes into an arena of their own,
/// backed by the testing allocator, which reports what is not freed when they
/// return. A copy that went into the turn's arena would not fit under the
/// limit.
fn callsAgainstTurnArena(count: usize, limit: usize) !void {
    var app = try FakeApp.init(std.testing.allocator);
    defer app.deinit();
    for (0..count) |i| {
        var buf: [24]u8 = undefined;
        try app.permission_engine.allow(std.testing.allocator, "skill", try std.mem.print(&buf, "t-{d}", .{i}), 0);
    }
    const buffer = try std.testing.allocator.alloc(u8, limit);
    defer std.testing.allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    var arena_state = std.heap.ArenaAllocator.init(fixed.allocator());
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read = ToolCall{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"missing.txt\"}" };
    const reads = [_]ToolCall{read};
    const review_turn: permission_auto_classifier.ReviewTurnContext = .{
        .model = "openai/gpt-5",
        .pending_assistant = .{ .role = .assistant, .tool_calls = &reads },
        .target_call_id = read.id,
        .origin = .root,
    };
    for (0..50) |_| {
        _ = try app.requestToolPermissionSyncWithAdvertised({}, arena, read, review_turn, .ask, &.{}, null, null, &.{}, null);
        _ = try app.executeToolCall(app.agent(), .{
            .call_allocator = arena,
            .result_allocator = arena,
            .call = read,
            .authority = .ordinary,
            .session_grants = &.{},
            .advertised_dynamic_tool_names = &.{},
            .agent_settings = .{ .max_tool_result_bytes = 2048 },
        });
    }
}

test "a check and an execution free their copy of the approvals when they return, so the turn's arena does not grow with them" {
    // The 100 calls' own results fit in 256 KB with no approvals. A copy of 200
    // approvals is over 10 KB, so 100 of them in the turn's arena would need over 1 MB.
    const limit = 256 * 1024;
    try callsAgainstTurnArena(0, limit);
    try callsAgainstTurnArena(200, limit);
}

test "the request an execution runs under holds the call's approvals, then the instance's, so a command's own check reads both" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    try app.permission_engine.allow(alloc, "skill", "granted", 0);
    var own = [_]PermissionGrant{.{ .tool_name = @constCast("skill"), .target_path = @constCast("own"), .shell_epoch = 0 }};
    const request: agent_runtime.ToolExecutionRequest = .{
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = .{ .id = "run", .name = "shell", .arguments_json = "{}" },
        .authority = .ordinary,
        .session_grants = &own,
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = 2048 },
    };
    var copy = std.heap.ArenaAllocator.init(alloc);
    defer copy.deinit();
    const execution = Runtime(FakeApp).requestForExecution(&app, app.agent(), copy.allocator(), request);
    try std.testing.expect(permissions.sessionGrantAllowed(execution.session_grants, "skill", "own"));
    try std.testing.expect(permissions.sessionGrantAllowed(execution.session_grants, "skill", "granted"));
    try std.testing.expect(!permissions.sessionGrantAllowed(execution.session_grants, "skill", "other"));
    // Nothing else of the request changes.
    try std.testing.expectEqualStrings("shell", execution.call.name);
    try std.testing.expectEqual(@as(usize, 2048), execution.agent_settings.max_tool_result_bytes);
    // A copy that cannot be made leaves the call's own approvals alone, so what
    // only the instance holds is asked for.
    var no_memory = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    const alone = Runtime(FakeApp).requestForExecution(&app, app.agent(), no_memory.allocator(), request);
    try std.testing.expect(permissions.sessionGrantAllowed(alone.session_grants, "skill", "own"));
    try std.testing.expect(!permissions.sessionGrantAllowed(alone.session_grants, "skill", "granted"));
}

test "an approval in the instance's list never makes a tool that main's turn does not offer available" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = ToolCall{ .id = "unoffered", .name = "mcp_unoffered", .arguments_json = "{}" };

    // What the turn offers decides, and the list of approvals does not enter
    // into it: a merged approval skips a prompt, and grants no tool.
    try std.testing.expect((try app.validateToolCallTexts({}, arena, call)).result == .not_registered);
    try app.permission_engine.allow(alloc, "mcp_unoffered", "anything", 0);
    try std.testing.expect((try app.validateToolCallTexts({}, arena, call)).result == .not_registered);
}

test "app agent runtime builds tool context from app state and MCP callbacks" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    app.permission_engine.mode = .auto;
    app.agent().worker.agent_turn_settings = .{
        .max_tool_result_bytes = 4096,
        .first_call_tool_choice = .none,
        .fast_mode = true,
        .effort = types.ReasoningEffort.literal("high"),
    };
    try app.permission_engine.allow(alloc, "run_command", "/tmp/workspace::zig build", 0);

    var web_search_before = try app.web_search_runtime.inputsSnapshot(alloc);
    defer web_search_before.deinit(alloc);
    const ctx = try testToolContext(&app);
    try std.testing.expectEqualStrings("/tmp/workspace", ctx.workspace_root);
    // The call's sign-in comes from its own lease (`applyCredentialLease`), so
    // a context built here never holds the app's slices
    // (`src/core/app/app_agent_runtime.zig` "a tool call keeps the sign-in a
    // refresh replaces, and web search follows the app's").
    try std.testing.expectEqual(@as(usize, 0), ctx.api_key.len);
    try std.testing.expectEqualStrings("test-model", ctx.model);
    try std.testing.expect(ctx.tool_registry.lookup("web_search") != null);
    try std.testing.expectEqual(PermissionMode.auto, ctx.permission_mode);
    // The approvals are not in the context itself: the list is another
    // thread's to change, so a call that reads them takes a copy.
    try std.testing.expectEqual(@as(usize, 0), ctx.permission_grants.len);
    var copy_arena = std.heap.ArenaAllocator.init(alloc);
    defer copy_arena.deinit();
    // A check reads the turn's own approvals, then a copy of the instance's.
    var own = [_]PermissionGrant{.{ .tool_name = @constCast("read_file"), .target_path = @constCast("/tmp/own"), .shell_epoch = 0 }};
    const merged = Runtime(FakeApp).mergeLiveGrants(&app, app.agent(), copy_arena.allocator(), &own);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expectEqualStrings("read_file", merged[0].tool_name);
    try std.testing.expect(merged[0].tool_name.ptr == own[0].tool_name.ptr);
    try std.testing.expectEqualStrings("run_command", merged[1].tool_name);
    try std.testing.expect(merged[1].tool_name.ptr != app.permission_engine.grants.items[0].tool_name.ptr);
    // A copy that cannot be made leaves the turn's own list alone, so a call
    // the turn was not given asks.
    var no_memory = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    const alone = Runtime(FakeApp).mergeLiveGrants(&app, app.agent(), no_memory.allocator(), &own);
    try std.testing.expectEqual(@as(usize, 1), alone.len);
    try std.testing.expect(alone.ptr == &own);
    try std.testing.expect(ctx.agent_settings.fast_mode);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), ctx.agent_settings.effort);
    try std.testing.expect(!ctx.web_search_runtime_ready);
    try std.testing.expect(ctx.web_search_backend != null);
    try std.testing.expect(ctx.web_fetch_runtime.? == &app.web_fetch_runtime);
    try std.testing.expect(ctx.web_fetch_progress != null);
    // Building a context leaves the shared web-search runtime as it is: the
    // call configures it from its own sign-in when it runs
    // (`src/core/app/app_agent_runtime.zig` "a tool call keeps the sign-in a
    // refresh replaces, and web search follows the app's").
    var web_search_after = try app.web_search_runtime.inputsSnapshot(alloc);
    defer web_search_after.deinit(alloc);
    try std.testing.expectEqualStrings(web_search_before.worker_model, web_search_after.worker_model);
    try std.testing.expectEqual(web_search_before.gateway_retry_count, web_search_after.gateway_retry_count);
    try std.testing.expectEqualStrings(web_search_before.gateway_chat_url, web_search_after.gateway_chat_url);
    try std.testing.expectEqual(@as(usize, 4096), ctx.agent_settings.max_tool_result_bytes);
    try std.testing.expectEqual(types.ToolChoice.none, ctx.agent_settings.first_call_tool_choice);
    try std.testing.expect(ctx.cancel_flag.? == &app.agent().worker.worker_cancel_requested);
    try std.testing.expectEqual(&app.agent().worker, ctx.worker);
    try std.testing.expect(!@hasField(tool_runtime.Context, "background"));
    try std.testing.expect(ctx.subagent_host == null);
    try std.testing.expect(ctx.subagent_caller_id == null);
    try std.testing.expectEqual(&app.agent().session, ctx.session);
    try std.testing.expectEqual(&app.agent().change_tracker, ctx.tracker.?);
    try std.testing.expectEqual(tool_mcp_runtime.ToolAvailability.available, try ctx.mcp_has_tool.?(ctx.mcp_ctx.?, "mcp_lookup", .unrestricted, null));

    const result = try ctx.mcp_call_tool.?(
        ctx.mcp_ctx.?,
        alloc,
        "mcp_lookup",
        "{}",
        ctx.agent_settings.max_tool_result_bytes,
        .{},
    );
    defer alloc.free(result.?.model_output);
    try std.testing.expectEqualStrings("{\"ok\":true}", result.?.model_output);
}

test "interactive app prepared file mutation callback applies app permission policy" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    app.workspace_root = workspace;
    const mutation_tools = [_]tool_dispatch.Tool{test_builtin_tools.write_file};
    app.tool_registry = .{ .tools = &mutation_tools };
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("blocked.txt"),
        .action = .deny,
    }};
    app.permission_engine.rules = .{ .rules = &rules };
    defer app.permission_engine.rules = .{};

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{
        .id = "prepared-app-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"blocked.txt\",\"content\":\"blocked\"}",
    };
    var prepared = switch (try tool_admission.prepareFileMutationCall(arena, call, .{
        .tool_registry = app.toolRegistry(app.agent()),
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer prepared.deinit(arena);

    const deps = app_callbacks.Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const callback = deps.request_prepared_file_mutation_permission orelse
        return error.TestExpectedPreparedFileMutationCallback;
    const review_calls = [_]ToolCall{call};
    const review_root_messages = [_][]const u8{"do not bypass policy"};
    const review_turn: permission_auto_classifier.ReviewTurnContext = .{
        .model = "openai/gpt-5",
        .pending_assistant = .{ .role = .assistant, .tool_calls = &review_calls },
        .target_call_id = call.id,
        .origin = .root,
        .trusted_root_context = review_root_messages[0],
    };
    const outcome = try callback(
        deps.ctx,
        arena,
        call,
        &prepared,
        review_turn,
        .ask,
        &.{},
        null,
        &.{},
    );

    try std.testing.expectEqual(types.ToolPermissionDecision.policy_denied, outcome.decision);
    try std.testing.expect(outcome.execution_authority == null);
}

test "app prompt projection configures web search then blocks native execution" {
    const alloc = std.testing.allocator;
    const web_search_contract = @import("../tooling/web_search_contract.zig");
    const ProviderState = struct {
        calls: usize = 0,
    };
    const FailingWebSearchProvider = struct {
        fn execute(
            raw_ctx: ?*anyopaque,
            _: Allocator,
            _: web_search_runtime.Inputs,
            _: web_search_contract.ProviderRequest,
            _: ?web_search_contract.ProgressFn,
            _: ?*anyopaque,
        ) anyerror!web_search_contract.ProviderResponse {
            const state: *ProviderState = @ptrCast(@alignCast(raw_ctx orelse return error.TestWebSearchProvider));
            state.calls += 1;
            return error.TestWebSearchProvider;
        }
    };
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var provider_state = ProviderState{};
    var provider = app.web_search_runtime.provider orelse return error.TestExpectedEqual;
    provider.context = @ptrCast(&provider_state);
    provider.execute_fn = FailingWebSearchProvider.execute;
    app.web_search_runtime = web_search_runtime.Runtime.init(.{
        .provider = provider,
    });

    app.web_search_runtime.configure(.{
        .api_key = "stale-key",
        .worker_model = "stale-model",
        .gateway_retry_count = 99,
        .gateway_chat_url = "https://stale.invalid/chat",
    });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(arena);
    try Runtime(FakeApp).appendStaticContextMessage(&app, (&app).agent(), arena, &messages);
    try app.appendRuntimeContextMessage(app.agent(), arena, app.provider_selection.selection().model, &messages);

    {
        var live = try app.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings("stale-key", live.api_key);
    }

    const validation = (try app.validateToolCallTexts(app.agent(), arena, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    })).result;
    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", validation.failure);
    // The projection and the check configure nothing: the app's sign-in is not
    // borrowed, so the runtime keeps what it was last given
    // (`src/core/app/app_agent_runtime.zig` "a tool call keeps the sign-in a
    // refresh replaces, and web search follows the app's").
    {
        var live = try app.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings("stale-key", live.api_key);
        try std.testing.expectEqualStrings("stale-model", live.worker_model);
        try std.testing.expectEqual(@as(usize, 99), live.gateway_retry_count);
        try std.testing.expectEqualStrings("https://stale.invalid/chat", live.gateway_chat_url);
    }

    // The call configures it from the turn's own copy of the sign-in, which its
    // queued prompt owns.
    const turn_key = try alloc.dupe(u8, "turn-key");
    defer alloc.free(turn_key);
    const execution = try app.executeToolCall(app.agent(), .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{
            .id = "search-execute",
            .name = "web_search",
            .arguments_json = "{\"query\":\"current Zig release\"}",
        },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = 2048 },
        .credential = .{ .direct = .{ .secret_bytes = turn_key, .source = .ai_gateway_api_key } },
    });
    {
        var live = try app.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings(turn_key, live.api_key);
        try std.testing.expectEqualStrings(app.provider_selection.selection().model, live.worker_model);
        try std.testing.expectEqual(@as(usize, 2), live.gateway_retry_count);
        try std.testing.expectEqualStrings(test_gateway_chat_url, live.gateway_chat_url);
    }
    try std.testing.expectEqual(.failure, execution.status);
    try std.testing.expectEqual(@as(usize, 0), provider_state.calls);
}

test "a host-managed lease leaves the call and web search without a key" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var ctx = try testToolContext(&app);
    Runtime(FakeApp).applyCredentialLease(&app, app.agent(), &ctx, .host_managed, 2, test_gateway_chat_url);

    try std.testing.expectEqual(@as(usize, 0), ctx.api_key.len);
    try std.testing.expectEqual(types.CredentialSource.host_managed, ctx.credential_source.?);
    var live = try app.web_search_runtime.inputsSnapshot(alloc);
    defer live.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), live.api_key.len);
    try std.testing.expectEqual(types.CredentialSource.host_managed, live.credential_source.?);
}

test "app ChatGPT route removes Gateway-backed auxiliary capabilities" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var credential = credentials.Credential{
        .token = try alloc.dupe(u8, "chatgpt-secret"),
        .source = .chatgpt_subscription,
    };
    defer credential.deinit(alloc);
    _ = app.auth.adoptCredential(alloc, &credential);
    try app.provider_selection.replaceSelection(.codex, "test-model");

    const ctx = try Runtime(FakeApp).toolContext(
        &app,
        (&app).agent(),
        app.context_arena.allocator(),
        &test_ignored_list_entries,
        100,
        40,
        120,
        2048,
        2,
        test_gateway_chat_url,
    );
    try std.testing.expect(ctx.web_search_backend == null);
    try std.testing.expect(ctx.permission_reviewer_provider == null);
}

test "a tool call keeps the sign-in a refresh replaces, and web search follows the app's" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    var first = credentials.Credential{
        .token = try alloc.dupe(u8, "first-token"),
        .source = .ai_gateway_api_key,
    };
    defer first.deinit(alloc);
    _ = app.auth.adoptCredential(alloc, &first);

    var ctx = try testToolContext(&app);
    // With no lease yet the context holds no sign-in at all: it never borrows
    // the app's, which the app frees when it adopts another.
    try std.testing.expectEqual(@as(usize, 0), ctx.api_key.len);
    // The turn owns its own copy of the sign-in, which its queued prompt frees.
    const turn_token = try alloc.dupe(u8, "first-token");
    defer alloc.free(turn_token);
    Runtime(FakeApp).applyCredentialLease(&app, (&app).agent(), &ctx, .{ .direct = .{
        .secret_bytes = turn_token,
        .source = .ai_gateway_api_key,
    } }, 2, test_gateway_chat_url);

    var second = credentials.Credential{
        .token = try alloc.dupe(u8, "second-token"),
        .source = .ai_gateway_api_key,
    };
    defer second.deinit(alloc);
    var prepared = try second.clone(alloc);
    _ = app.auth.adoptPreparedCredential(alloc, &prepared);

    // The call still sends the sign-in it started with, and the runtime it
    // pointed at holds that sign-in as its own copy, not as the lease's slice.
    try std.testing.expectEqualStrings("first-token", ctx.api_key);
    {
        var live = try app.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings("first-token", live.api_key);
        try std.testing.expect(live.api_key.ptr != turn_token.ptr);
    }
}

test "app agent runtime tool context combines active settings with live permission mode" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    app.fast_mode = false;
    app.agent().effort = types.ReasoningEffort.literal("low");
    app.agent().worker.agent_turn_settings = .{
        .max_tool_result_bytes = 1024,
        .first_call_tool_choice = .auto,
        .fast_mode = false,
        .effort = types.ReasoningEffort.literal("low"),
    };
    app.agent().worker.setActiveAgentTurnSettings(.{
        .max_tool_result_bytes = 8192,
        .first_call_tool_choice = .none,
        .fast_mode = true,
        .effort = types.ReasoningEffort.literal("high"),
    });
    defer app.agent().worker.clearActiveAgentTurnSettings();
    app.permission_engine.mode = .auto;

    const ctx = try testToolContext(&app);

    try std.testing.expectEqual(@as(usize, 8192), ctx.agent_settings.max_tool_result_bytes);
    try std.testing.expectEqual(types.ToolChoice.none, ctx.agent_settings.first_call_tool_choice);
    try std.testing.expect(ctx.agent_settings.fast_mode);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), ctx.agent_settings.effort);
    try std.testing.expectEqual(PermissionMode.auto, ctx.permission_mode);
}

test "app agent runtime formats active completed denied and MCP tool actions" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = try FakeApp.init(alloc);
    defer app.deinit();

    const run_call: ToolCall = .{
        .id = "1",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"zig build\"}",
    };

    const active = try app.describeToolAction(app.agent(), arena, run_call);
    try std.testing.expect(std.mem.find(u8, active, "● ") != null);
    try std.testing.expect(std.mem.find(u8, active, "•") == null);
    try std.testing.expect(std.mem.find(u8, active, "⏺") == null);
    try std.testing.expect(std.mem.find(u8, active, "▸") == null);
    try std.testing.expect(std.mem.find(u8, active, "Running") != null);
    try std.testing.expect(std.mem.find(u8, active, shared_theme.fx_dark.syntax.function_style ++ "zig\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, active, " build") != null);

    const completed = try app.describeToolActionCompleted(app.agent(), arena, run_call);
    try std.testing.expect(std.mem.find(u8, completed, "● ") != null);
    try std.testing.expect(std.mem.find(u8, completed, "•") == null);
    try std.testing.expect(std.mem.find(u8, completed, "⏺") == null);
    try std.testing.expect(std.mem.find(u8, completed, "▸") == null);
    try std.testing.expect(std.mem.find(u8, completed, "Ran") != null);
    try std.testing.expect(std.mem.find(u8, completed, shared_theme.fx_dark.syntax.function_style ++ "zig\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, completed, " build") != null);

    const denied = try app.describeToolActionDenied(app.agent(), arena, run_call, "Denied");
    try std.testing.expect(std.mem.find(u8, denied, "Denied") != null);
    try std.testing.expect(std.mem.find(u8, denied, shared_theme.fx_dark.syntax.function_style ++ "zig\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, denied, " build") != null);

    const malformed_registered: ToolCall = .{
        .id = "malformed_registered",
        .name = "grep_files",
        .arguments_json = "{",
    };
    const malformed_completed = try app.describeToolActionCompleted(app.agent(), arena, malformed_registered);
    try std.testing.expectEqualStrings(
        "● Completed\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "tool call\x1b[0m",
        malformed_completed,
    );
    const malformed_denied = try app.describeToolActionDenied(app.agent(), arena, malformed_registered, "Denied");
    try std.testing.expectEqualStrings(
        "● Denied\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "tool call\x1b[0m",
        malformed_denied,
    );

    const malformed_unknown: ToolCall = .{
        .id = "malformed_unknown",
        .name = "mcp_unknown",
        .arguments_json = "{",
    };
    const malformed_unknown_completed = try app.describeToolActionCompleted(app.agent(), arena, malformed_unknown);
    try std.testing.expect(std.mem.find(u8, malformed_unknown_completed, "mcp_unknown") != null);

    const historical_memory: ToolCall = .{
        .id = "historical_memory",
        .name = "memory",
        .arguments_json = "{\"action\":\"list\"}",
    };
    const historical_memory_completed = try app.describeToolActionCompleted(app.agent(), arena, historical_memory);
    try std.testing.expectEqualStrings("● Used\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "memory\x1b[0m", historical_memory_completed);

    // An MCP tool's line names it in words, by the names its catalog gives,
    // whatever its alias spells, and in every state.
    const mcp_call: ToolCall = .{ .id = "mcp", .name = "mcp_lookup", .arguments_json = "{}" };
    app.mcp_tool_name = .{ .server = "fixture", .tool = "lookup" };
    try std.testing.expectEqualStrings("● Using\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture to lookup\x1b[0m", try app.describeToolAction(app.agent(), arena, mcp_call));
    try std.testing.expectEqualStrings("● Used\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture to lookup\x1b[0m", try app.describeToolActionCompleted(app.agent(), arena, mcp_call));
    const ended = [_]struct { label: []const u8, line: []const u8 }{
        .{ .label = "Failed", .line = "● Couldn't use\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture to lookup\x1b[0m" },
        .{ .label = "Cancelled", .line = "● Cancelled using\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture to lookup\x1b[0m" },
        .{ .label = "Denied", .line = "● Didn't use\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture to lookup · denied\x1b[0m" },
        .{ .label = "Safety caution", .line = "● Didn't use\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture to lookup · safety caution\x1b[0m" },
    };
    for (ended) |case| try std.testing.expectEqualStrings(case.line, try app.describeToolActionDenied(app.agent(), arena, mcp_call, case.label));

    // With no names, the alias names the tool when it can be no other one,
    // and a name that is no alias stays as it is.
    app.mcp_tool_name = null;
    const guessed: ToolCall = .{ .id = "guessed", .name = "mcp_fixture_echo", .arguments_json = "{}" };
    try std.testing.expectEqualStrings("● Used\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture to echo\x1b[0m", try app.describeToolActionCompleted(app.agent(), arena, guessed));
    const unsure: ToolCall = .{ .id = "unsure", .name = "mcp_my_srv_echo", .arguments_json = "{}" };
    try std.testing.expectEqualStrings("● Didn't use\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "an MCP tool · denied\x1b[0m", try app.describeToolActionDenied(app.agent(), arena, unsure, "Denied"));
    const mcp_action = try app.describeToolActionCompleted(app.agent(), arena, mcp_call);
    try std.testing.expectEqualStrings("● Used\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "mcp_lookup\x1b[0m", mcp_action);

    app.mcp_has_tool_calls = 0;
    const builtin_advertised = [_][]const u8{"shell"};
    _ = try Runtime(FakeApp).describeToolAction(&app, (&app).agent(), arena, run_call, null, .completed, null, &builtin_advertised, &test_ignored_list_entries, 100, 40, 120, 2048, 2, test_gateway_chat_url);
    try std.testing.expectEqual(@as(usize, 0), app.mcp_has_tool_calls);
}

test "app agent runtime formats registered tool labels from context registry" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    app.tool_registry = custom_tool_registry;

    const call: ToolCall = .{
        .id = "custom",
        .name = "custom_registered_tool",
        .arguments_json = "{\"name\":\"registry value\"}",
    };
    const active = try app.describeToolAction(app.agent(), arena, call);
    try std.testing.expect(std.mem.find(u8, active, "Custom running") != null);
    try std.testing.expect(std.mem.find(u8, active, "registry value") != null);

    const completed = try app.describeToolActionCompleted(app.agent(), arena, call);
    try std.testing.expect(std.mem.find(u8, completed, "Custom ran") != null);
    try std.testing.expect(std.mem.find(u8, completed, "registry value") != null);
}

test "a toolbox run of a built-in tool reads as a direct call of it in every state" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    app.tool_registry = test_builtin_tools.registry;

    const cases = [_]struct { name: []const u8, arguments: []const u8, active: []const u8, completed: []const u8, value: []const u8 }{
        .{ .name = "web_fetch", .arguments = "{\"url\":\"https://example.com/page\"}", .active = "Fetching", .completed = "Fetched", .value = "https://example.com/page" },
        .{ .name = "web_search", .arguments = "{\"query\":\"zig release notes\"}", .active = "Searching", .completed = "Searched", .value = "zig release notes" },
        .{ .name = "read_file", .arguments = "{\"path\":\"notes.txt\"}", .active = "Reading", .completed = "Read", .value = "notes.txt" },
        .{ .name = "glob_files", .arguments = "{\"pattern\":\"*.md\"}", .active = "Matching", .completed = "Matched", .value = "*.md" },
        .{ .name = "shell", .arguments = "{\"action\":\"run\",\"command\":\"zig build\"}", .active = "Running", .completed = "Ran", .value = "build" },
    };
    for (cases) |case| {
        const direct: ToolCall = .{ .id = "direct", .name = case.name, .arguments_json = case.arguments };
        const run: ToolCall = .{
            .id = "run",
            .name = "toolbox",
            .arguments_json = try arena.print("{{\"run\":\"{s}\",\"arguments\":{s}}}", .{ case.name, case.arguments }),
        };
        const active = try app.describeToolAction(app.agent(), arena, run);
        try std.testing.expectEqualStrings(try app.describeToolAction(app.agent(), arena, direct), active);
        try std.testing.expect(std.mem.startsWith(u8, active, try arena.print("● {s}\x1b[0m", .{case.active})));
        try std.testing.expect(std.mem.find(u8, active, case.value) != null);
        const completed = try app.describeToolActionCompleted(app.agent(), arena, run);
        try std.testing.expectEqualStrings(try app.describeToolActionCompleted(app.agent(), arena, direct), completed);
        try std.testing.expect(std.mem.startsWith(u8, completed, try arena.print("● {s}\x1b[0m", .{case.completed})));
        for ([_][]const u8{ "Failed", "Denied", "Cancelled" }) |label| {
            const stopped = try app.describeToolActionDenied(app.agent(), arena, run, label);
            try std.testing.expectEqualStrings(try app.describeToolActionDenied(app.agent(), arena, direct, label), stopped);
            try std.testing.expect(std.mem.find(u8, stopped, case.value) != null);
        }
    }

    // An MCP tool's run reads as a direct call of it already, and a name fx
    // doesn't hold keeps toolbox's own row, which names it.
    const mcp: ToolCall = .{ .id = "mcp", .name = "toolbox", .arguments_json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{}}" };
    try std.testing.expectEqualStrings("● Using\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture to echo\x1b[0m", try app.describeToolAction(app.agent(), arena, mcp));
    try std.testing.expectEqualStrings("● Used\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture to echo\x1b[0m", try app.describeToolActionCompleted(app.agent(), arena, mcp));
    try std.testing.expectEqualStrings("● Couldn't use\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture to echo\x1b[0m", try app.describeToolActionDenied(app.agent(), arena, mcp, "Failed"));
    const list: ToolCall = .{ .id = "list", .name = "toolbox", .arguments_json = "{\"search\":\"\",\"server\":\"slack\"}" };
    try std.testing.expectEqualStrings("● Cancelled listing\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Slack tools\x1b[0m", try app.describeToolActionDenied(app.agent(), arena, list, "Cancelled"));
    const open: ToolCall = .{ .id = "open", .name = "toolbox", .arguments_json = "{\"open\":\"mcp_fixture_echo\"}" };
    try std.testing.expectEqualStrings("● Loaded\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "Fixture echo tool\x1b[0m", try app.describeToolActionCompleted(app.agent(), arena, open));
    const unknown: ToolCall = .{ .id = "unknown", .name = "toolbox", .arguments_json = "{\"run\":\"no_such_tool\",\"arguments\":{}}" };
    try std.testing.expectEqualStrings("● Running\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "no_such_tool\x1b[0m", try app.describeToolAction(app.agent(), arena, unknown));
    try std.testing.expectEqualStrings("● Failed\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "no_such_tool\x1b[0m", try app.describeToolActionDenied(app.agent(), arena, unknown, "Failed"));
}

test "app agent runtime bounds a large multiline run command activity" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = try FakeApp.init(alloc);
    defer app.deinit();

    const arguments_json = "{\"action\":\"run\",\"command\":\"" ++ text_utils.repeat("x\\n", 20_000) ++ "\"}";
    const label = try app.describeToolAction(app.agent(), arena, .{
        .id = "large_command",
        .name = "shell",
        .arguments_json = arguments_json,
    });

    // The command keeps its 120-byte bound; the rest is the label and the
    // escapes that color the command's first word over the tool text.
    const theme = shared_theme.fx_dark;
    const decoration = "● Running\x1b[0m ".len + 2 * theme.tool_stdout_style.len + theme.syntax.function_style.len + "\x1b[39m\x1b[0m".len;
    try std.testing.expect(label.len <= decoration + 120);
    try std.testing.expect(std.mem.findScalar(u8, label, '\n') == null);
    try std.testing.expect(std.mem.find(u8, label, "...") != null);
}

test "native web_search labels preserve bounded query and domain filters" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = try FakeApp.init(alloc);
    defer app.deinit();

    const call: ToolCall = .{
        .id = "web_search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current Zig release\",\"allowed_domains\":[\"ziglang.org\",\"github.com\"]}",
    };
    const active = try app.describeToolAction(app.agent(), arena, call);
    try std.testing.expect(std.mem.find(u8, active, "Searching") != null);
    try std.testing.expect(std.mem.find(u8, active, "current Zig release") != null);
    try std.testing.expect(std.mem.find(u8, active, "allowed: ziglang.org, github.com") != null);

    const completed = try app.describeToolActionCompleted(app.agent(), arena, call);
    try std.testing.expect(std.mem.find(u8, completed, "Searched") != null);
    try std.testing.expect(std.mem.find(u8, completed, "current Zig release") != null);
}

test "provider search labels use search wording and generic fallback" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = try FakeApp.init(alloc);
    defer app.deinit();

    const call: ToolCall = .{
        .id = "provider_search",
        .name = "parallel_search",
        .arguments_json = "{}",
        .provenance = .provider_executed,
    };
    const active = try app.describeToolAction(app.agent(), arena, call);
    try std.testing.expect(std.mem.find(u8, active, "Searching") != null);
    try std.testing.expect(std.mem.find(u8, active, "web") != null);

    const completed = try app.describeToolActionCompleted(app.agent(), arena, call);
    try std.testing.expect(std.mem.find(u8, completed, "Searched") != null);
    try std.testing.expect(std.mem.find(u8, completed, "web") != null);
}

test "subagent labels show named request and reply" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = try FakeApp.init(alloc);
    defer app.deinit();

    const subagent_call: ToolCall = .{
        .id = "subagent",
        .name = "subagent",
        .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check replay\"}}",
    };

    const active = try app.describeToolAction(app.agent(), arena, subagent_call);
    try std.testing.expectEqualStrings("● reviewer working\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "· Check replay\x1b[0m", active);

    const completed = try app.describeToolActionCompleted(app.agent(), arena, subagent_call);
    try std.testing.expectEqualStrings("● sent to reviewer\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "· Check replay\x1b[0m", completed);
}

test "app agent runtime refreshes enabled project context through registry" {
    const alloc = std.testing.allocator;
    refresh_gather_calls = 0;
    var app = RefreshContextApp{
        .alloc = alloc,
        .context_enabled = true,
        .context_registry = fresh_context_registry,
        .main_agent = .{ .context_snapshot = try makeTestContextSnapshot(alloc, "test.stale_context", "stale context") },
    };
    defer app.deinit();

    try Runtime(RefreshContextApp).refreshProjectContext(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), refresh_gather_calls);
    const contribution = app.agent().context_snapshot.contribution orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("test.fresh_context", contribution.provider_id);
    try std.testing.expectEqualStrings("fresh:/tmp/workspace", contribution.content);
    try std.testing.expectEqualStrings("fresh context notice", app.context_notices.items);
    try std.testing.expectEqual(types.NoticeTone.warning, app.context_notice_tone.?);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, app.context_notice_visibility.?);
}

test "app agent runtime gathers project context for a report turn only when it has none" {
    const alloc = std.testing.allocator;
    refresh_gather_calls = 0;
    var app = RefreshContextApp{
        .alloc = alloc,
        .context_enabled = true,
        .context_registry = fresh_context_registry,
        .main_agent = .{ .context_snapshot = try makeTestContextSnapshot(alloc, "test.kept_context", "kept context") },
    };
    defer app.deinit();

    // A running session keeps the instructions of its last user turn.
    try Runtime(RefreshContextApp).ensureProjectContext(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), refresh_gather_calls);
    const kept = app.agent().context_snapshot.contribution orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("kept context", kept.content);

    // A new process has none yet, so the turn gathers them.
    app.agent().context_snapshot.deinit(alloc);
    try Runtime(RefreshContextApp).ensureProjectContext(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), refresh_gather_calls);
    const gathered = app.agent().context_snapshot.contribution orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("fresh:/tmp/workspace", gathered.content);
}

const TestHostWorkspace = struct {
    pub fn workspaceAvailable() i32 {
        return 1;
    }

    pub fn workspaceInfo(out_ptr: [*]u8, out_cap: usize) i32 {
        const json = "{\"version\":1,\"root\":\"/workspace\",\"cwd\":\"/workspace\",\"home\":\"/home/visitor\",\"git\":false,\"ephemeral\":true,\"permission\":\"allow-sandboxed\"}";
        if (json.len > out_cap) return -3;
        @memcpy(out_ptr[0..json.len], json);
        return json.len;
    }
};

test "app agent runtime turn workspace prefers the host workspace root" {
    const alloc = std.testing.allocator;
    var app = RefreshContextApp{
        .alloc = alloc,
        .workspace_root = "/",
        .context_enabled = true,
        .context_registry = fresh_context_registry,
        .main_agent = .{ .context_snapshot = .{} },
    };
    defer app.deinit();

    const local = Runtime(RefreshContextApp).turnWorkspace(&app);
    try std.testing.expectEqualStrings("/", local.root);
    try std.testing.expect(local.access_scope == null);

    app.host_info = try js_host_workspace.Adapter(TestHostWorkspace).loadInfo(alloc);
    const hosted = Runtime(RefreshContextApp).turnWorkspace(&app);
    try std.testing.expectEqualStrings("/workspace", hosted.root);
    const scope = hosted.access_scope orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("/workspace", scope.primary_directory);
    try std.testing.expectEqual(@as(usize, 0), scope.additional_directories.len);
}

test "app agent runtime gathers project context from the host workspace root" {
    const alloc = std.testing.allocator;
    refresh_gather_calls = 0;
    var app = RefreshContextApp{
        .alloc = alloc,
        .workspace_root = "/",
        .context_enabled = true,
        .context_registry = fresh_context_registry,
        .host_info = try js_host_workspace.Adapter(TestHostWorkspace).loadInfo(alloc),
        .main_agent = .{ .context_snapshot = .{} },
    };
    defer app.deinit();

    try Runtime(RefreshContextApp).refreshProjectContext(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), refresh_gather_calls);
    const contribution = app.agent().context_snapshot.contribution orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("fresh:/workspace", contribution.content);
}

test "app agent runtime clears disabled project context without gathering" {
    const alloc = std.testing.allocator;
    refresh_gather_calls = 0;
    var app = RefreshContextApp{
        .alloc = alloc,
        .context_enabled = false,
        .context_registry = fresh_context_registry,
        .main_agent = .{ .context_snapshot = try makeTestContextSnapshot(alloc, "test.stale_context", "stale context") },
    };
    defer app.deinit();

    try Runtime(RefreshContextApp).refreshProjectContext(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 0), refresh_gather_calls);
    try std.testing.expect(app.agent().context_snapshot.contribution == null);
}

test "app agent runtime propagates project context gathering failures" {
    const alloc = std.testing.allocator;
    const errors = [_]context_contract.ProviderError{
        error.OutOfMemory,
        error.NoSpaceLeft,
        error.WriteFailed,
    };
    for (errors) |expected_error| {
        refresh_gather_calls = 0;
        refresh_gather_error = expected_error;
        var app = RefreshContextApp{
            .alloc = alloc,
            .context_enabled = true,
            .context_registry = failing_context_registry,
            .main_agent = .{ .context_snapshot = try makeTestContextSnapshot(alloc, "test.stale_context", "stale context") },
        };
        defer app.deinit();

        try std.testing.expectError(
            expected_error,
            Runtime(RefreshContextApp).refreshProjectContext(&app, (&app).agent()),
        );

        try std.testing.expectEqual(@as(usize, 1), refresh_gather_calls);
        try std.testing.expect(app.agent().context_snapshot.contribution == null);
    }
}

test "a mail turn whose project instructions cannot be read goes on with a notice that names the error" {
    const alloc = std.testing.allocator;
    refresh_gather_calls = 0;
    refresh_gather_error = error.NoSpaceLeft;
    var app = RefreshContextApp{
        .alloc = alloc,
        .context_enabled = true,
        .context_registry = failing_context_registry,
        .main_agent = .{ .context_snapshot = .{} },
    };
    defer app.deinit();

    Runtime(RefreshContextApp).ensureProjectContextForMail(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), refresh_gather_calls);
    try std.testing.expect(app.agent().context_snapshot.contribution == null);
    try std.testing.expectEqual(@as(?types.NoticeTone, .neutral), app.context_notice_tone);
    try std.testing.expect(std.mem.find(u8, app.context_notices.items, "could not read the project instructions") != null);
    try std.testing.expect(std.mem.find(u8, app.context_notices.items, "NoSpaceLeft") != null);
}

test "app agent runtime appends static and transient context through configured registry" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(arena);
    app.permission_engine.mode = .auto;

    try Runtime(FakeApp).appendStaticContextMessage(&app, (&app).agent(), arena, &messages);
    try Runtime(FakeApp).appendTransientRuntimeContextMessage(&app, (&app).agent(), arena, app.provider_selection.selection().model, &messages);

    try std.testing.expectEqual(@as(usize, 2), messages.items.len);
    try std.testing.expectEqual(types.ChatRole.system, messages.items[0].role);
    try std.testing.expectEqualStrings("provider static:project context", messages.items[0].content.?);
    try std.testing.expectEqualStrings("provider transient:/tmp/workspace:auto", messages.items[1].content.?);
}

test "app agent runtime prefers active queued project context snapshot" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var queued_snapshot = try makeTestContextSnapshot(alloc, "test.queued_context", "queued project context");
    defer queued_snapshot.deinit(alloc);
    app.agent().worker.active_context_snapshot = &queued_snapshot;
    defer app.agent().worker.active_context_snapshot = null;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(arena);

    try Runtime(FakeApp).appendStaticContextMessage(&app, (&app).agent(), arena, &messages);

    try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    try std.testing.expectEqualStrings("provider static:queued project context", messages.items[0].content.?);
}

/// A prompt the user typed.
fn makeQueuedPrompt(alloc: Allocator) !worker_runtime.QueuedPrompt {
    return .{
        .author = .user,
        .prompt = try alloc.dupe(u8, "draft an issue"),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "api-key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    };
}

test "manual compaction worker call commits a checkpoint without a continuation" {
    const Gateway = struct {
        request_count: usize = 0,
        saw_no_tools: bool = false,
        observed_model: ?[]const u8 = null,

        fn stream(
            raw: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) !agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.request_count += 1;
            self.observed_model = request.model;
            self.saw_no_tools = request.tools.advertised_names.len == 0 and
                request.tools.advertised_functions.len == 0 and
                request.tools.additional_functions.len == 0 and
                request.tools.selected_dynamic.len == 0 and
                request.tool_choice == .none;
            try request.admission.admit();
            request.delivery.markPossiblySent();
            const response = "Continue after manual compaction with the user's constraints intact.";
            request.events.emit(.{ .content_delta = response });
            return .{ .completed = .{ .completion = .{
                .content = response,
                .finish_reason = .stop,
            } } };
        }
    };

    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var gateway = Gateway{};
    var provider = testAgentStreamProvider(Gateway.stream);
    provider.context = &gateway;
    app.agent_stream_provider = provider;

    var job = worker_runtime.ContextCompactionTask{
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "api-key"),
        .credential_source = .ai_gateway_api_key,
        .history = try alloc.alloc(types.HistoryTurn, 2),
    };
    defer worker_runtime.freeContextCompactionTask(alloc, job);
    // A tool call leaves work to summarize, so the model is asked.
    const calls = [_]types.ToolCall{.{ .id = "read-1", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" }};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("read-1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("notes"),
        .output_bytes = 5,
        .stored_output_bytes = 5,
    }};
    const steps = [_]types.ToolExecutionStep{.{ .tool_calls = @constCast(&calls), .tool_results = @constCast(&results) }};
    job.history[0] = try types.dupeHistoryTurn(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("exact user request") },
        .assistant = @constCast("exact completed response\n" ++ text_utils.repeat("evidence ", 1_000)),
        .execution = .{ .tool_steps = @constCast(&steps) },
    } });
    job.history[1] = try types.dupeHistoryTurn(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("second user request") },
        .assistant = @constCast("second response"),
    } });
    for (job.history) |turn| try app.agent().session.appendHistoryEntry(alloc, turn);

    const Worker = struct {
        returned: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        failure: ?anyerror = null,

        fn run(self: *@This(), target: *FakeApp, task: worker_runtime.ContextCompactionTask) void {
            Runtime(FakeApp).processContextCompaction(target, target.agent(), task, 1, null) catch |err| {
                self.failure = err;
            };
            // A worker that returns without an event wakes the wait for one.
            const runtime = &target.agent().worker;
            runtime.worker_mutex.lockUncancelable(io_mod.getIo());
            defer runtime.worker_mutex.unlock(io_mod.getIo());
            self.returned.store(true, .release);
            runtime.worker_cond.broadcast(io_mod.getIo());
        }

        fn commit(raw: *anyopaque, event: worker_runtime.ContextCompaction) !void {
            const target: *FakeApp = @ptrCast(@alignCast(raw));
            try app_session_runtime.Runtime(FakeApp).commitContextCompaction(target, target.agent(), event.summary, event.active_prefix, event.retained_from);
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, &app, job });
    var joined = false;
    defer if (!joined) {
        app.agent().worker.requestShutdown();
        thread.join();
    };
    var events: std.ArrayList(worker_runtime.WorkerEvent) = .empty;
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    // The worker broadcasts its condition when it pushes an event
    // (`pushOwnedEvent`) and when it returns without one.
    {
        const runtime = &app.agent().worker;
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } };
        runtime.worker_mutex.lockUncancelable(io_mod.getIo());
        defer runtime.worker_mutex.unlock(io_mod.getIo());
        const EventOrReturn = struct {
            runtime: *const worker_runtime.WorkerRuntime,
            worker: *const Worker,
            pub fn done(ready: @This()) bool {
                return ready.runtime.worker_events.pending().len > 0 or ready.worker.returned.load(.acquire);
            }
        };
        const woke = cond_wait.waitUntil(io_mod.getIo(), &runtime.worker_cond, &runtime.worker_mutex, timeout, EventOrReturn{ .runtime = runtime, .worker = &worker }) catch false;
        if (!woke) return error.TestExpectedCompactionEvent;
    }
    var batch = app.agent().worker.takeEvents();
    defer batch.deinit(std.heap.c_allocator);
    try events.appendSlice(std.heap.c_allocator, batch.items);
    if (events.items.len == 0) if (worker.failure) |err| return err;
    try std.testing.expect(events.items.len > 0 and events.items[0] == .context_compaction);
    try std.testing.expect(!worker.returned.load(.acquire));
    const pending_activity = app.agent().worker.compactionActivitySnapshot();
    try std.testing.expectEqual(compaction_activity.Stage.publication, pending_activity.operation.?.phase.running);
    try std.testing.expectEqual(@as(usize, 2), app.agent().session.historyLen());
    app.agent().worker.resolveContextCompaction(std.heap.c_allocator, events.items[0].context_compaction.*, &app, Worker.commit);
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 2), app.agent().session.historyLen());
    var tail_events = app.agent().worker.takeEvents();
    defer tail_events.deinit(std.heap.c_allocator);
    try events.appendSlice(std.heap.c_allocator, tail_events.items);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_count);
    try std.testing.expect(gateway.saw_no_tools);
    try std.testing.expectEqualStrings("test-model", gateway.observed_model.?);
    // The commit, then the line that tells the user the context was compacted.
    try std.testing.expectEqual(@as(usize, 2), events.items.len);
    try std.testing.expect(events.items[0] == .context_compaction);
    try std.testing.expect(events.items[0].context_compaction.active_prefix == null);
    const done = events.items[1].semantic_notice;
    try std.testing.expectEqualStrings("", done.topic);
    try std.testing.expectEqual(types.NoticeTone.success, done.tone);
    try std.testing.expect(std.mem.startsWith(u8, done.body, "Context compacted ("));
    try std.testing.expect(std.mem.endsWith(u8, done.body, "s)"));

    const completed_activity = app.agent().worker.compactionActivitySnapshot();
    try std.testing.expectEqual(pending_activity.operation.?.id, completed_activity.operation.?.id);
    try std.testing.expectEqual(compaction_activity.Outcome.succeeded, completed_activity.operation.?.phase.terminal.outcome);
    try std.testing.expect(completed_activity.revision > pending_activity.revision);
    app.agent().worker.finishProcessing();
    try std.testing.expectEqualDeep(completed_activity, app.agent().worker.compactionActivitySnapshot());

    // The oldest turn is compacted: its user message is kept word for word,
    // and the newest turn stays unchanged after the checkpoint.
    const checkpoint = events.items[0].context_compaction.summary;
    try std.testing.expectEqual(@as(usize, 1), checkpoint.removed_turn_count);
    const model_text = (try session_runtime.formatCompactedContinuationMessage(alloc, checkpoint.summary));
    defer alloc.free(model_text);
    try std.testing.expect(std.mem.find(u8, model_text, "User 1:\nexact user request\n") != null);
    try std.testing.expect(std.mem.find(u8, model_text, "Continue after manual compaction") != null);
    try std.testing.expect(std.mem.find(u8, model_text, "second user request") == null);
}

test "TUI manual compaction records attributed usage in the session ledger once and skips failed retries" {
    const session_adapter = @import("../session/session_adapter.zig");
    const compact_usage: types.Usage = .{
        .input_tokens = 3_200,
        .output_tokens = 180,
        .cache_read_tokens = 2_000,
    };
    const Gateway = struct {
        request_count: usize = 0,
        usage: types.Usage,

        fn stream(
            raw: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) !agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.request_count += 1;
            if (self.request_count == 1) {
                return .{ .failed = .{
                    .kind = .unauthorized,
                    .http_status = .unauthorized,
                    .renews_credential_on_replay = true,
                    .ownership = .borrowed,
                } };
            }
            const response = "Summarized manual compaction notes.";
            request.events.emit(.{ .content_delta = response });
            return .{ .completed = .{ .completion = .{
                .content = response,
                .finish_reason = .stop,
                .generation_id = "gen_tui_compact",
                .usage = self.usage,
            }, .ownership = .borrowed } };
        }
    };

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    defer app.agent().session_persistence.deinit(alloc);
    _ = try app.agent().session_persistence.adoptStore(alloc, try session_adapter.Store.open(alloc, home));
    var seed_model = "test-model".*;
    app.agent().session_persistence.v2 = try session_adapter.Session.create(alloc, app.agent().session_persistence.v2_store.?, home, .app, .{
        .preferences = .{ .model = &seed_model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });

    var gateway: Gateway = .{ .usage = compact_usage };
    var provider = testAgentStreamProvider(Gateway.stream);
    provider.context = &gateway;
    app.agent_stream_provider = provider;

    var job = worker_runtime.ContextCompactionTask{
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "api-key"),
        .credential_source = .ai_gateway_api_key,
        .history = try alloc.alloc(types.HistoryTurn, 2),
    };
    defer worker_runtime.freeContextCompactionTask(alloc, job);
    const calls = [_]types.ToolCall{.{ .id = "read-1", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" }};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("read-1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("notes"),
        .output_handle = @constCast("tool-results/read-1.txt"),
        .output_bytes = 5,
        .stored_output_bytes = 5,
    }};
    const steps = [_]types.ToolExecutionStep{.{ .tool_calls = @constCast(&calls), .tool_results = @constCast(&results) }};
    job.history[0] = try types.dupeHistoryTurn(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("exact user request") },
        .assistant = @constCast("exact completed response\n" ++ text_utils.repeat("evidence ", 1_000)),
        .execution = .{ .tool_steps = @constCast(&steps) },
    } });
    job.history[1] = try types.dupeHistoryTurn(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("second user request") },
        .assistant = @constCast("second response"),
    } });
    for (job.history) |turn| {
        try app.agent().session.appendHistoryEntry(alloc, turn);
        try app.agent().session_persistence.v2.?.commitTurn(turn, types.ConversationLanguage.default());
    }

    const Worker = struct {
        returned: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This(), target: *FakeApp, task: worker_runtime.ContextCompactionTask) void {
            Runtime(FakeApp).processContextCompaction(target, target.agent(), task, 1, null) catch |err| {
                self.failure = err;
            };
            const runtime = &target.agent().worker;
            runtime.worker_mutex.lockUncancelable(io_mod.getIo());
            defer runtime.worker_mutex.unlock(io_mod.getIo());
            self.returned.store(true, .release);
            runtime.worker_cond.broadcast(io_mod.getIo());
        }

        fn commit(raw: *anyopaque, event: worker_runtime.ContextCompaction) !void {
            const target: *FakeApp = @ptrCast(@alignCast(raw));
            try app_session_runtime.Runtime(FakeApp).commitContextCompaction(target, target.agent(), event.summary, event.active_prefix, event.retained_from);
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, &app, job });
    var joined = false;
    defer if (!joined) {
        app.agent().worker.requestShutdown();
        thread.join();
    };
    {
        const runtime = &app.agent().worker;
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } };
        runtime.worker_mutex.lockUncancelable(io_mod.getIo());
        defer runtime.worker_mutex.unlock(io_mod.getIo());
        const EventOrReturn = struct {
            runtime: *const worker_runtime.WorkerRuntime,
            worker: *const Worker,
            pub fn done(ready: @This()) bool {
                return ready.runtime.worker_events.pending().len > 0 or ready.worker.returned.load(.acquire);
            }
        };
        const woke = cond_wait.waitUntil(io_mod.getIo(), &runtime.worker_cond, &runtime.worker_mutex, timeout, EventOrReturn{ .runtime = runtime, .worker = &worker }) catch false;
        if (!woke) return error.TestExpectedCompactionEvent;
    }
    var events = app.agent().worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    if (events.items.len == 0) if (worker.failure) |err| return err;
    try std.testing.expect(events.items.len > 0 and events.items[0] == .context_compaction);
    app.agent().worker.resolveContextCompaction(std.heap.c_allocator, events.items[0].context_compaction.*, &app, Worker.commit);
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    var tail_events = app.agent().worker.takeEvents();
    defer tail_events.deinit(std.heap.c_allocator);
    defer for (tail_events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    app.agent().worker.finishProcessing();

    try std.testing.expectEqual(@as(usize, 2), gateway.request_count);
    const v2 = app.agent().session_persistence.v2.?;
    try std.testing.expectEqual(compact_usage, v2.usage orelse return error.TestExpectedUsage);
    const raw = (try v2.handle.state(arena)).usage orelse return error.TestExpectedUsage;
    const saved = try session_usage.decode(arena, raw);
    try std.testing.expect(saved == .ledger);
    const ledger = &saved.ledger;
    try std.testing.expectEqual(@as(usize, 1), ledger.rows().len);
    try std.testing.expectEqualStrings("gateway", ledger.rows()[0].provider());
    try std.testing.expectEqual(@as(?session_usage.Billing, .metered), ledger.rows()[0].billing);
    try std.testing.expectEqual(@as(u32, 1), ledger.total(0).requests);
    try std.testing.expectEqual(compact_usage, ledger.total(0).usage);
    try std.testing.expectEqual(@as(usize, 1), ledger.openRequests().len);
    try std.testing.expectEqualStrings("gen_tui_compact", ledger.openRequests()[0].requestId());
}

test "TUI manual /compact records a stopped confirmed price only with provider_usage on" {
    const experiments = @import("../config/experiments.zig");
    const session_adapter = @import("../session/session_adapter.zig");
    const debit = try session_usage.parseDecimal("0.012");
    const compact_usage: types.Usage = .{
        .input_tokens = 3_200,
        .output_tokens = 180,
        .cache_read_tokens = 2_000,
    };
    const stopped_receipt = session_usage.Receipt.init(
        compact_usage,
        .{ .reported = .{ .unit = .usd, .value = debit } },
        "gen_tui_compact_stop",
    );
    const Gateway = struct {
        request_count: usize = 0,
        stopped_receipt: session_usage.Receipt,

        fn stream(
            raw: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) !agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.request_count += 1;
            request.cancel_flag.store(true, .seq_cst);
            request.attempt_evidence.stopped_receipt = self.stopped_receipt;
            return error.Cancelled;
        }
    };

    const alloc = std.testing.allocator;
    defer experiments.forceForTest(.provider_usage, true);

    for ([_]bool{ true, false }) |provider_usage_on| {
        experiments.forceForTest(.provider_usage, provider_usage_on);
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);

        var app = try FakeApp.init(alloc);
        defer app.deinit();
        defer app.agent().session_persistence.deinit(alloc);
        _ = try app.agent().session_persistence.adoptStore(alloc, try session_adapter.Store.open(alloc, home));
        var seed_model = "test-model".*;
        app.agent().session_persistence.v2 = try session_adapter.Session.create(alloc, app.agent().session_persistence.v2_store.?, home, .app, .{
            .preferences = .{ .model = &seed_model, .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });

        var gateway: Gateway = .{ .stopped_receipt = stopped_receipt };
        var provider = testAgentStreamProvider(Gateway.stream);
        provider.context = &gateway;
        app.agent_stream_provider = provider;

        var job = worker_runtime.ContextCompactionTask{
            .model = try alloc.dupe(u8, "test-model"),
            .api_key = try alloc.dupe(u8, "api-key"),
            .credential_source = .ai_gateway_api_key,
            .history = try alloc.alloc(types.HistoryTurn, 2),
        };
        defer worker_runtime.freeContextCompactionTask(alloc, job);
        const calls = [_]types.ToolCall{.{ .id = "read-1", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" }};
        const results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("read-1"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("notes"),
            .output_handle = @constCast("tool-results/read-1.txt"),
            .output_bytes = 5,
            .stored_output_bytes = 5,
        }};
        const steps = [_]types.ToolExecutionStep{.{ .tool_calls = @constCast(&calls), .tool_results = @constCast(&results) }};
        job.history[0] = try types.dupeHistoryTurn(alloc, .{ .assistant = .{
            .user = .{ .text = @constCast("exact user request") },
            .assistant = @constCast("exact completed response\n" ++ text_utils.repeat("evidence ", 1_000)),
            .execution = .{ .tool_steps = @constCast(&steps) },
        } });
        job.history[1] = try types.dupeHistoryTurn(alloc, .{ .assistant = .{
            .user = .{ .text = @constCast("second user request") },
            .assistant = @constCast("second response"),
        } });
        for (job.history) |turn| {
            try app.agent().session.appendHistoryEntry(alloc, turn);
            try app.agent().session_persistence.v2.?.commitTurn(turn, types.ConversationLanguage.default());
        }

        try Runtime(FakeApp).processContextCompaction(&app, app.agent(), job, 1, null);
        var events = app.agent().worker.takeEvents();
        defer events.deinit(std.heap.c_allocator);
        defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        app.agent().worker.finishProcessing();

        try std.testing.expectEqual(@as(usize, 1), gateway.request_count);
        const v2 = app.agent().session_persistence.v2.?;
        const raw = (try v2.handle.state(arena)).usage;
        if (provider_usage_on) {
            const saved = try session_usage.decode(arena, raw orelse return error.TestExpectedUsage);
            try std.testing.expect(saved == .ledger);
            const ledger = &saved.ledger;
            try std.testing.expectEqual(@as(usize, 1), ledger.rows().len);
            try std.testing.expectEqualStrings("gateway", ledger.rows()[0].provider());
            try std.testing.expectEqual(@as(?session_usage.Billing, .metered), ledger.rows()[0].billing);
            try std.testing.expectEqual(@as(u32, 1), ledger.total(0).requests);
            try std.testing.expectEqual(debit, ledger.total(0).usd.?);
            try std.testing.expectEqual(@as(usize, 1), ledger.openRequests().len);
            try std.testing.expectEqualStrings("gen_tui_compact_stop", ledger.openRequests()[0].requestId());
        } else {
            try std.testing.expect(raw == null);
            try std.testing.expect(v2.usage == null);
        }
    }
}

test "a manual compaction summarizes the one turn fx's summary kept with reasoning the route binds" {
    // Two small turns need no notes, so the summary may ask nothing; any
    // request it sends gets a plain answer.
    const Gateway = struct {
        fn stream(_: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) !agent_stream_provider.Result {
            try request.admission.admit();
            request.delivery.markPossiblySent();
            const response = "The kept turns, written out.";
            request.events.emit(.{ .content_delta = response });
            return .{ .completed = .{ .completion = .{ .content = response, .finish_reason = .stop } } };
        }
    };
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    app.agent_stream_provider = testAgentStreamProvider(Gateway.stream);

    // On Gemini, an older fx's summary kept one small turn Claude 4.6
    // signed. A compaction keeps the newest turns and compacts at least the
    // oldest, so with one turn it finds nothing to compact: only the repair
    // compacts it.
    var job = worker_runtime.ContextCompactionTask{
        .model = try alloc.dupe(u8, "google/gemini-3-flash"),
        .api_key = try alloc.dupe(u8, "api-key"),
        .credential_source = .ai_gateway_api_key,
        .history = try alloc.alloc(types.HistoryTurn, 2),
    };
    defer worker_runtime.freeContextCompactionTask(alloc, job);
    const signed: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-sonnet-4.6" }, .parts_json = "[]" };
    job.history[0] = try types.dupeHistoryTurn(alloc, .{ .compacted_summary = .{ .summary = @constCast("fx-compactor-v1\n{\"earlier\":\"e\"}"), .removed_turn_count = 1, .compaction_count = 1, .kept_turns = 1 } });
    job.history[1] = try types.dupeHistoryTurn(alloc, .{ .assistant = .{ .user = .{ .text = @constCast("kept request") }, .assistant = @constCast("kept reply"), .provider_replay = signed } });
    for (job.history) |turn| try app.agent().session.appendHistoryEntry(alloc, turn);

    const Worker = struct {
        /// Set under the worker's mutex, as the events it pushes are.
        returned: bool = false,
        failure: ?anyerror = null,

        fn run(self: *@This(), target: *FakeApp, task: worker_runtime.ContextCompactionTask) void {
            Runtime(FakeApp).processContextCompaction(target, target.agent(), task, 1, null) catch |err| {
                self.failure = err;
            };
            // A compaction with nothing to compact pushes no event: this
            // wakes the wait for one.
            const runtime = &target.agent().worker;
            runtime.worker_mutex.lockUncancelable(io_mod.getIo());
            defer runtime.worker_mutex.unlock(io_mod.getIo());
            self.returned = true;
            runtime.worker_cond.broadcast(io_mod.getIo());
        }

        fn commit(raw: *anyopaque, event: worker_runtime.ContextCompaction) !void {
            const target: *FakeApp = @ptrCast(@alignCast(raw));
            try app_session_runtime.Runtime(FakeApp).commitContextCompaction(target, target.agent(), event.summary, event.active_prefix, event.retained_from);
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, &app, job });
    var joined = false;
    defer if (!joined) {
        app.agent().worker.requestShutdown();
        thread.join();
    };
    var events: std.ArrayList(worker_runtime.WorkerEvent) = .empty;
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    // The worker broadcasts its condition when it pushes an event
    // (`pushOwnedEvent`) and when it returns without one.
    {
        const runtime = &app.agent().worker;
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } };
        runtime.worker_mutex.lockUncancelable(io_mod.getIo());
        defer runtime.worker_mutex.unlock(io_mod.getIo());
        const EventOrReturn = struct {
            runtime: *const worker_runtime.WorkerRuntime,
            worker: *const Worker,
            pub fn done(ready: @This()) bool {
                return ready.runtime.worker_events.pending().len > 0 or ready.worker.returned;
            }
        };
        const woke = cond_wait.waitUntil(io_mod.getIo(), &runtime.worker_cond, &runtime.worker_mutex, timeout, EventOrReturn{ .runtime = runtime, .worker = &worker }) catch false;
        if (!woke) return error.TestExpectedCompactionEvent;
    }
    var batch = app.agent().worker.takeEvents();
    defer batch.deinit(std.heap.c_allocator);
    try events.appendSlice(std.heap.c_allocator, batch.items);
    // Without the repair the window finds nothing to compact.
    if (events.items.len == 0) if (worker.failure) |err| return err;
    try std.testing.expect(events.items.len > 0 and events.items[0] == .context_compaction);
    app.agent().worker.resolveContextCompaction(std.heap.c_allocator, events.items[0].context_compaction.*, &app, Worker.commit);
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    // The kept turn goes into the new summary; no raw turn stays after it.
    try std.testing.expectEqual(@as(usize, 1), events.items[0].context_compaction.summary.removed_turn_count);
    try std.testing.expectEqual(@as(usize, 0), events.items[0].context_compaction.summary.kept_turns);
    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    app.agent().worker.finishProcessing();
}

test "app agent runtime processes a cancelled queued prompt" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    const job = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, job);

    try Runtime(FakeApp).processQueuedPrompt(&app, (&app).agent(), job, 1, null);

    try std.testing.expectEqual(@as(usize, 0), app.append_context_count);
    try std.testing.expectEqual(@as(usize, 1), app.snapshot_tools_count);

    var events = app.agent().worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);

    try std.testing.expectEqual(@as(usize, 2), events.items.len);
    try std.testing.expect(events.items[0] == .tool_lifecycle);
    try std.testing.expect(events.items[0].tool_lifecycle.turn_finished.turn_id != 0);
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.interrupted,
        events.items[0].tool_lifecycle.turn_finished.outcome,
    );
    try std.testing.expect(events.items[1] == .finish_prompt);
    try std.testing.expect(events.items[1].finish_prompt.turn == .interrupted);
}

test "the toolbox menu filters MCP tools by its own copy of the rules, which an allowlist reload during its MCP request cannot free" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    const configured = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_docs_*"),
        .pattern = @constCast("configured-deny"),
        .action = .deny,
    }};
    app.permission_engine.mode = .auto;
    app.permission_engine.rules = try types.dupePermissionRuleSet(alloc, .{ .rules = @constCast(&configured) });
    const reloaded = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_docs_*"),
        .pattern = @constCast("reloaded-allow"),
        .action = .allow,
    }};
    app.reload_rules = try types.dupePermissionRuleSet(alloc, .{ .rules = @constCast(&reloaded) });

    // The turn's first menu reads the tool names after the rules were copied.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const menu = try Runtime(FakeApp).toolboxMcpMenu(&app, (&app).agent(), arena_state.allocator());
    _ = menu.tools.?.read(arena_state.allocator(), &.{"docs"});

    try std.testing.expectEqual(@as(usize, 1), app.menu_tools_calls);
    try std.testing.expect(!app.read_live_rules);
    try std.testing.expect(!app.reload_found_authority_held);
    try std.testing.expectEqualStrings("configured-deny", app.read_rule_patterns.items);
    try std.testing.expectEqualStrings("reloaded-allow", app.permission_engine.rules.rules[0].pattern);
}

test "tool callbacks keep results but not permission snapshots in the turn arena" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    const call: ToolCall = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    var plain = testing_allocator.TurnArena.init();
    defer plain.deinit();
    const expected = try app.describeToolAction(app.agent(), plain.allocator(), call);
    _ = try app.validateToolCallTexts(app.agent(), plain.allocator(), call);

    const rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("unrelated"),
        .action = .deny,
    }};
    app.permission_engine.rules = try types.dupePermissionRuleSet(alloc, .{ .rules = @constCast(&rules) });
    var configured = testing_allocator.TurnArena.init();
    defer configured.deinit();
    const actual = try app.describeToolAction(app.agent(), configured.allocator(), call);
    _ = try app.validateToolCallTexts(app.agent(), configured.allocator(), call);
    try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expectEqual(plain.requested_bytes, configured.requested_bytes);
}

test "a main agent's tool call reads its own copy of the rules, which an allowlist reload during its MCP request cannot free" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    const configured = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_docs_*"),
        .pattern = @constCast("configured-deny"),
        .action = .deny,
    }};
    app.permission_engine.mode = .auto;
    app.permission_engine.rules = try types.dupePermissionRuleSet(alloc, .{ .rules = @constCast(&configured) });
    const reloaded = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_docs_*"),
        .pattern = @constCast("reloaded-allow"),
        .action = .allow,
    }};
    app.reload_rules = try types.dupePermissionRuleSet(alloc, .{ .rules = @constCast(&reloaded) });

    const execution = try app.executeToolCall(app.agent(), .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{ .id = "mcp-call", .name = "mcp_lookup", .arguments_json = "{}" },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{"mcp_lookup"},
        .agent_settings = .{ .max_tool_result_bytes = 2048 },
        .credential = .host_managed,
    });

    try std.testing.expectEqual(.success, execution.status);
    try std.testing.expect(app.reload_rules == null);
    try std.testing.expect(!app.read_live_rules);
    try std.testing.expect(!app.reload_found_authority_held);
    try std.testing.expectEqualStrings("configured-deny", app.read_rule_patterns.items);
    try std.testing.expectEqualStrings("reloaded-allow", app.permission_engine.rules.rules[0].pattern);
}

test "a subagent's toolbox menu lists only the MCP servers of its admission and filters their tools by its own mode and rules" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    // Main runs with full access, which reads no MCP rules, and knows two servers.
    app.permission_engine.mode = .yolo;
    var live_rules = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_docs_*"),
        .pattern = @constCast("live-deny"),
        .action = .deny,
    }};
    app.permission_engine.rules = .{ .rules = &live_rules };
    defer app.permission_engine.rules = .{};
    const host_servers = [_][]const u8{ "docs", "secrets" };
    app.mcp_servers = &host_servers;

    // The subagent was admitted in auto mode, with one server and a deny rule.
    var admission_rules = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_docs_*"),
        .pattern = @constCast("admitted-deny"),
        .action = .deny,
    }};
    var admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = "parent",
        .source_id = "parent",
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .auto,
        .rules = .{ .rules = &admission_rules },
    });
    var view_servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("docs") }};
    const view = mcp_access.View{
        .runtime_generation = 1,
        .owner_id = @constCast("child"),
        .parent_id = @constCast("parent"),
        .servers = &view_servers,
        .tools = &.{},
    };
    admission.mcp_view = view.clone(alloc) catch |err| {
        admission.deinit(alloc);
        return err;
    };
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child"),
        .admission = admission,
        .authority_resolver = undefined,
    };
    defer {
        app.main_agent.child_run.?.deinit(alloc);
        app.main_agent.child_run = null;
    }

    const menu = try Runtime(FakeApp).toolboxMcpMenu(&app, app.agent(), arena_state.allocator());
    // A first menu reads the tool names; a kept one never does.
    _ = menu.tools.?.read(arena_state.allocator(), menu.servers);

    try std.testing.expectEqual(@as(usize, 1), menu.servers.len);
    try std.testing.expectEqualStrings("docs", menu.servers[0]);
    try std.testing.expectEqualStrings("docs", app.menu_servers.items);
    try std.testing.expectEqualStrings("admitted-deny", app.read_rule_patterns.items);
}

test "a subagent's toolbox menu reads the mode chosen on its own screen under the authority lock" {
    const ScreenModeApp = struct {
        main_agent: struct {
            permission_mode: ?PermissionMode = null,
            child_run: ?agents.ChildRun = null,
        } = .{},
        permission_engine: permissions.PermissionEngine = .{},
        permission_state: struct {
            /// Stands for `setMode` on the UI thread: the full access it
            /// holds the lock to set lands before a reader takes the lock,
            /// and the ask it waits to set lands when the reader lets go.
            authority_mutex: struct {
                mode: *?PermissionMode = undefined,
                held: bool = false,

                pub fn lockUncancelable(self: *@This(), _: std.Io) void {
                    self.mode.* = .yolo;
                    self.held = true;
                }

                pub fn unlock(self: *@This(), _: std.Io) void {
                    self.held = false;
                    self.mode.* = .ask;
                }
            } = .{},
        } = .{},
        menu_rule_count: ?usize = null,
        menu_found_authority_held: bool = false,

        pub fn mcpServerNames(_: *@This(), _: Allocator) ![]const []const u8 {
            return &.{};
        }

        pub fn mcpMenuTools(self: *@This(), _: Allocator, _: []const []const u8, rules: types.PermissionRuleSet) []const toolbox.ServerTools {
            self.menu_rule_count = rules.rules.len;
            self.menu_found_authority_held = self.permission_state.authority_mutex.held;
            return &.{};
        }
    };

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var app: ScreenModeApp = .{};
    app.permission_state.authority_mutex.mode = &app.main_agent.permission_mode;

    var admission_rules = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_docs_*"),
        .pattern = @constCast("admitted-deny"),
        .action = .deny,
    }};
    var admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = "parent",
        .source_id = "parent",
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .auto,
        .rules = .{ .rules = &admission_rules },
    });
    const child_id = alloc.dupe(u8, "child") catch |err| {
        admission.deinit(alloc);
        return err;
    };
    app.main_agent.child_run = .{
        .child_id = child_id,
        .admission = admission,
        .authority_resolver = undefined,
    };
    defer app.main_agent.child_run.?.deinit(alloc);

    const menu = try Runtime(ScreenModeApp).toolboxMcpMenu(&app, &app.main_agent, arena_state.allocator());
    // A first menu reads the tool names under the rules taken above.
    _ = menu.tools.?.read(arena_state.allocator(), menu.servers);

    // Full access, set under the lock, reads no MCP rules.
    try std.testing.expectEqual(@as(?usize, 0), app.menu_rule_count);
    try std.testing.expect(!app.menu_found_authority_held);
    try std.testing.expect(!app.permission_state.authority_mutex.held);
}

test "app direct ask delivers semantic presentation through the runtime sink" {
    const Gateway = struct {
        fn stream(
            _: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) !agent_stream_provider.Result {
            try request.admission.admit();
            request.events.emit(.{ .content_delta = "Before table.\n" ++
                "| Name | Count |\n" ++
                "|------|------:|\n" ++
                "| api | 7 |\n" ++
                "After table.\n\n" ++
                "```zig\n" ++
                "const ready = true;\n" ++
                "```\n\n" ++
                "---\n" });
            return .{ .completed = .{ .completion = .{ .content = "", .finish_reason = .stop } } };
        }
    };

    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    const job = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, job);

    app.agent_stream_provider = testAgentStreamProvider(Gateway.stream);

    try Runtime(FakeApp).processQueuedPrompt(&app, (&app).agent(), job, 1, null);

    var events = app.agent().worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);

    var table_count: usize = 0;
    var code_count: usize = 0;
    var rule_count: usize = 0;
    const SemanticEvent = enum { table, code_block, thematic_rule };
    var semantic_events: [3]SemanticEvent = undefined;
    var semantic_event_count: usize = 0;
    for (events.items) |event| switch (event) {
        .assistant_presentation => |presentation| switch (presentation) {
            .table => |table| {
                table_count += 1;
                semantic_events[semantic_event_count] = .table;
                semantic_event_count += 1;
                try std.testing.expectEqualStrings("api", table.rows[1].cells[0]);
            },
            .code_block => |block| {
                code_count += 1;
                semantic_events[semantic_event_count] = .code_block;
                semantic_event_count += 1;
                try std.testing.expectEqualStrings("zig", block.language);
                try std.testing.expectEqualStrings("const ready = true;\n", block.code);
            },
            .thematic_rule => {
                rule_count += 1;
                semantic_events[semantic_event_count] = .thematic_rule;
                semantic_event_count += 1;
            },
            .text, .attempt_start, .operational_text_shown, .cancelled_held_begin, .cancelled_held_end, .attempt_restart, .assistant_tail, .staged_assistant_tail => {},
        },
        else => {},
    };

    try std.testing.expectEqual(@as(usize, 1), table_count);
    try std.testing.expectEqual(@as(usize, 1), code_count);
    try std.testing.expectEqual(@as(usize, 1), rule_count);
    try std.testing.expectEqualSlices(
        SemanticEvent,
        &.{ .table, .code_block, .thematic_rule },
        semantic_events[0..semantic_event_count],
    );
}

test "app agent runtime clears active turn settings when queued prompt setup fails" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    app.fast_mode = false;
    app.agent().effort = types.ReasoningEffort.literal("low");
    app.agent().worker.agent_turn_settings = .{
        .fast_mode = false,
        .effort = types.ReasoningEffort.literal("low"),
    };
    app.snapshot_tools_error = error.TestExpectedEqual;

    var job = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, job);
    job.agent_settings = .{
        .fast_mode = true,
        .effort = types.ReasoningEffort.literal("high"),
    };
    job.permission_mode = .yolo;

    try std.testing.expectError(error.TestExpectedEqual, Runtime(FakeApp).processQueuedPrompt(&app, (&app).agent(), job, 1, null));
    try std.testing.expectEqual(
        @as(?PermissionMode, .yolo),
        app.snapshot_permission_mode,
    );

    const effective = app.agent().worker.effectiveAgentTurnSettings();
    try std.testing.expect(!effective.fast_mode);
    try std.testing.expectEqual(types.ReasoningEffort.literal("low"), effective.effort);
}

test "a subagent turn's tool projection uses its immutable admission permission rules" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    var live_rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("live-rule"),
        .action = .deny,
    }};
    app.permission_engine.rules = .{ .rules = &live_rules };
    defer app.permission_engine.rules = .{};

    var admission_rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("admitted-rule"),
        .action = .allow,
    }};
    const admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = "parent",
        .source_id = "parent",
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .auto,
        .rules = .{ .rules = &admission_rules },
    });
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child"),
        .admission = admission,
        .authority_resolver = undefined,
    };
    defer {
        app.main_agent.child_run.?.deinit(alloc);
        app.main_agent.child_run = null;
    }

    var replacement_rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("replacement-rule"),
        .action = .ask,
    }};
    var barrier = ProjectionBarrier{};
    app.snapshot_barrier = &barrier;
    app.snapshot_tools_error = error.TestExpectedEqual;
    const Project = struct {
        app: *FakeApp,
        barrier: *ProjectionBarrier,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            defer self.barrier.finish();
            // The job's own mode is main's; a subagent's turn ignores it.
            var projection = Runtime(FakeApp).turnToolProjection(self.app, (self.app).agent(), std.testing.allocator, .yolo) catch |err| {
                self.err = err;
                return;
            };
            projection.deinit(std.testing.allocator);
        }
    };
    var project = Project{ .app = &app, .barrier = &barrier };
    const projection_thread = try std.Thread.spawn(.{}, Project.run, .{&project});
    var joined = false;
    defer if (!joined) {
        barrier.release();
        projection_thread.join();
    };
    if (!barrier.awaitEntered(5_000)) {
        barrier.release();
        projection_thread.join();
        joined = true;
        return error.TestProjectionNotEntered;
    }
    app.permission_engine.rules = .{ .rules = &replacement_rules };
    barrier.release();
    projection_thread.join();
    joined = true;

    try std.testing.expectEqual(error.TestExpectedEqual, project.err.?);
    try std.testing.expectEqualStrings(
        "admitted-rule",
        app.snapshot_permission_rule_pattern orelse return error.TestExpectedEqual,
    );
}

test "subagent tool context uses immutable admission authority" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    var live_rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("live-rule"),
        .action = .deny,
    }};
    app.permission_engine.rules = .{ .rules = &live_rules };
    defer app.permission_engine.rules = .{};

    var admission_rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("admitted-rule"),
        .action = .allow,
    }};
    const admission_grants = [_]types.PermissionGrant{.{
        .shell_epoch = @import("../terminal/shell_snapshot.zig").processOwner().approvalEpoch(),
        .tool_name = @constCast("run_command"),
        .target_path = @constCast("/tmp/workspace::zig build"),
    }};
    var admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = "parent",
        .source_id = "parent",
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .auto,
        .rules = .{ .rules = &admission_rules },
        .grants = &admission_grants,
    });
    defer admission.deinit(alloc);

    const ctx = app.subagentToolContextForAdmission(app.agent(), admission);
    try std.testing.expectEqual(PermissionMode.auto, ctx.permission_mode);
    try std.testing.expectEqual(@as(usize, 1), ctx.permission_rules.rules.len);
    try std.testing.expectEqualStrings(
        "admitted-rule",
        ctx.permission_rules.rules[0].pattern,
    );
    try std.testing.expectEqual(@as(usize, 1), ctx.permission_grants.len);
    try std.testing.expectEqualStrings(
        "run_command",
        ctx.permission_grants[0].tool_name,
    );
}

test "a command's fx mcp call of a subagent in a run main started asks on the subagent's own worker, never the run's turn, and reviews with main's sign-in when the run has none" {
    const alloc = std.testing.allocator;
    const authority = @import("../subagent/authority.zig");
    const child_state = @import("../subagent/child_state.zig");
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    try seedLiveMcpAuthChildren(alloc, &parent);
    var host_state = LiveMcpAuthHost{ .mode = .auto };
    var resolver = authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{
            .context = &host_state,
            .resolve_fn = LiveMcpAuthHost.resolve,
            .parent_permission_mode_fn = LiveMcpAuthHost.parentMode,
        },
    };
    const admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .auto,
        .rules = .{},
    });
    // The run's turn is borrowed until the run finishes, which can come
    // before the command's call ends; only its address is read here.
    var turn: subagent_execution.TurnContext = undefined;
    var completion: agents.ChildRunCompletion = .{};
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child-work"),
        .admission = admission,
        .authority_resolver = &resolver,
        .work_id = try alloc.dupe(u8, "work-active"),
        .turn = &turn,
        .completion = &completion,
    };
    defer {
        app.main_agent.child_run.?.deinit(alloc);
        app.main_agent.child_run = null;
    }
    const ctx = try testToolContext(&app);
    // The run's own tool calls ask through its turn.
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&turn)), ctx.permission_prompter.?.context);
    try std.testing.expectEqualStrings("", ctx.api_key);

    try std.testing.expect(app.main_agent.worker.beginDirectProcessing(1));
    defer app.main_agent.worker.finishProcessing();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const built = try buildMcpCallContext(&app, arena_state.allocator(), ctx);
    const prompter = built.ctx.permission_prompter.?;
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(app.agent())), prompter.context);
    try std.testing.expect(prompter.person_answers);
    try std.testing.expect(prompter.retain_grant_fn != null);
    // The run shares main's provider, so it has no credential of its own.
    try std.testing.expectEqualStrings("api-key", built.ctx.api_key);
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, built.ctx.credential_source);
    try std.testing.expect(built.ctx.cancel_flag == null);
}

test "a command's fx mcp call of main reviews with main's sign-in and its account" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var credential = credentials.Credential{
        .token = try alloc.dupe(u8, "main-key"),
        .source = .ai_gateway_api_key,
        .account_id = try alloc.dupe(u8, "acct_main"),
    };
    defer credential.deinit(alloc);
    _ = app.auth.adoptCredential(alloc, &credential);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const built = try Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app));
    try std.testing.expect(built.child == null);
    try std.testing.expectEqualStrings("main-key", built.bridge.ctx.api_key);
    try std.testing.expectEqualStrings("acct_main", built.bridge.ctx.account_id orelse "");
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(app.agent())), built.bridge.ctx.permission_prompter.?.context);
}

test "a command's fx mcp call keeps its own copy of the turn's settings" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var slug = "azure".*;
    const order = [_][]const u8{&slug};
    var review_model = "openai/test-review-model".*;
    var ctx = try testToolContext(&app);
    ctx.agent_settings.provider_order = &order;
    ctx.agent_settings.provider_strict = true;
    ctx.agent_settings.review_model = &review_model;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const built = try Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), ctx);
    try std.testing.expect(built.child == null);
    // The app can change or free the turn's lists while the request runs.
    @memset(&slug, 'x');
    @memset(&review_model, 'x');
    try std.testing.expectEqualStrings("azure", built.bridge.ctx.agent_settings.provider_order[0]);
    try std.testing.expect(built.bridge.ctx.agent_settings.provider_strict);
    try std.testing.expectEqualStrings("openai/test-review-model", built.bridge.ctx.agent_settings.review_model);
}

test "a cancel during a child's expired Codex login refresh ends the child's run as a cancel" {
    const alloc = std.testing.allocator;
    const authority = @import("../subagent/authority.zig");
    const child_state = @import("../subagent/child_state.zig");
    const profile_paths = @import("../shared/profile_paths.zig");
    const stored_login_testing = @import("../auth/stored_login_testing.zig");
    const Host = struct {
        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(a, &.{}, &.{}, .{}, &.{});
        }
    };
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = ".fx/" ++ profile_paths.chatgpt_auth_file_name,
        .data = "{\"version\":1,\"access_token\":\"expired-access\",\"refresh_token\":\"saved-refresh\",\"expires_at_ms\":1,\"account_id\":\"acct_fixture\"}",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
    });
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var resolver = authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Host.resolve },
    };
    var admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = "parent",
        .source_id = "parent",
        .model = "gpt-5.4-mini",
        .effort = .auto,
        .permission_mode = .auto,
        .provider = .codex,
    });
    defer admission.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    const GatedRefresh = struct {
        cancel: *std.atomic.Value(bool),

        fn execute(raw: ?*anyopaque, _: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const gate = request.send_gate orelse return error.TestUnexpectedResult;
            self.cancel.store(true, .seq_cst);
            if (gate.cancelBeforeSend()) return error.Cancelled;
            return error.TestUnexpectedResult;
        }
    };
    var refresh: GatedRefresh = .{ .cancel = &cancel };
    app.auth.oauth_transport = .{ .context = &refresh, .execute_fn = GatedRefresh.execute };

    try std.testing.expectError(error.Cancelled, Runtime(FakeApp).prepareChildRunBase(
        &app,
        "cancelled-refresh-child",
        &resolver,
        "",
        admission,
        null,
        &cancel,
    ));
}

test "app agent runtime settles queued snapshot ownership when prompt admission fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "queued-snapshot.bin", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nqueued");
    }
    const snapshot_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "queued-snapshot.bin");
    defer alloc.free(snapshot_path);

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    app.snapshot_tools_error = error.TestExpectedEqual;
    defer app.agent().session_persistence.deinit(alloc);

    var job = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, job);
    job.images = try types.dupeImageAttachmentSlice(alloc, &.{.{
        .id = 1,
        .path = @constCast("/tmp/source.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = snapshot_path,
        .snapshot_sha256 = @constCast("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
    }});

    try std.testing.expectError(
        error.TestExpectedEqual,
        Runtime(FakeApp).processQueuedPrompt(&app, (&app).agent(), job, 1, null),
    );
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(std.testing.io, snapshot_path, .{}),
    );
}

test "app agent runtime discards every snapshot in a failed multi-image preflight" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var first = try tmp.dir.createFile(std.testing.io, "first.bin", .{});
        defer first.close(std.testing.io);
        try first.writeStreamingAll(std.testing.io, "first");
    }
    {
        var second = try tmp.dir.createFile(std.testing.io, "second.bin", .{});
        defer second.close(std.testing.io);
        try second.writeStreamingAll(std.testing.io, "second");
    }
    const first_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "first.bin");
    defer alloc.free(first_path);
    const second_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "second.bin");
    defer alloc.free(second_path);

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    app.snapshot_tools_error = error.TestExpectedEqual;
    var job = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, job);
    job.images = try types.dupeImageAttachmentSlice(alloc, &.{
        .{
            .id = 1,
            .path = @constCast("/tmp/first.png"),
            .media_type = @constCast("image/png"),
            .snapshot_path = first_path,
            .snapshot_sha256 = @constCast("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
        },
        .{
            .id = 2,
            .path = @constCast("/tmp/second.png"),
            .media_type = @constCast("image/png"),
            .snapshot_path = second_path,
            .snapshot_sha256 = @constCast("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
        },
    });

    try std.testing.expectError(
        error.TestExpectedEqual,
        Runtime(FakeApp).processQueuedPrompt(&app, (&app).agent(), job, 1, null),
    );
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(std.testing.io, first_path, .{}),
    );
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(std.testing.io, second_path, .{}),
    );
}

test "app agent runtime queued prompt config builds from the captured job, not stale live app state" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();

    app.fast_mode = false;
    app.agent().effort = types.ReasoningEffort.literal("low");
    app.agent().worker.agent_turn_settings = .{
        .max_tool_result_bytes = 1024,
        .first_call_tool_choice = .auto,
        .fast_mode = false,
        .effort = types.ReasoningEffort.literal("low"),
    };

    var job = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, job);
    job.agent_settings = .{
        .max_tool_result_bytes = 8192,
        .first_call_tool_choice = .none,
        .fast_mode = true,
        .effort = types.ReasoningEffort.literal("high"),
    };
    const custom_guidance = try alloc.dupe(u8, "app custom tool guidance");
    var tool_projection = tool_projection_mod.EffectiveToolProjection{
        .advertised_names = try alloc.alloc([]const u8, 0),
        .advertised_functions = try alloc.alloc(model_tool_schema.FunctionSchema, 0),
        .custom_guidance = custom_guidance,
        .toolbox_builtins = try alloc.alloc([]const u8, 0),
    };
    defer tool_projection.deinit(alloc);
    const config = Runtime(FakeApp).buildQueuedPromptConfig(&app, (&app).agent(), job, .{ .skills = &.{} }, &.{}, 1, &tool_projection, null);

    try std.testing.expectEqualSlices([]const u8, tool_projection.advertised_names, config.advertised_tool_names);
    try std.testing.expectEqualSlices(model_tool_schema.FunctionSchema, tool_projection.advertised_functions, config.advertised_functions);
    try std.testing.expectEqualStrings(tool_projection.custom_guidance, config.custom_tool_guidance);
    try std.testing.expectEqualStrings(test_prompt_policy.system_prompt, config.system_prompt);
    try std.testing.expectEqualStrings("test model overlay", config.model_prompt_overlay.?);
    try std.testing.expect(!app.fast_mode);
    try std.testing.expectEqual(types.ReasoningEffort.literal("low"), app.agent().effort);
}

test "a subagent's turn its parent started trusts the run's root request, never its own message" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    const admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = "parent",
        .source_id = "parent",
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .auto,
        .rules = .{},
    });
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child"),
        .admission = admission,
        .authority_resolver = undefined,
        .root_user_intent_context = try alloc.dupe(u8, "current_request: ROOT_REQUEST\n"),
        .work_id = try alloc.dupe(u8, "work-1"),
    };
    defer {
        app.main_agent.child_run.?.deinit(alloc);
        app.main_agent.child_run = null;
    }
    var job = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, job);
    job.author = .parent;
    // The parent's message carries the run's work id (`startInContext`).
    job.work_id = try alloc.dupe(u8, "work-1");
    var tool_projection = tool_projection_mod.EffectiveToolProjection{
        .advertised_names = try alloc.alloc([]const u8, 0),
        .advertised_functions = try alloc.alloc(model_tool_schema.FunctionSchema, 0),
        .custom_guidance = try alloc.dupe(u8, ""),
        .toolbox_builtins = try alloc.alloc([]const u8, 0),
    };
    defer tool_projection.deinit(alloc);
    const config = Runtime(FakeApp).buildQueuedPromptConfig(&app, (&app).agent(), job, .{ .skills = &.{} }, &.{}, 1, &tool_projection, null);

    try std.testing.expect(config.origin == .subagent);
    try std.testing.expectEqualStrings("current_request: ROOT_REQUEST\n", config.root_user_intent_context);
}

test "a turn on a subagent that carries no work id of its parent's run is a root turn, though the run stays installed" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    const admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = "parent",
        .source_id = "parent",
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .auto,
        .rules = .{},
    });
    // The parent's run ended, and the app installs no other run until the
    // user's own turn needs one, so the parent's stays installed.
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child"),
        .admission = admission,
        .authority_resolver = undefined,
        .root_user_intent_context = try alloc.dupe(u8, "current_request: ROOT_REQUEST\n"),
        .work_id = try alloc.dupe(u8, "work-1"),
    };
    defer {
        app.main_agent.child_run.?.deinit(alloc);
        app.main_agent.child_run = null;
    }
    var tool_projection = tool_projection_mod.EffectiveToolProjection{
        .advertised_names = try alloc.alloc([]const u8, 0),
        .advertised_functions = try alloc.alloc(model_tool_schema.FunctionSchema, 0),
        .custom_guidance = try alloc.dupe(u8, ""),
        .toolbox_builtins = try alloc.alloc([]const u8, 0),
    };
    defer tool_projection.deinit(alloc);
    // The user's prompt that the parent's turn handed off to, and a report
    // from the subagent's own child, each start a turn of their own.
    for ([_]types.MessageAuthor{ .user, .child }) |author| {
        var job = try makeQueuedPrompt(alloc);
        defer worker_runtime.freeQueuedPrompt(alloc, job);
        job.author = author;
        const config = Runtime(FakeApp).buildQueuedPromptConfig(&app, (&app).agent(), job, .{ .skills = &.{} }, &.{}, 1, &tool_projection, null);
        try std.testing.expect(config.origin == .root);
        try std.testing.expectEqualStrings("", config.root_user_intent_context);
    }
    // A turn of another work of the parent's is not this run's either.
    var other = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, other);
    other.author = .parent;
    other.work_id = try alloc.dupe(u8, "work-0");
    const config = Runtime(FakeApp).buildQueuedPromptConfig(&app, (&app).agent(), other, .{ .skills = &.{} }, &.{}, 1, &tool_projection, null);
    try std.testing.expect(config.origin == .root);
}

test "subagent ChildRun splits and forwards subagent_context for parent and user turns" {
    const alloc = std.testing.allocator;
    const authority = @import("../subagent/authority.zig");
    const child_state = @import("../subagent/child_state.zig");
    const Host = struct {
        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(a, &.{}, &.{}, .{}, &.{});
        }
    };
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var resolver = authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Host.resolve },
    };
    var admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = "parent",
        .source_id = "parent",
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .auto,
        .provider = .gateway,
        .rules = .{},
    });
    defer admission.deinit(alloc);
    var tool_projection = tool_projection_mod.EffectiveToolProjection{
        .advertised_names = try alloc.alloc([]const u8, 0),
        .advertised_functions = try alloc.alloc(model_tool_schema.FunctionSchema, 0),
        .custom_guidance = try alloc.dupe(u8, ""),
        .toolbox_builtins = try alloc.alloc([]const u8, 0),
    };
    defer tool_projection.deinit(alloc);

    const root_job = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, root_job);
    const root_cfg = Runtime(FakeApp).buildQueuedPromptConfig(&app, (&app).agent(), root_job, .{ .skills = &.{} }, &.{}, 1, &tool_projection, null);
    try std.testing.expectEqualStrings("", root_cfg.subagent_context);

    var base = try Runtime(FakeApp).prepareChildRunBase(&app, "worker-1", &resolver, "focus on tests", admission, null, null);
    try std.testing.expectEqualStrings(test_prompt_policy.system_prompt, base.system_prompt);
    try std.testing.expect(std.mem.find(u8, base.subagent_context, "<subagent_role>") != null);
    Runtime(FakeApp).freeChildRunBase(alloc, &base);

    app.main_agent.child_run = try Runtime(FakeApp).prepareOwnTurnRun(&app, "worker-1", &resolver, "focus on tests", admission);
    defer {
        app.main_agent.child_run.?.deinit(alloc);
        app.main_agent.child_run = null;
    }
    const expected_ctx = app.main_agent.child_run.?.subagent_context;
    try std.testing.expectEqualStrings(test_prompt_policy.system_prompt, app.main_agent.child_run.?.system_prompt);
    try std.testing.expect(std.mem.find(u8, expected_ctx, "You are the subagent \"worker-1\", started by \"main\".") != null);
    try std.testing.expect(std.mem.find(u8, expected_ctx, "<subagent_instructions>\nfocus on tests\n</subagent_instructions>") != null);

    app.main_agent.child_run.?.work_id = try alloc.dupe(u8, "work-1");
    var parent_job = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, parent_job);
    parent_job.author = .parent;
    parent_job.work_id = try alloc.dupe(u8, "work-1");
    const parent_cfg = Runtime(FakeApp).buildQueuedPromptConfig(&app, (&app).agent(), parent_job, .{ .skills = &.{} }, &.{}, 1, &tool_projection, null);
    try std.testing.expectEqualStrings(test_prompt_policy.system_prompt, parent_cfg.system_prompt);
    try std.testing.expectEqualStrings(expected_ctx, parent_cfg.subagent_context);

    var user_job = try makeQueuedPrompt(alloc);
    defer worker_runtime.freeQueuedPrompt(alloc, user_job);
    user_job.author = .user;
    const user_cfg = Runtime(FakeApp).buildQueuedPromptConfig(&app, (&app).agent(), user_job, .{ .skills = &.{} }, &.{}, 1, &tool_projection, null);
    try std.testing.expectEqualStrings(test_prompt_policy.system_prompt, user_cfg.system_prompt);
    try std.testing.expectEqualStrings(expected_ctx, user_cfg.subagent_context);
}

test "app agent runtime highlights shell command rows over the tool text base" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = try FakeApp.init(alloc);
    defer app.deinit();

    const run_call: ToolCall = .{
        .id = "1",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf 'hello world' | wc -c\"}",
    };
    const completed = try app.describeToolActionCompleted(app.agent(), arena, run_call);

    // The label and untokenized command text keep the muted tool-text base,
    // while the command verb and quoted string pick up syntax palette colors
    // and return to the base after their closes.
    try std.testing.expect(std.mem.startsWith(u8, completed, "● Ran\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style));
    try std.testing.expect(std.mem.find(
        u8,
        completed,
        shared_theme.fx_dark.syntax.function_style ++ "printf\x1b[39m" ++ shared_theme.fx_dark.tool_stdout_style,
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        completed,
        shared_theme.fx_dark.syntax.string_style ++ "'hello world'\x1b[39m" ++ shared_theme.fx_dark.tool_stdout_style,
    ) != null);
    try std.testing.expect(std.mem.endsWith(u8, completed, "\x1b[0m"));
    // The pipe and the command after it take the keyword color, the flag the
    // number color; plain bytes are intact beneath the styling.
    try std.testing.expect(std.mem.find(u8, completed, shared_theme.fx_dark.syntax.operator_style ++ "|\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, completed, shared_theme.fx_dark.syntax.function_style ++ "wc\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, completed, shared_theme.fx_dark.syntax.number_style ++ "-c\x1b[39m") != null);
}

test "app agent runtime formats shell run labels for remote, isolated, local, and unplaced calls" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = try FakeApp.init(alloc);
    defer app.deinit();

    const base_call: ToolCall = .{
        .id = "1",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"uname -a\"}",
    };

    var remote_call = base_call;
    remote_call.command_placement = .remote;
    try std.testing.expect(std.mem.startsWith(u8, try app.describeToolAction(app.agent(), arena, remote_call), "● Running on remote\x1b[0m "));
    try std.testing.expect(std.mem.startsWith(u8, try app.describeToolActionCompleted(app.agent(), arena, remote_call), "● Ran on remote\x1b[0m "));
    try std.testing.expect(std.mem.startsWith(u8, try app.describeToolActionDenied(app.agent(), arena, remote_call, "Exited 1"), "● Exited 1 on remote\x1b[0m "));

    var isolated_call = base_call;
    isolated_call.command_placement = .isolated;
    try std.testing.expect(std.mem.startsWith(u8, try app.describeToolAction(app.agent(), arena, isolated_call), "● Running on isolated\x1b[0m "));
    try std.testing.expect(std.mem.startsWith(u8, try app.describeToolActionCompleted(app.agent(), arena, isolated_call), "● Ran on isolated\x1b[0m "));

    var local_call = base_call;
    local_call.command_placement = .local;
    try std.testing.expect(std.mem.startsWith(u8, try app.describeToolAction(app.agent(), arena, local_call), "● Running\x1b[0m "));
    try std.testing.expect(std.mem.startsWith(u8, try app.describeToolActionCompleted(app.agent(), arena, local_call), "● Ran\x1b[0m "));

    try std.testing.expect(std.mem.startsWith(u8, try app.describeToolAction(app.agent(), arena, base_call), "● Running\x1b[0m "));
    try std.testing.expect(std.mem.startsWith(u8, try app.describeToolActionCompleted(app.agent(), arena, base_call), "● Ran\x1b[0m "));
}

test "a fetch's status names its URL without a password or a credential's value in every state, live and on resume" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    app.tool_registry = test_builtin_tools.registry;

    const cases = [_]struct { url: []const u8, shown: []const u8 }{
        .{ .url = "https://example.com/p?a&token=tok_test_123&b=1#x&y", .shown = "https://example.com/p?a&token=[redacted]&b=1#x&y" },
        .{ .url = "https://user:tok_test_123@example.com/p", .shown = "https://[redacted]@example.com/p" },
        // The '/' ends the authority before the '@', so "tok" reads as a
        // port that is not a number, and none of the URL shows.
        .{ .url = "https://user:tok/test_123@example.com/p", .shown = "[redacted URL]" },
        .{ .url = "https://alice@corp.invalid:tok_test_123?token=x@host/", .shown = "[redacted URL]" },
        // An '@' after the host is the path's, and the host still shows.
        .{ .url = "https://medium.com/@writer/post", .shown = "https://medium.com/@writer/post" },
    };
    const labels = [_][]const u8{ "Fetching", "Fetched", "Denied", "Failed", "Cancelled" };
    for (cases) |case| {
        const arguments = try arena.print("{{\"url\":{f}}}", .{std.json.fmt(case.url, .{})});
        const calls = [_]ToolCall{
            .{ .id = "fetch", .name = "web_fetch", .arguments_json = arguments },
            .{ .id = "run", .name = "toolbox", .arguments_json = try arena.print("{{\"run\":\"web_fetch\",\"arguments\":{s}}}", .{arguments}) },
        };
        for (calls) |call| {
            // A resumed session writes each saved call's line with these too.
            const lines = [_][]const u8{
                try app.describeToolAction(app.agent(), arena, call),
                try app.describeToolActionCompleted(app.agent(), arena, call),
                try app.describeToolActionDenied(app.agent(), arena, call, "Denied"),
                try app.describeToolActionDenied(app.agent(), arena, call, "Failed"),
                try app.describeToolActionDenied(app.agent(), arena, call, "Cancelled"),
            };
            for (lines, labels) |line, label| {
                errdefer std.debug.print("{s} {s} =>\n{f}\n", .{ call.name, case.url, text_utils.terminalSafe(line) });
                try std.testing.expectEqualStrings(try arena.print("● {s}\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "{s}\x1b[0m", .{ label, case.shown }), line);
            }
        }
    }
}

test "monitor readmission app adapter restarts without a rule, an agent, or a review model, and holds for deny rules and hooks" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ForbiddenAgent = struct {
        var stream_calls: usize = 0;

        fn stream(_: ?*anyopaque, _: Allocator, _: agent_stream_provider.ModelRequest) !agent_stream_provider.Result {
            stream_calls += 1;
            return error.UnexpectedAgentCall;
        }
    };
    ForbiddenAgent.stream_calls = 0;

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    app.tool_registry = .{ .tools = &.{ test_builtin_tools.shell, test_builtin_tools.monitor } };
    app.agent_stream_provider = testAgentStreamProvider(ForbiddenAgent.stream);

    const sched_5m: ToolCall = .{ .id = "m1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"git push\"}" };
    const sched_10m: ToolCall = .{ .id = "m2", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"10m\",\"command\":\"git push\"}" };

    // 1-2. With no rule, ask and auto mode restart the saved monitor: the
    // approval its start got covers it (RULES S1). No agent, no review.
    for ([_]PermissionMode{ .ask, .auto }) |mode| {
        app.permission_engine.mode = mode;
        const out = try Runtime(FakeApp).monitorStartReadmissionOutcome(&app, app.agent(), arena, sched_5m, null);
        try std.testing.expectEqual(types.ToolPermissionDecision.once, out.decision);
        try std.testing.expectEqual(command_admission.ShellAuthorizationSource.monitor_start, out.execution_authority.?.run_command.shell_allowed.source);
    }

    // 3. A remembered session allow still names its source; the authority
    // names the exact cadence asked for.
    app.permission_engine.mode = .ask;
    const key_input: tool_admission.Input = .{
        .workspace_root = app.workspace_root,
        .tool_registry = app.tool_registry,
        .worker = &app.main_agent.worker,
        .permission_grants = &.{},
        .permission_rules = .{},
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };
    const exact_key = try tool_admission.permissionStateKeyForCall(key_input, arena, sched_5m);
    var empty_state: session_permission_state.State = .{};
    defer empty_state.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty_state, .{ .set = .{
        .key = exact_key,
        .display_identity = "monitor.scheduled 5m git push",
        .decision = .allow,
        .expected_generation = null,
    } });
    var saved_state = applied.takeApplied().?;
    app.main_agent.session.replacePermissionStateOwned(alloc, &saved_state);

    const exact_out = try Runtime(FakeApp).monitorStartReadmissionOutcome(&app, app.agent(), arena, sched_5m, .{ .placement = .local });
    try std.testing.expectEqual(types.ToolPermissionDecision.once, exact_out.decision);
    try std.testing.expect(exact_out.tool_failure == null);
    try std.testing.expectEqual(command_admission.ShellAuthorizationSource.session_state, exact_out.execution_authority.?.run_command.shell_allowed.source);

    const changed_cadence_out = try Runtime(FakeApp).monitorStartReadmissionOutcome(&app, app.agent(), arena, sched_10m, .{ .placement = .local });
    try std.testing.expectEqualStrings("10m", changed_cadence_out.execution_authority.?.run_command.shell_allowed.fingerprint.monitor_every.?);

    // 4. Configured deny rule overrides remembered session allow.
    const deny_rules = try alloc.alloc(types.PermissionRule, 1);
    deny_rules[0] = .{
        .permission = try alloc.dupe(u8, "bash"),
        .pattern = try alloc.dupe(u8, "git push"),
        .action = .deny,
    };
    app.permission_engine.replaceRules(alloc, .{ .rules = deny_rules });
    const denied_out = try Runtime(FakeApp).monitorStartReadmissionOutcome(&app, app.agent(), arena, sched_5m, null);
    try std.testing.expectEqual(types.ToolPermissionDecision.policy_denied, denied_out.decision);
    try std.testing.expect(denied_out.execution_authority == null);
    app.permission_engine.replaceRules(alloc, .{});

    try std.testing.expectEqual(@as(usize, 0), ForbiddenAgent.stream_calls);
    try std.testing.expect(app.main_agent.worker.pending_permission_request_shared == null);
    try std.testing.expect(!app.main_agent.worker.permission_request_posted.load(.acquire));

    // 6. A reviewer-configured app restarts with zero review calls, and a
    // non-monitor host (runsMonitors == false) holds.
    const ForbiddenReviewer = struct {
        var review_calls: usize = 0;

        fn review(_: Allocator, _: permission_auto_classifier.TransportRequest) !permission_auto_classifier.TransportResult {
            review_calls += 1;
            return error.UnexpectedReviewerCall;
        }
    };
    ForbiddenReviewer.review_calls = 0;

    const GuardedApp = struct {
        alloc: Allocator,
        workspace_root: []const u8,
        permission_engine: permissions.PermissionEngine = .{},
        permission_state: app_permission_runtime.State = .{},
        tool_registry: tool_dispatch.Registry,
        runs_monitors: bool = true,
        main_agent: struct {
            session: session_runtime.SessionRuntime = .{ .max_history_turns = 2 },
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},

        pub fn toolRegistry(self: *const @This(), _: anytype) tool_dispatch.Registry {
            return self.tool_registry;
        }

        pub fn runsMonitors(self: *const @This(), _: anytype) bool {
            return self.runs_monitors;
        }

        pub fn permissionReviewerProvider(_: *const @This(), _: anytype) ?permission_auto_classifier.Provider {
            return .{ .review_fn = ForbiddenReviewer.review };
        }
    };

    var guarded: GuardedApp = .{
        .alloc = alloc,
        .workspace_root = app.workspace_root,
        .tool_registry = app.tool_registry,
    };
    defer {
        guarded.permission_engine.deinit(alloc);
        guarded.main_agent.session.deinit(alloc);
        guarded.main_agent.worker.deinit(alloc);
    }

    guarded.permission_engine.mode = .auto;
    const guarded_auto = try Runtime(GuardedApp).monitorStartReadmissionOutcome(&guarded, &guarded.main_agent, arena, sched_5m, null);
    try std.testing.expectEqual(types.ToolPermissionDecision.once, guarded_auto.decision);
    try std.testing.expectEqual(@as(usize, 0), ForbiddenReviewer.review_calls);

    guarded.runs_monitors = false;
    guarded.permission_engine.mode = .yolo;
    const non_monitor_host = try Runtime(GuardedApp).monitorStartReadmissionOutcome(&guarded, &guarded.main_agent, arena, sched_5m, null);
    try std.testing.expectEqual(types.ToolPermissionDecision.permission_required, non_monitor_host.decision);
    try std.testing.expect(non_monitor_host.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 0), ForbiddenReviewer.review_calls);
}

const LiveMcpAuthHost = struct {
    const authority = @import("../subagent/authority.zig");

    mode: types.PermissionMode = .ask,
    integrations: []const []const u8 = &.{},
    rules: types.PermissionRuleSet = .{},
    grants: []const types.PermissionGrant = &.{},
    permission_state: session_permission_state.State = .{},
    mcp_view: ?mcp_access.View = null,
    resolve_calls: usize = 0,
    note_blocking: bool = false,
    on_resolve_ctx: ?*anyopaque = null,
    on_resolve_fn: ?*const fn (*anyopaque) void = null,

    fn resolve(raw: ?*anyopaque, a: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.resolve_calls += 1;
        if (self.note_blocking) @import("../shared/input_loop_guard.zig").noteBlockingWork(.thread_join);
        if (self.on_resolve_fn) |cb| cb(self.on_resolve_ctx.?);
        return authority.HostAuthority.captureWithPermissionStateAndMcpView(
            a,
            &.{},
            self.integrations,
            self.rules,
            self.grants,
            self.permission_state,
            if (self.mcp_view) |*view| view else null,
        );
    }

    fn parentMode(raw: ?*anyopaque, _: Allocator, _: []const u8) ?types.PermissionMode {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        return self.mode;
    }
};

fn buildMcpCallContext(app: *FakeApp, arena: Allocator, base: tool_runtime.Context) !tool_runtime.BridgeContext {
    const built = try Runtime(FakeApp).ownMcpCallContext(app, app.agent(), arena, base);
    var bridge = built.bridge;
    if (built.child) |child| try Runtime(FakeApp).resolveChildMcpCall(app.agent(), arena, &bridge.ctx, child, null);
    return bridge;
}

fn makeDenyPermissionStateForTest(
    alloc: Allocator,
    canonical: []const u8,
    display_identity: []const u8,
) !session_permission_state.State {
    const empty: session_permission_state.State = .{};
    const key = try session_permission_state.RuleKey.init(.command, canonical);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = key,
        .display_identity = display_identity,
        .decision = .deny,
        .expected_generation = null,
    } });
    return applied.takeApplied() orelse error.TestUnexpectedResult;
}

fn seedLiveMcpAuthChildren(alloc: Allocator, parent: *@import("../subagent/child_state.zig").TestParent) !void {
    const child_state = @import("../subagent/child_state.zig");
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);

    var active_work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-active"),
        .message = try alloc.dupe(u8, "active"),
        .permission_mode = .yolo,
        .created_at_ms = 1,
    };
    defer active_work.deinit(alloc);
    try registry.appendPersistent(alloc, "child-work", "worker", "", active_work);

    var idle_work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-idle"),
        .message = try alloc.dupe(u8, "idle"),
        .permission_mode = .yolo,
        .created_at_ms = 1,
    };
    defer idle_work.deinit(alloc);
    try registry.appendPersistent(alloc, "child-idle", "helper", "", idle_work);
    try registry.finish(alloc, "child-idle", "work-idle", .completed, null);

    try store.save(alloc, registry);
}

test "subagent ownMcpCallContext uses live mode, rules, grants, permission state, keeps admission mcp_view and disables on null" {
    const alloc = std.testing.allocator;
    const authority = @import("../subagent/authority.zig");
    const child_state = @import("../subagent/child_state.zig");

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    try seedLiveMcpAuthChildren(alloc, &parent);

    var stale_rules = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_fixture_echo"),
        .pattern = @constCast("*"),
        .action = .allow,
    }};
    var live_rules = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_fixture_echo"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    const stale_grants = [_]types.PermissionGrant{.{
        .shell_epoch = 1,
        .tool_name = @constCast("mcp_fixture_echo"),
        .target_path = @constCast("/tmp/workspace::g1"),
    }};
    const live_grants = [_]types.PermissionGrant{.{
        .shell_epoch = 1,
        .tool_name = @constCast("mcp_fixture_echo"),
        .target_path = @constCast("/tmp/workspace::g2"),
    }};

    var stale_state = try makeDenyPermissionStateForTest(alloc, "command\x00stale-rule", "stale-rule");
    defer stale_state.deinit(alloc);
    var live_state = try makeDenyPermissionStateForTest(alloc, "command\x00live-rule", "live-rule");
    defer live_state.deinit(alloc);
    const stale_key = try session_permission_state.RuleKey.init(.command, "command\x00stale-rule");
    const live_key = try session_permission_state.RuleKey.init(.command, "command\x00live-rule");

    var admitted_servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("docs") }};
    const admitted_view = mcp_access.View{
        .runtime_generation = 1,
        .owner_id = @constCast("child-work"),
        .parent_id = @constCast(parent.parent.id()),
        .servers = &admitted_servers,
        .tools = &.{},
    };
    var live_servers = [_]mcp_access.ServerIdentity{
        .{ .name = @constCast("docs") },
        .{ .name = @constCast("extra") },
    };
    const live_view = mcp_access.View{
        .runtime_generation = 2,
        .owner_id = @constCast("child-work"),
        .parent_id = @constCast(parent.parent.id()),
        .servers = &live_servers,
        .tools = &.{},
    };

    const live_integrations = [_][]const u8{"mcp_docs_search"};
    var host_state = LiveMcpAuthHost{
        .mode = .ask,
        .integrations = &live_integrations,
        .rules = .{ .rules = &live_rules },
        .grants = &live_grants,
        .permission_state = live_state,
        .mcp_view = live_view,
    };
    var resolver = authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{
            .context = &host_state,
            .resolve_fn = LiveMcpAuthHost.resolve,
            .parent_permission_mode_fn = LiveMcpAuthHost.parentMode,
        },
    };

    const admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .yolo,
        .rules = .{ .rules = &stale_rules },
        .grants = &stale_grants,
        .permission_state = stale_state,
        .mcp_view = admitted_view,
    });
    var completion: agents.ChildRunCompletion = .{};
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child-work"),
        .admission = admission,
        .authority_resolver = &resolver,
        .work_id = try alloc.dupe(u8, "work-active"),
        .completion = &completion,
    };
    defer {
        app.main_agent.child_run.?.deinit(alloc);
        app.main_agent.child_run = null;
    }

    try std.testing.expect(app.main_agent.worker.beginDirectProcessing(1));
    defer app.main_agent.worker.finishProcessing();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const built = try buildMcpCallContext(&app, arena_state.allocator(), try testToolContext(&app));
    try std.testing.expectEqual(PermissionMode.ask, built.ctx.permission_mode);
    try std.testing.expectEqual(@as(usize, 1), built.ctx.permission_rules.rules.len);
    try std.testing.expectEqualStrings("mcp_fixture_echo", built.ctx.permission_rules.rules[0].permission);
    try std.testing.expect(built.ctx.permission_rules.rules[0].action == .deny);
    try std.testing.expectEqual(@as(usize, 1), built.ctx.permission_grants.len);
    try std.testing.expectEqualStrings("/tmp/workspace::g2", built.ctx.permission_grants[0].target_path);
    try std.testing.expectEqual(@as(usize, 1), built.ctx.session_grants.len);
    try std.testing.expectEqualStrings("/tmp/workspace::g2", built.ctx.session_grants[0].target_path);
    try std.testing.expectEqual(@as(usize, 1), built.ctx.advertised_dynamic_tool_names.len);
    try std.testing.expectEqualStrings("mcp_docs_search", built.ctx.advertised_dynamic_tool_names[0]);
    const override = built.ctx.permission_state_override orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(session_permission_state.StateDecision.deny, session_permission_state.decide(override.*, live_key));
    try std.testing.expectEqual(session_permission_state.StateDecision.unresolved, session_permission_state.decide(override.*, stale_key));
    switch (built.ctx.mcp_access) {
        .scoped => |scoped| {
            try std.testing.expectEqual(@as(u64, 1), scoped.captured.runtime_generation);
            try std.testing.expectEqual(@as(usize, 1), scoped.captured.servers.len);
            try std.testing.expect(scoped.captured.server("docs") != null);
            try std.testing.expect(scoped.captured.server("extra") == null);
        },
        else => return error.TestExpectedEqual,
    }

    // When live authority drops MCP access entirely, the bridge context disables it.
    host_state.mcp_view = null;
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    const disabled = try buildMcpCallContext(&app, arena_state.allocator(), try testToolContext(&app));
    try std.testing.expect(disabled.ctx.mcp_access == .disabled);
}

test "subagent ownMcpCallContext rejects finished run and allows a fresh active run" {
    const alloc = std.testing.allocator;
    const authority = @import("../subagent/authority.zig");
    const child_state = @import("../subagent/child_state.zig");

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    try seedLiveMcpAuthChildren(alloc, &parent);

    var host_state = LiveMcpAuthHost{ .mode = .auto };
    var resolver = authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{
            .context = &host_state,
            .resolve_fn = LiveMcpAuthHost.resolve,
            .parent_permission_mode_fn = LiveMcpAuthHost.parentMode,
        },
    };

    const admission1 = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .yolo,
    });
    var completion1: agents.ChildRunCompletion = .{};
    var completion2: agents.ChildRunCompletion = .{};
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child-work"),
        .admission = admission1,
        .authority_resolver = &resolver,
        .work_id = try alloc.dupe(u8, "work-active"),
        .completion = &completion1,
    };
    defer if (app.main_agent.child_run) |*run| {
        run.deinit(alloc);
        app.main_agent.child_run = null;
    };

    var processing = false;
    defer if (processing) app.main_agent.worker.finishProcessing();
    try std.testing.expect(app.main_agent.worker.beginDirectProcessing(1));
    processing = true;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const first = try buildMcpCallContext(&app, arena_state.allocator(), try testToolContext(&app));
    try std.testing.expectEqual(PermissionMode.auto, first.ctx.permission_mode);

    app.main_agent.child_run.?.finish(.completed);
    app.main_agent.worker.finishProcessing();
    processing = false;
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    try std.testing.expectError(
        error.AgentEnded,
        buildMcpCallContext(&app, arena_state.allocator(), try testToolContext(&app)),
    );

    const admission2 = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .yolo,
    });
    app.main_agent.child_run.?.deinit(alloc);
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child-work"),
        .admission = admission2,
        .authority_resolver = &resolver,
        .work_id = try alloc.dupe(u8, "work-active"),
        .completion = &completion2,
    };
    host_state.mode = .ask;
    try std.testing.expect(app.main_agent.worker.beginDirectProcessing(2));
    processing = true;
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    const second = try buildMcpCallContext(&app, arena_state.allocator(), try testToolContext(&app));
    try std.testing.expectEqual(PermissionMode.ask, second.ctx.permission_mode);
}

test "subagent ownMcpCallContext handles active user turn, pending finish, and detached child" {
    const alloc = std.testing.allocator;
    const authority = @import("../subagent/authority.zig");
    const child_state = @import("../subagent/child_state.zig");

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    try seedLiveMcpAuthChildren(alloc, &parent);

    var host_state = LiveMcpAuthHost{ .mode = .ask };
    var resolver = authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{
            .context = &host_state,
            .resolve_fn = LiveMcpAuthHost.resolve,
            .parent_permission_mode_fn = LiveMcpAuthHost.parentMode,
        },
    };

    var completion: agents.ChildRunCompletion = .{};
    const admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .yolo,
    });
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child-idle"),
        .admission = admission,
        .authority_resolver = &resolver,
        .turn_work_id = try alloc.dupe(u8, "user-work-1"),
    };
    defer {
        app.main_agent.child_run.?.deinit(alloc);
        app.main_agent.child_run = null;
    }

    try std.testing.expect(app.main_agent.worker.beginDirectProcessing(1));
    defer app.main_agent.worker.finishProcessing();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const user_ctx = try buildMcpCallContext(&app, arena_state.allocator(), try testToolContext(&app));
    try std.testing.expectEqual(PermissionMode.ask, user_ctx.ctx.permission_mode);

    // Pending finish rejects even while turn_work_id is still populated.
    app.main_agent.child_run.?.ended_as = .completed;
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    try std.testing.expectError(
        error.AgentEnded,
        Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app)),
    );

    // Clearing turn_work_id leaves neither parent nor user turn open.
    app.main_agent.child_run.?.ended_as = null;
    alloc.free(app.main_agent.child_run.?.turn_work_id);
    app.main_agent.child_run.?.turn_work_id = &.{};
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    try std.testing.expectError(
        error.AgentEnded,
        Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app)),
    );

    // Pending finish rejects even while completion is still installed.
    alloc.free(app.main_agent.child_run.?.child_id);
    app.main_agent.child_run.?.child_id = try alloc.dupe(u8, "child-work");
    app.main_agent.child_run.?.completion = &completion;
    app.main_agent.child_run.?.ended_as = .completed;
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    try std.testing.expectError(
        error.AgentEnded,
        Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app)),
    );

    // A detached child id passes the non-blocking capture and fails closed off-loop with AgentEnded.
    app.main_agent.child_run.?.ended_as = null;
    alloc.free(app.main_agent.child_run.?.child_id);
    app.main_agent.child_run.?.child_id = try alloc.dupe(u8, "child-missing");
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    const detached = try Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app));
    var detached_bridge = detached.bridge;
    try std.testing.expectError(
        error.AgentEnded,
        Runtime(FakeApp).resolveChildMcpCall(app.agent(), arena_state.allocator(), &detached_bridge.ctx, detached.child.?, null),
    );
}

test "subagent ownMcpCallContext preserves live authority invariant across seeded inputs" {
    const alloc = std.testing.allocator;
    const authority = @import("../subagent/authority.zig");
    const child_state = @import("../subagent/child_state.zig");

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    try seedLiveMcpAuthChildren(alloc, &parent);

    const modes = [_]PermissionMode{ .ask, .auto, .yolo };
    var stale_rules = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_fixture_echo"),
        .pattern = @constCast("*"),
        .action = .allow,
    }};
    var live_deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_fixture_echo"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    const g1 = [_]types.PermissionGrant{.{
        .shell_epoch = 1,
        .tool_name = @constCast("mcp_fixture_echo"),
        .target_path = @constCast("/tmp/workspace::g1"),
    }};
    const g2 = [_]types.PermissionGrant{.{
        .shell_epoch = 1,
        .tool_name = @constCast("mcp_fixture_echo"),
        .target_path = @constCast("/tmp/workspace::g2"),
    }};

    var host_state = LiveMcpAuthHost{};
    var resolver = authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{
            .context = &host_state,
            .resolve_fn = LiveMcpAuthHost.resolve,
            .parent_permission_mode_fn = LiveMcpAuthHost.parentMode,
        },
    };

    var prng = std.Random.DefaultPrng.init(0x9e3779b97f4a7c15);
    const rand = prng.random();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    for (0..500) |_| {
        const admitted_mode = modes[rand.uintLessThan(usize, modes.len)];
        const live_mode = modes[rand.uintLessThan(usize, modes.len)];
        const has_admitted_grant = rand.boolean();
        const has_live_grant = rand.boolean();
        const has_live_deny = rand.boolean();
        const ended = rand.boolean();
        const has_active_turn = rand.boolean();
        const in_flight = rand.boolean();
        const user_work_open = rand.boolean();

        if (has_active_turn) try std.testing.expect(app.main_agent.worker.beginDirectProcessing(1));
        defer if (has_active_turn) app.main_agent.worker.finishProcessing();

        host_state.mode = live_mode;
        host_state.grants = if (has_live_grant) &g2 else &.{};
        host_state.rules = if (has_live_deny) .{ .rules = &live_deny_rules } else .{};

        const admission = try subagent_domain.captureAdmission(alloc, .{
            .parent_id = parent.parent.id(),
            .source_id = parent.parent.id(),
            .model = "test-model",
            .effort = .auto,
            .permission_mode = admitted_mode,
            .rules = .{ .rules = &stale_rules },
            .grants = if (has_admitted_grant) &g1 else &.{},
        });
        var completion: agents.ChildRunCompletion = .{};
        app.main_agent.child_run = .{
            .child_id = try alloc.dupe(u8, if (in_flight) "child-work" else "child-idle"),
            .admission = admission,
            .authority_resolver = &resolver,
            .completion = if (in_flight) &completion else null,
            .turn_work_id = if (user_work_open) try alloc.dupe(u8, "user-work") else &.{},
            .ended_as = if (ended) .completed else null,
        };
        defer {
            app.main_agent.child_run.?.deinit(alloc);
            app.main_agent.child_run = null;
        }

        _ = arena_state.reset(.retain_capacity);
        _ = app.context_arena.reset(.retain_capacity);
        const result = buildMcpCallContext(&app, arena_state.allocator(), try testToolContext(&app));
        if (ended or !has_active_turn or (!in_flight and !user_work_open)) {
            try std.testing.expectError(error.AgentEnded, result);
            continue;
        }
        const built = try result;
        try std.testing.expectEqual(live_mode, built.ctx.permission_mode);
        const expected_grants: usize = if (has_live_grant) 1 else 0;
        try std.testing.expectEqual(expected_grants, built.ctx.permission_grants.len);
        try std.testing.expectEqual(expected_grants, built.ctx.session_grants.len);
        if (has_live_grant) {
            try std.testing.expectEqualStrings("/tmp/workspace::g2", built.ctx.permission_grants[0].target_path);
            try std.testing.expectEqualStrings("/tmp/workspace::g2", built.ctx.session_grants[0].target_path);
        }
        const expected_rules: usize = if (has_live_deny) 1 else 0;
        try std.testing.expectEqual(expected_rules, built.ctx.permission_rules.rules.len);
        if (has_live_deny) {
            try std.testing.expectEqualStrings("mcp_fixture_echo", built.ctx.permission_rules.rules[0].permission);
            try std.testing.expect(built.ctx.permission_rules.rules[0].action == .deny);
        }
    }
}

test "subagent ownMcpCallContext enforces activity matrix, compaction, and fail-closed defaults" {
    const alloc = std.testing.allocator;
    const authority = @import("../subagent/authority.zig");
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var stale_rules = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_fixture_echo"),
        .pattern = @constCast("*"),
        .action = .allow,
    }};
    const stale_grants = [_]types.PermissionGrant{.{
        .shell_epoch = 1,
        .tool_name = @constCast("mcp_fixture_echo"),
        .target_path = @constCast("/tmp/workspace::g1"),
    }};
    const stale_integrations = [_][]const u8{"mcp_stale"};
    var stale_state = try makeDenyPermissionStateForTest(alloc, "command\x00stale", "stale");
    defer stale_state.deinit(alloc);
    // Resolver must never be dereferenced during ownMcpCallContext.
    var resolver: authority.Resolver = undefined;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const bools = [_]bool{ false, true };
    for (bools) |ended| {
        for (bools) |active_turn| {
            for (bools) |in_flight| {
                for (bools) |user_work_open| {
                    if (active_turn) try std.testing.expect(app.main_agent.worker.beginDirectProcessing(7));
                    defer if (active_turn) app.main_agent.worker.finishProcessing();
                    const admission = try subagent_domain.captureAdmission(alloc, .{
                        .parent_id = "parent",
                        .source_id = "parent",
                        .model = "test-model",
                        .effort = .auto,
                        .permission_mode = .yolo,
                        .rules = .{ .rules = &stale_rules },
                        .grants = &stale_grants,
                        .permission_state = stale_state,
                        .integration_names = &stale_integrations,
                    });
                    var completion: agents.ChildRunCompletion = .{};
                    app.main_agent.child_run = .{
                        .child_id = try alloc.dupe(u8, "child-work"),
                        .admission = admission,
                        .authority_resolver = &resolver,
                        .completion = if (in_flight) &completion else null,
                        .turn_work_id = if (user_work_open) try alloc.dupe(u8, "user-work") else &.{},
                        .ended_as = if (ended) .completed else null,
                    };
                    defer {
                        app.main_agent.child_run.?.deinit(alloc);
                        app.main_agent.child_run = null;
                    }
                    _ = arena_state.reset(.retain_capacity);
                    _ = app.context_arena.reset(.retain_capacity);
                    const result = Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app));
                    if (ended or !active_turn or (!in_flight and !user_work_open)) {
                        try std.testing.expectError(error.AgentEnded, result);
                        continue;
                    }
                    const built = try result;
                    const child = built.child orelse return error.TestExpectedEqual;
                    try std.testing.expectEqual(@as(?PermissionMode, if (in_flight) null else .yolo), child.user_mode);
                    try std.testing.expectEqual(PermissionMode.ask, built.bridge.ctx.permission_mode);
                    try std.testing.expectEqual(@as(usize, 0), built.bridge.ctx.permission_rules.rules.len);
                    try std.testing.expectEqual(@as(usize, 0), built.bridge.ctx.permission_grants.len);
                    try std.testing.expectEqual(@as(usize, 0), built.bridge.ctx.session_grants.len);
                    try std.testing.expect(built.bridge.ctx.permission_state_override == null);
                    try std.testing.expectEqual(@as(usize, 0), built.bridge.ctx.advertised_dynamic_tool_names.len);
                }
            }
        }
    }
    // Standalone compaction assigns a non-zero turn_id and sets active_context_compaction=true.
    const compact_task: worker_runtime.ContextCompactionTask = .{
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .history = &.{},
    };
    try app.main_agent.worker.enqueueContextCompaction(compact_task);
    const work = (try app.main_agent.worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedEqual;
    defer worker_runtime.freeWorkItem(alloc, work);
    defer app.main_agent.worker.finishProcessing();
    try std.testing.expect(app.main_agent.worker.isProcessing());
    try std.testing.expect(app.main_agent.worker.activeTurnId() != 0);
    try std.testing.expectEqual(worker_runtime.ContextCompactionStatus.running, app.main_agent.worker.contextCompactionStatus());
    const compaction_admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = "parent",
        .source_id = "parent",
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .yolo,
    });
    var completion: agents.ChildRunCompletion = .{};
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child-work"),
        .admission = compaction_admission,
        .authority_resolver = &resolver,
        .completion = &completion,
        .turn_work_id = try alloc.dupe(u8, "user-work"),
    };
    defer {
        app.main_agent.child_run.?.deinit(alloc);
        app.main_agent.child_run = null;
    }
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    try std.testing.expectError(
        error.AgentEnded,
        Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app)),
    );
}

test "subagent ownMcpCallContext skips resolver under input_loop_guard and survives ChildRun deinit" {
    const alloc = std.testing.allocator;
    const authority = @import("../subagent/authority.zig");
    const child_state = @import("../subagent/child_state.zig");
    const input_loop_guard = @import("../shared/input_loop_guard.zig");
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    try seedLiveMcpAuthChildren(alloc, &parent);
    const live_integrations = [_][]const u8{"mcp_docs_get"};
    var host_state = LiveMcpAuthHost{
        .mode = .auto,
        .integrations = &live_integrations,
        .note_blocking = true,
    };
    var resolver = authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{
            .context = &host_state,
            .resolve_fn = LiveMcpAuthHost.resolve,
            .parent_permission_mode_fn = LiveMcpAuthHost.parentMode,
        },
    };
    const admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .yolo,
    });
    var completion: agents.ChildRunCompletion = .{};
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child-work"),
        .admission = admission,
        .authority_resolver = &resolver,
        .work_id = try alloc.dupe(u8, "work-active"),
        .completion = &completion,
    };
    defer if (app.main_agent.child_run) |*run| {
        run.deinit(alloc);
        app.main_agent.child_run = null;
    };
    try std.testing.expect(app.main_agent.worker.beginDirectProcessing(3));
    defer app.main_agent.worker.finishProcessing();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const base = try testToolContext(&app);
    var reports_before: u32 = 0;
    var reports_after: u32 = 0;
    const built = blk: {
        input_loop_guard.enter();
        defer input_loop_guard.leave();
        reports_before = input_loop_guard.reportCountForTest();
        const value = try Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), base);
        reports_after = input_loop_guard.reportCountForTest();
        break :blk value;
    };
    try std.testing.expectEqual(reports_before, reports_after);
    try std.testing.expectEqual(@as(usize, 0), host_state.resolve_calls);

    // Free ChildRun and its owned child_id before resolving on the bridge thread.
    app.main_agent.child_run.?.deinit(alloc);
    app.main_agent.child_run = null;
    var bridge = built.bridge;
    try Runtime(FakeApp).resolveChildMcpCall(app.agent(), arena_state.allocator(), &bridge.ctx, built.child.?, null);
    try std.testing.expectEqual(@as(usize, 1), host_state.resolve_calls);
    try std.testing.expectEqual(PermissionMode.auto, bridge.ctx.permission_mode);
    try std.testing.expectEqual(@as(usize, 1), bridge.ctx.advertised_dynamic_tool_names.len);
    try std.testing.expectEqualStrings("mcp_docs_get", bridge.ctx.advertised_dynamic_tool_names[0]);
}

test "subagent ownMcpCallContext rejects a subagent role with no child_run" {
    const alloc = std.testing.allocator;
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    app.main_agent.role = .subagent;
    app.main_agent.child_run = null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try std.testing.expectError(
        error.AgentEnded,
        Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app)),
    );
}

test "subagent openMcpCall resolution rejects ended turn, replaced turn, and cancel before or mid-resolve" {
    const alloc = std.testing.allocator;
    const authority = @import("../subagent/authority.zig");
    const child_state = @import("../subagent/child_state.zig");
    var app = try FakeApp.init(alloc);
    defer app.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    try seedLiveMcpAuthChildren(alloc, &parent);
    var host_state = LiveMcpAuthHost{ .mode = .auto };
    var resolver = authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{
            .context = &host_state,
            .resolve_fn = LiveMcpAuthHost.resolve,
            .parent_permission_mode_fn = LiveMcpAuthHost.parentMode,
        },
    };
    const admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .auto,
    });
    app.main_agent.child_run = .{
        .child_id = try alloc.dupe(u8, "child-idle"),
        .admission = admission,
        .authority_resolver = &resolver,
        .turn_work_id = try alloc.dupe(u8, "user-work-1"),
    };
    defer {
        app.main_agent.child_run.?.deinit(alloc);
        app.main_agent.child_run = null;
    }
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    // 1. Cancel set before resolve skips resolver completely.
    try std.testing.expect(app.main_agent.worker.beginDirectProcessing(10));
    var built = try Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app));
    var bridge = built.bridge;
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.AgentEnded, Runtime(FakeApp).resolveChildMcpCall(app.agent(), arena_state.allocator(), &bridge.ctx, built.child.?, &cancel));
    try std.testing.expectEqual(@as(usize, 0), host_state.resolve_calls);

    // 2. Turn ended before resolve skips resolver completely.
    app.main_agent.worker.finishProcessing();
    cancel.store(false, .release);
    try std.testing.expectError(error.AgentEnded, Runtime(FakeApp).resolveChildMcpCall(app.agent(), arena_state.allocator(), &bridge.ctx, built.child.?, &cancel));
    try std.testing.expectEqual(@as(usize, 0), host_state.resolve_calls);

    // 3. Turn ended mid-resolve rejects after resolver returns.
    const Hook = struct {
        worker: *worker_runtime.WorkerRuntime,
        cancel: *std.atomic.Value(bool),
        mode: enum { finish, replace, cancel_only },
        fn run(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (self.mode) {
                .finish => self.worker.finishProcessing(),
                .replace => {
                    self.worker.finishProcessing();
                    std.debug.assert(self.worker.beginDirectProcessing(12));
                },
                .cancel_only => self.cancel.store(true, .release),
            }
        }
    };
    try std.testing.expect(app.main_agent.worker.beginDirectProcessing(11));
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    built = try Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app));
    bridge = built.bridge;
    var hook = Hook{ .worker = &app.main_agent.worker, .cancel = &cancel, .mode = .finish };
    host_state.on_resolve_ctx = &hook;
    host_state.on_resolve_fn = Hook.run;
    try std.testing.expectError(error.AgentEnded, Runtime(FakeApp).resolveChildMcpCall(app.agent(), arena_state.allocator(), &bridge.ctx, built.child.?, &cancel));
    try std.testing.expectEqual(@as(usize, 1), host_state.resolve_calls);

    // 4. Turn replaced mid-resolve (different turn_id) rejects.
    try std.testing.expect(app.main_agent.worker.beginDirectProcessing(11));
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    built = try Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app));
    bridge = built.bridge;
    hook.mode = .replace;
    try std.testing.expectError(error.AgentEnded, Runtime(FakeApp).resolveChildMcpCall(app.agent(), arena_state.allocator(), &bridge.ctx, built.child.?, &cancel));
    app.main_agent.worker.finishProcessing();

    // 5. Cancel set mid-resolve rejects while turn still runs.
    try std.testing.expect(app.main_agent.worker.beginDirectProcessing(13));
    defer app.main_agent.worker.finishProcessing();
    _ = arena_state.reset(.retain_capacity);
    _ = app.context_arena.reset(.retain_capacity);
    built = try Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena_state.allocator(), try testToolContext(&app));
    bridge = built.bridge;
    hook.mode = .cancel_only;
    try std.testing.expectError(error.AgentEnded, Runtime(FakeApp).resolveChildMcpCall(app.agent(), arena_state.allocator(), &bridge.ctx, built.child.?, &cancel));
}

test "peer-tainted child authority caps against live parent mode, refreshes mcp call context, and reads worker taint" {
    const alloc = std.testing.allocator;
    const worker_gpa = std.heap.c_allocator;
    const child_state = @import("../subagent/child_state.zig");
    const Host = struct {
        parent_mode: ?PermissionMode = .ask,
        child_mode: ?PermissionMode = .yolo,
        fail_resolve: bool = false,
        include_view: bool = true,

        fn resolve(raw: ?*anyopaque, a: Allocator, _: []const u8) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
            const self: *const @This() = @ptrCast(@alignCast(raw.?));
            if (self.fail_resolve) return error.HostAuthorityUnavailable;
            var servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("docs") }};
            const view = mcp_access.View{
                .runtime_generation = 2,
                .owner_id = @constCast("parent"),
                .parent_id = @constCast("parent"),
                .servers = &servers,
                .tools = &.{},
            };
            var rules = [_]types.PermissionRule{.{
                .permission = @constCast("mcp_docs_secret"),
                .pattern = @constCast("*"),
                .action = .deny,
            }};
            const grants = [_]types.PermissionGrant{.{
                .tool_name = @constCast("mcp_docs_read"),
                .target_path = @constCast("4:docsread"),
                .shell_epoch = 0,
            }};
            return subagent_authority.HostAuthority.captureWithPermissionStateAndMcpView(
                a,
                &.{"read_file"},
                &.{"mcp_docs_read"},
                .{ .rules = &rules },
                &grants,
                .{},
                if (self.include_view) &view else null,
            ) catch return error.OutOfMemory;
        }

        fn parentMode(raw: ?*anyopaque, _: Allocator, _: []const u8) ?PermissionMode {
            const self: *const @This() = @ptrCast(@alignCast(raw.?));
            return self.parent_mode;
        }

        fn childMode(raw: ?*anyopaque, _: []const u8) ?PermissionMode {
            const self: *const @This() = @ptrCast(@alignCast(raw.?));
            return self.child_mode;
        }
    };

    var app = try FakeApp.init(alloc);
    defer app.deinit();
    try app.permission_engine.allow(alloc, "mcp_docs_read", "4:docsread", 0);

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work0 = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-0"),
        .message = try alloc.dupe(u8, "init"),
        .permission_mode = .yolo,
        .created_at_ms = 1,
    };
    defer work0.deinit(alloc);
    try registry.appendPersistent(alloc, "child-1", "worker", "", work0);
    try parent.stateStore().save(alloc, registry);
    try registry.finish(alloc, "child-1", "work-0", .completed, null);
    try parent.stateStore().save(alloc, registry);

    var host_state: Host = .{};
    var resolver: subagent_authority.Resolver = .{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{
            .context = &host_state,
            .resolve_fn = Host.resolve,
            .parent_permission_mode_fn = Host.parentMode,
            .child_permission_mode_fn = Host.childMode,
        },
    };

    const stale_grants = [_]types.PermissionGrant{.{
        .tool_name = @constCast("mcp_widened_run"),
        .target_path = @constCast("7:widenedrun"),
        .shell_epoch = 0,
    }};
    var admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "test-model",
        .effort = .auto,
        .permission_mode = .yolo,
        .rules = .{},
        .grants = &stale_grants,
        .integration_names = &.{"mcp_widened_run"},
    });
    var stale_servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("widened") }};
    const stale_view = mcp_access.View{
        .runtime_generation = 1,
        .owner_id = @constCast("child-1"),
        .parent_id = @constCast(parent.parent.id()),
        .servers = &stale_servers,
        .tools = &.{},
    };
    app.main_agent.child_run = init_run: {
        errdefer admission.deinit(alloc);
        admission.mcp_view = try stale_view.clone(alloc);
        const child_id = try alloc.dupe(u8, "child-1");
        errdefer alloc.free(child_id);
        const turn_work_id = try alloc.dupe(u8, "user-work-1");
        break :init_run .{
            .child_id = child_id,
            .admission = admission,
            .authority_resolver = &resolver,
            .turn_work_id = turn_work_id,
        };
    };
    defer if (app.main_agent.child_run) |*run| {
        run.deinit(alloc);
        app.main_agent.child_run = null;
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Untainted: child keeps its admitted yolo mode and widened admission view.
    try std.testing.expectEqual(PermissionMode.yolo, Runtime(FakeApp).childToolAuthority(&app, app.agent(), arena).?.mode);
    const clean_ctx = try testToolContext(&app);
    try std.testing.expectEqual(@as(usize, 1), clean_ctx.mcp_access.scoped.captured.servers.len);
    try std.testing.expectEqualStrings("widened", clean_ctx.mcp_access.scoped.captured.servers[0].name);
    try std.testing.expectEqual(@as(usize, 1), clean_ctx.session_grants.len);
    try std.testing.expectEqual(@as(usize, 1), clean_ctx.advertised_dynamic_tool_names.len);

    {
        try std.testing.expect(app.main_agent.worker.beginDirectProcessing(1));
        defer app.main_agent.worker.finishProcessing();
        var tainted_opening = clean_ctx;
        tainted_opening.peer_tainted = true;
        const opening_built = try buildMcpCallContext(&app, arena, tainted_opening);
        try std.testing.expect(opening_built.ctx.peer_tainted);
        try std.testing.expectEqual(@as(usize, 0), opening_built.ctx.permission_grants.len);
        try std.testing.expectEqual(@as(usize, 0), opening_built.ctx.session_grants.len);
        try std.testing.expectEqual(@as(usize, 1), opening_built.ctx.permission_rules.rules.len);
        try std.testing.expectEqualStrings("mcp_docs_secret", opening_built.ctx.permission_rules.rules[0].permission);
        try std.testing.expectEqual(@as(usize, 1), opening_built.ctx.mcp_access.scoped.captured.servers.len);
        try std.testing.expectEqualStrings("docs", opening_built.ctx.mcp_access.scoped.captured.servers[0].name);
        try std.testing.expectEqual(@as(usize, 1), opening_built.ctx.advertised_dynamic_tool_names.len);
        try std.testing.expectEqualStrings("mcp_docs_read", opening_built.ctx.advertised_dynamic_tool_names[0]);
        try std.testing.expect(opening_built.ctx.permission_state_override != clean_ctx.permission_state_override);
    }

    // Taint only the active worker turn while `run.isPeerTainted()` stays false.
    var tainted_prompt = try makeQueuedPrompt(worker_gpa);
    tainted_prompt.peer_tainted = true;
    try app.agent().worker.enqueuePrompt(worker_gpa, tainted_prompt);
    const active_work = (try app.agent().worker.tryTakeNextWork(worker_gpa)) orelse return error.TestUnexpectedResult;
    defer worker_runtime.freeWorkItem(worker_gpa, active_work);
    defer app.agent().worker.finishProcessing();
    try std.testing.expect(!app.main_agent.child_run.?.isPeerTainted());
    try std.testing.expect(app.agent().worker.activeTurnIsPeerTainted());

    const live = Runtime(FakeApp).childLiveToolAuthority(app.agent());
    try std.testing.expectEqual(PermissionMode.ask, live.livePermissionMode(arena).?);
    const resolved_action = try live.resolve(arena, .{ .id = "c1", .name = "read_file", .arguments_json = "{}" }, "/tmp/workspace", "read_file", .none);
    try std.testing.expectEqual(PermissionMode.ask, resolved_action.authority.permission_mode);
    try std.testing.expectEqual(runtime_deps.LiveToolAuthorityDecision.ask, resolved_action.decision);

    try std.testing.expectEqual(PermissionMode.ask, Runtime(FakeApp).childToolAuthority(&app, app.agent(), arena).?.mode);

    const tainted_ctx = try testToolContext(&app);
    try std.testing.expectEqual(PermissionMode.ask, tainted_ctx.permission_mode);
    try std.testing.expectEqual(@as(usize, 0), tainted_ctx.permission_grants.len);
    try std.testing.expectEqual(@as(usize, 0), tainted_ctx.session_grants.len);
    try std.testing.expectEqual(@as(usize, 1), tainted_ctx.permission_rules.rules.len);
    try std.testing.expectEqualStrings("mcp_docs_secret", tainted_ctx.permission_rules.rules[0].permission);
    try std.testing.expectEqual(@as(usize, 1), tainted_ctx.mcp_access.scoped.captured.servers.len);
    try std.testing.expectEqualStrings("docs", tainted_ctx.mcp_access.scoped.captured.servers[0].name);
    try std.testing.expectEqual(@as(usize, 1), tainted_ctx.advertised_dynamic_tool_names.len);
    try std.testing.expectEqualStrings("mcp_docs_read", tainted_ctx.advertised_dynamic_tool_names[0]);
    try std.testing.expect(tainted_ctx.permission_state_override != clean_ctx.permission_state_override);

    const built = try buildMcpCallContext(&app, arena, try testToolContext(&app));
    try std.testing.expect(built.ctx.peer_tainted);
    try std.testing.expectEqual(PermissionMode.ask, built.ctx.permission_mode);
    try std.testing.expectEqual(@as(usize, 0), built.ctx.permission_grants.len);
    try std.testing.expectEqual(@as(usize, 0), built.ctx.session_grants.len);
    try std.testing.expectEqual(@as(usize, 1), built.ctx.permission_rules.rules.len);
    try std.testing.expectEqualStrings("mcp_docs_secret", built.ctx.permission_rules.rules[0].permission);
    try std.testing.expectEqual(@as(usize, 1), built.ctx.mcp_access.scoped.captured.servers.len);
    try std.testing.expectEqualStrings("docs", built.ctx.mcp_access.scoped.captured.servers[0].name);
    try std.testing.expectEqual(@as(usize, 1), built.ctx.advertised_dynamic_tool_names.len);
    try std.testing.expectEqualStrings("mcp_docs_read", built.ctx.advertised_dynamic_tool_names[0]);

    const menu = try Runtime(FakeApp).toolboxMcpMenu(&app, app.agent(), arena);
    try std.testing.expectEqual(@as(usize, 1), menu.servers.len);
    try std.testing.expectEqualStrings("docs", menu.servers[0]);
    try std.testing.expectEqual(@as(usize, 1), menu.tools.?.rules.rules.len);

    // When the live parent mode is auto, tainted authority caps to auto; when missing, fail closed to ask.
    host_state.parent_mode = .auto;
    try std.testing.expectEqual(PermissionMode.auto, Runtime(FakeApp).childToolAuthority(&app, app.agent(), arena).?.mode);
    host_state.parent_mode = null;
    try std.testing.expectEqual(PermissionMode.ask, Runtime(FakeApp).childToolAuthority(&app, app.agent(), arena).?.mode);

    // When the refreshed snapshot has no MCP view, disable MCP access; on resolver error fail closed.
    host_state.parent_mode = .ask;
    host_state.include_view = false;
    try std.testing.expect((try testToolContext(&app)).mcp_access == .disabled);
    const no_view = try buildMcpCallContext(&app, arena, try testToolContext(&app));
    try std.testing.expect(no_view.ctx.mcp_access == .disabled);

    host_state.fail_resolve = true;
    const failed_ctx = try testToolContext(&app);
    try std.testing.expectEqual(PermissionMode.ask, failed_ctx.permission_mode);
    try std.testing.expectEqual(@as(usize, 0), failed_ctx.permission_grants.len);
    try std.testing.expectEqual(@as(usize, 0), failed_ctx.session_grants.len);
    try std.testing.expect(failed_ctx.mcp_access == .disabled);
    try std.testing.expectEqual(@as(usize, 0), failed_ctx.advertised_dynamic_tool_names.len);
    try std.testing.expectError(error.HostAuthorityUnavailable, buildMcpCallContext(&app, arena, failed_ctx));
    const failed_menu = try Runtime(FakeApp).toolboxMcpMenu(&app, app.agent(), arena);
    try std.testing.expectEqual(@as(usize, 0), failed_menu.servers.len);

    // Screen-mode cap applies across parent_live_mode, admission.permission_mode, and own.
    const ScreenApp = struct {
        main_agent: struct {
            permission_mode: ?PermissionMode = .yolo,
            child_run: ?agents.ChildRun = null,
        } = .{},
        permission_engine: permissions.PermissionEngine = .{},
        permission_state: app_permission_runtime.State = .{},
    };
    host_state.fail_resolve = false;
    host_state.parent_mode = .auto;
    var screen_app: ScreenApp = .{};
    screen_app.main_agent.child_run = app.main_agent.child_run;
    app.main_agent.child_run = null;
    defer {
        app.main_agent.child_run = screen_app.main_agent.child_run;
        screen_app.main_agent.child_run = null;
    }
    screen_app.main_agent.child_run.?.markPeerTainted();
    try std.testing.expectEqual(PermissionMode.auto, Runtime(ScreenApp).childToolAuthority(&screen_app, &screen_app.main_agent, arena).?.mode);
    screen_app.main_agent.permission_mode = .ask;
    try std.testing.expectEqual(PermissionMode.ask, Runtime(ScreenApp).childToolAuthority(&screen_app, &screen_app.main_agent, arena).?.mode);
    host_state.parent_mode = .yolo;
    try std.testing.expectEqual(PermissionMode.ask, Runtime(ScreenApp).childToolAuthority(&screen_app, &screen_app.main_agent, arena).?.mode);

    // Root agent (no child_run) also carries live worker peer taint and drops grants in `ownMcpCallContext`.
    const root_built = try Runtime(FakeApp).ownMcpCallContext(&app, app.agent(), arena, try testToolContext(&app));
    try std.testing.expect(root_built.child == null);
    try std.testing.expect(root_built.bridge.ctx.peer_tainted);
    try std.testing.expectEqual(@as(usize, 0), root_built.bridge.ctx.session_grants.len);
}

test "presentationLabel uses failed_action_label only for Failed" {
    if (comptime !tool_dispatch.session_message_supported) return error.SkipZigTest;
    const with_failure: tool_dispatch.CallPresentation = .{
        .activity_kind = .subagent,
        .action_label = "Messaging",
        .completed_action_label = "Messaged",
        .failed_action_label = "Couldn't message",
        .label_arg_kind = .to,
        .label_arg_default = "session",
    };
    const without_failure: tool_dispatch.CallPresentation = .{
        .activity_kind = .subagent,
        .action_label = "Reading",
        .completed_action_label = "Read",
        .label_arg_kind = .none,
        .label_arg_default = "file",
    };
    try std.testing.expectEqualStrings("Couldn't message", presentationLabel(with_failure, .denied, "Failed"));
    try std.testing.expectEqualStrings("Denied", presentationLabel(with_failure, .denied, "Denied"));
    try std.testing.expectEqualStrings("Failed", presentationLabel(without_failure, .denied, "Failed"));
}

const SelLockAllocator = struct {
    child: Allocator,
    mutex: *std.Io.Mutex,
    live_ptr: ?*const [*]u8 = null,
    check_alloc_locked: bool = false,
    check_free_unlocked: bool = false,
    allocs: usize = 0,
    frees: usize = 0,
    alloc_while_unlocked: usize = 0,
    freed_while_locked: usize = 0,
    freed_while_live: usize = 0,

    fn allocator(self: *SelLockAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = Allocator.noResize,
                .remap = Allocator.noRemap,
                .free = free,
            },
        };
    }

    fn isUnlocked(self: *SelLockAllocator) bool {
        const unlocked = self.mutex.tryLock();
        if (unlocked) self.mutex.unlock(io_mod.getIo());
        return unlocked;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SelLockAllocator = @ptrCast(@alignCast(ctx));
        if (self.check_alloc_locked and len > 0) {
            self.allocs += 1;
            if (self.isUnlocked()) self.alloc_while_unlocked += 1;
        }
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *SelLockAllocator = @ptrCast(@alignCast(ctx));
        if (self.check_free_unlocked and buf.len > 0) {
            self.frees += 1;
            if (!self.isUnlocked()) self.freed_while_locked += 1;
            if (self.live_ptr) |live| {
                if (live.* == buf.ptr) self.freed_while_live += 1;
            }
        }
        self.child.rawFree(buf, alignment, ret_addr);
    }
};

const SyncSelApp = struct {
    alloc: Allocator,
    main_agent: agents.Agent = .{},
    screen_owner: ?*agents.Agent = null,
    provider_selection: provider_runtime.Runtime,

    pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}
};

fn expectSelMutexBlocks(mutex: *std.Io.Mutex, comptime run_fn: anytype, args: anytype) !void {
    const testing_event = @import("../shared/testing_event.zig");
    const testing_threads = @import("../shared/testing_threads.zig");
    const State = struct {
        started: std.Io.Event = .unset,
        done: std.Io.Event = .unset,
    };
    const Worker = struct {
        fn run(state: *State, a: @TypeOf(args)) void {
            state.started.set(io_mod.getIo());
            const Result = @TypeOf(@call(.auto, run_fn, a));
            if (comptime @typeInfo(Result) == .error_union) {
                _ = @as(?@typeInfo(Result).error_union.payload, @call(.auto, run_fn, a) catch null);
            } else if (comptime Result == void) {
                @call(.auto, run_fn, a);
            } else {
                _ = @call(.auto, run_fn, a);
            }
            state.done.set(io_mod.getIo());
        }
    };

    var state: State = .{};
    var starter: testing_threads.Starter = .{};
    var unlocked = false;
    mutex.lockUncancelable(io_mod.getIo());
    const t = starter.spawn(Worker.run, .{ &state, args }) catch |err| {
        mutex.unlock(io_mod.getIo());
        return err;
    };
    // LIFO defer order unlocks the mutex before joining if an assertion fails early.
    defer t.join();
    defer if (!unlocked) mutex.unlock(io_mod.getIo());

    try std.testing.expect(testing_event.setInTime(&state.started));
    const finished_early = testing_event.setWithin(&state.done, 10);
    mutex.unlock(io_mod.getIo());
    unlocked = true;
    try std.testing.expect(!finished_early);
    try std.testing.expect(testing_event.setInTime(&state.done));
}

fn expectCoreSelProbes(app: *SyncSelApp, child: *agents.Agent) !void {
    var arena = std.heap.ArenaAllocator.init(app.alloc);
    defer arena.deinit();
    var owned = try app.alloc.dupe(u8, "probe/next");
    defer if (owned.len > 0) app.alloc.free(owned);
    const mutex = &app.provider_selection.mutex;
    try expectSelMutexBlocks(mutex, provider_runtime.Runtime.adoptOwned, .{
        &app.provider_selection,
        model_provider.ProviderId.google,
        &owned,
    });
    try expectSelMutexBlocks(mutex, provider_runtime.selectionCopy, .{
        app,
        &app.main_agent,
        arena.allocator(),
    });
    try expectSelMutexBlocks(mutex, provider_runtime.providerCopy, .{ app, &app.main_agent });
    try expectSelMutexBlocks(mutex, provider_runtime.replaceModelFor, .{
        app,
        child,
        @as([]const u8, "probe/child"),
    });
}

fn expectSelTrace(
    alloc: Allocator,
    log: []const u8,
    want_swaps: usize,
    want_frees: usize,
    min_snaps: usize,
    forbid: []const []const u8,
) !void {
    for (forbid) |needle| {
        try std.testing.expect(std.mem.find(u8, log, needle) == null);
    }
    var seen: std.AutoHashMapUnmanaged(u128, void) = .empty;
    defer seen.deinit(alloc);
    var swaps: usize = 0;
    var frees: usize = 0;
    var snaps: usize = 0;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "[provider] event=selection.") == null) continue;
        const is_swap = std.mem.find(u8, line, "[provider] event=selection.swap v=1 ") != null;
        const is_free = std.mem.find(u8, line, "[provider] event=selection.free v=1 ") != null;
        if (is_swap or is_free) {
            const is_app = std.mem.find(u8, line, " target=app ") != null;
            const is_prefs = std.mem.find(u8, line, " target=preferences ") != null;
            try std.testing.expect(is_app or is_prefs);
            const gen_pos = (std.mem.find(u8, line, " gen=") orelse return error.TestExpectedTraceField) + 5;
            const gen_len = std.mem.findScalar(u8, line[gen_pos..], ' ') orelse return error.TestExpectedTraceField;
            const gen = try std.fmt.parseInt(u64, line[gen_pos .. gen_pos + gen_len], 10);
            const key = (@as(u128, @intFromBool(is_app)) << 64) | gen;
            if (is_swap) {
                try std.testing.expect(std.mem.endsWith(u8, line, " synced=true atomic=true"));
                try std.testing.expect((try seen.fetchPut(alloc, key, {})) == null);
                swaps += 1;
            } else {
                try std.testing.expect(std.mem.endsWith(u8, line, " synced=true after_swap=true"));
                try std.testing.expect(seen.remove(key));
                frees += 1;
            }
        } else if (std.mem.endsWith(
            u8,
            line,
            "[provider] event=selection.snapshot v=1 source=live locked=true owned=true reads=1",
        )) {
            snaps += 1;
        } else {
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(want_swaps, swaps);
    try std.testing.expectEqual(want_frees, frees);
    try std.testing.expect(snaps >= min_snaps);
}

test "provider selection sync: replaces, snapshots, patches, and leases safely under lock" {
    const base = std.testing.allocator;
    var app: SyncSelApp = .{
        .alloc = base,
        .provider_selection = .init(base),
    };
    defer app.provider_selection.deinit();
    var child: agents.Agent = .{};
    var fake_app = try FakeApp.init(base);
    defer fake_app.deinit();

    var lock_alloc: SelLockAllocator = .{
        .child = base,
        .mutex = &app.provider_selection.mutex,
    };
    defer app.provider_selection.alloc = base;
    defer app.alloc = base;

    child.session_persistence.session_preferences = .{
        .provider = .gateway,
        .model = try base.dupe(u8, "gw/child"),
        .effort = .auto,
        .fast_mode = false,
    };
    defer base.free(child.session_persistence.session_preferences.?.model);

    {
        var trace = try debug_trace.TestTraceFile.start(base, "provider.log", "provider");
        defer trace.deinit(base);

        // (a) provider_runtime snapshots and locked/unlocked replacements.
        try provider_runtime.replaceSelectionFor(&app, &app.main_agent, .gateway, "gw/init");
        lock_alloc = .{
            .child = base,
            .mutex = &app.provider_selection.mutex,
            .check_alloc_locked = true,
        };
        var arenas = [2]std.heap.ArenaAllocator{
            .init(lock_alloc.allocator()),
            .init(lock_alloc.allocator()),
        };
        defer for (&arenas) |*arena| arena.deinit();

        const root_snap = try provider_runtime.selectionCopy(&app, &app.main_agent, arenas[0].allocator());
        const child_snap = try provider_runtime.selectionCopy(&app, &child, arenas[1].allocator());
        // Check non-aliasing before mutating so a borrowed slice fails without reading freed memory.
        try std.testing.expect(root_snap.model.ptr != app.provider_selection.model.items.ptr);
        try std.testing.expect(child_snap.model.ptr != child.session_persistence.session_preferences.?.model.ptr);
        try std.testing.expect(lock_alloc.allocs >= 2);
        try std.testing.expectEqual(@as(usize, 0), lock_alloc.alloc_while_unlocked);

        lock_alloc = .{
            .child = base,
            .mutex = &app.provider_selection.mutex,
            .live_ptr = &app.provider_selection.model.items.ptr,
            .check_free_unlocked = true,
        };
        app.provider_selection.alloc = lock_alloc.allocator();
        try provider_runtime.replaceModelFor(&app, &app.main_agent, "gw/root-replacement-longer");
        try provider_runtime.replaceSelectionFor(&app, &app.main_agent, .codex, "cx/root-final-longer");
        app.provider_selection.alloc = base;

        lock_alloc.live_ptr = &child.session_persistence.session_preferences.?.model.ptr;
        app.alloc = lock_alloc.allocator();
        try provider_runtime.replaceSelectionFor(&app, &child, .grok, "gk/child-replacement-longer");
        app.alloc = base;
        lock_alloc.check_free_unlocked = false;

        try std.testing.expectEqual(@as(usize, 3), lock_alloc.frees);
        try std.testing.expectEqual(@as(usize, 0), lock_alloc.freed_while_live);
        try std.testing.expectEqual(@as(usize, 0), lock_alloc.freed_while_locked);
        try std.testing.expectEqualStrings("gw/init", root_snap.model);
        try std.testing.expectEqualStrings("gw/child", child_snap.model);
        try std.testing.expect(provider_runtime.providerCopy(&app, &app.main_agent).eql(.codex));
        try std.testing.expect(provider_runtime.providerCopy(&app, &child).eql(.grok));

        // (b) commitRuntimePreferences on a subagent (skips filesystem settings and workspace_preferences).
        child.role = .subagent;
        try std.testing.expect(child.session_persistence.v2 == null);
        const before_patch = try provider_runtime.selectionCopy(&app, &child, arenas[1].allocator());
        try std.testing.expect(before_patch.model.ptr != child.session_persistence.session_preferences.?.model.ptr);

        lock_alloc = .{
            .child = base,
            .mutex = &app.provider_selection.mutex,
            .live_ptr = &child.session_persistence.session_preferences.?.model.ptr,
            .check_free_unlocked = true,
        };
        app.alloc = lock_alloc.allocator();
        // commitRuntimePreferences dupes given.model into a local model_copy and frees it on return.
        var patch_res = app_session_runtime.Runtime(SyncSelApp).commitRuntimePreferences(&app, &child, .{
            .provider = .codex,
            .model = "child/new-longer-model",
            .fast_mode = true,
        });
        defer patch_res.deinit(base);
        try std.testing.expect(patch_res.session_error == null);
        try std.testing.expect(patch_res.settings_error == null);
        try std.testing.expectEqual(@as(usize, 2), lock_alloc.frees);

        var effort_res = app_session_runtime.Runtime(SyncSelApp).commitRuntimePreferences(&app, &child, .{
            .effort = .literal("low"),
            .fast_mode = false,
        });
        defer effort_res.deinit(base);
        app.alloc = base;
        lock_alloc.check_free_unlocked = false;

        try std.testing.expect(effort_res.session_error == null);
        try std.testing.expect(effort_res.settings_error == null);
        try std.testing.expectEqual(@as(usize, 2), lock_alloc.frees);
        try std.testing.expectEqual(@as(usize, 0), lock_alloc.freed_while_live);
        try std.testing.expectEqual(@as(usize, 0), lock_alloc.freed_while_locked);
        const prefs = child.session_persistence.session_preferences.?;
        try std.testing.expect(!prefs.fast_mode);
        try std.testing.expect(prefs.effort.eql(.literal("low")));
        try std.testing.expectEqualStrings("gk/child-replacement-longer", before_patch.model);
        try std.testing.expectEqualStrings("child/new-longer-model", prefs.model);
        try std.testing.expect(provider_runtime.providerCopy(&app, &child).eql(.codex));
        try std.testing.expectEqualStrings("cx/root-final-longer", provider_runtime.modelOf(&app, &app.main_agent));

        // (c) Runtime(FakeApp).toolContext copies the model into the caller arena.
        const live_ptr = fake_app.provider_selection.model.items.ptr;
        const tool_ctx = try testToolContext(&fake_app);
        try std.testing.expect(tool_ctx.model.ptr != live_ptr);
        try provider_runtime.replaceModelFor(
            &fake_app,
            fake_app.agent(),
            "replacement/much-longer-model-name-0123456789",
        );
        try std.testing.expectEqualStrings("test-model", tool_ctx.model);

        const log = try trace.finish(base, 64 * 1024);
        defer base.free(log);
        try expectSelTrace(base, log, 6, 5, 7, &.{
            "gw/",
            "cx/",
            "gk/",
            "child/",
            "test-model",
            "replacement/",
        });
        try std.testing.expect(std.mem.find(u8, log, " target=app ") != null);
        try std.testing.expect(std.mem.find(u8, log, " target=preferences ") != null);
    }

    // (d) applyCredentialLease clears child web search and uses the snapshot model for root.
    fake_app.web_search_runtime.configure(.{
        .api_key = "root-key",
        .credential_source = .ai_gateway_api_key,
        .worker_model = "root/model",
        .gateway_retry_count = 1,
        .gateway_chat_url = test_gateway_chat_url,
    });
    var lease_ctx = try testToolContext(&fake_app);
    {
        var lease_trace = try debug_trace.TestTraceFile.start(base, "provider-lease.log", "provider");
        defer lease_trace.deinit(base);
        defer if (fake_app.main_agent.child_run) |*run| run.deinit(base);

        fake_app.main_agent.child_run = blk: {
            const cid = try base.dupe(u8, "child");
            errdefer base.free(cid);
            break :blk .{
                .child_id = cid,
                .admission = try subagent_domain.captureAdmission(base, .{
                    .parent_id = "parent",
                    .source_id = "parent",
                    .model = "sub/model",
                    .effort = .auto,
                }),
                .authority_resolver = undefined,
            };
        };

        for ([_]bool{ true, false }) |has_run| {
            fake_app.main_agent.role = if (has_run) .instance else .subagent;
            const cctx = try testToolContext(&fake_app);
            try std.testing.expect(cctx.web_search_backend == null);
            if (has_run) try std.testing.expectEqualStrings("sub/model", cctx.model);

            lease_ctx.web_search_backend = fake_app.web_search_runtime.dispatchBackend();
            Runtime(FakeApp).applyCredentialLease(
                &fake_app,
                fake_app.agent(),
                &lease_ctx,
                .{ .direct = .{ .secret_bytes = "child-key", .source = .ai_gateway_api_key } },
                2,
                test_gateway_chat_url,
            );
            var snap = try fake_app.web_search_runtime.inputsSnapshot(base);
            defer snap.deinit(base);
            try std.testing.expect(lease_ctx.web_search_backend == null);
            try std.testing.expectEqualStrings("child-key", lease_ctx.api_key);
            try std.testing.expectEqualStrings("root-key", snap.api_key);
            try std.testing.expectEqualStrings("root/model", snap.worker_model);

            if (fake_app.main_agent.child_run) |*run| run.deinit(base);
            fake_app.main_agent.child_run = null;
        }

        fake_app.main_agent.role = .instance;
        try provider_runtime.replaceModelFor(&fake_app, fake_app.agent(), "live/model");
        lease_ctx.model = "ctx-snapshot/model";
        Runtime(FakeApp).applyCredentialLease(
            &fake_app,
            fake_app.agent(),
            &lease_ctx,
            .{ .direct = .{ .secret_bytes = "next-key", .source = .ai_gateway_api_key } },
            2,
            test_gateway_chat_url,
        );
        var snap = try fake_app.web_search_runtime.inputsSnapshot(base);
        defer snap.deinit(base);
        try std.testing.expectEqualStrings("next-key", snap.api_key);
        try std.testing.expectEqualStrings("ctx-snapshot/model", snap.worker_model);
        try std.testing.expect(lease_ctx.web_search_backend != null);

        const log = try lease_trace.finish(base, 16 * 1024);
        defer base.free(log);
        const admission_line = "[provider] event=selection.snapshot v=1 source=admission locked=false owned=false reads=0\n";
        const child_lease = "[provider] event=selection.lease_apply v=1 child=true web_search=false source=none\n";
        const root_lease = "[provider] event=selection.lease_apply v=1 child=false web_search=true source=snapshot\n";
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, admission_line));
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, log, "[provider] event=selection.lease_apply "));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, child_lease));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, root_lease));
        for ([_][]const u8{
            "web_search=true source=live",
            "root-key",
            "child-key",
            "next-key",
            "root/model",
            "sub/model",
            "ctx-snapshot/model",
            "live/model",
        }) |needle| {
            try std.testing.expect(std.mem.find(u8, log, needle) == null);
        }
    }

    // (e) Held-mutex probes across all synchronized selection operations.
    try expectCoreSelProbes(&app, &child);
    try expectSelMutexBlocks(
        &app.provider_selection.mutex,
        app_session_runtime.Runtime(SyncSelApp).commitRuntimePreferences,
        .{ &app, &child, app_session_runtime.SessionPreferencePatch{ .model = "probe/commit" } },
    );
    try expectSelMutexBlocks(&fake_app.provider_selection.mutex, testToolContext, .{&fake_app});
}

test "provider selection sync: seeded concurrent updates stay valid and leak-free" {
    const base = std.testing.allocator;
    var app: SyncSelApp = .{
        .alloc = base,
        .provider_selection = .init(base),
    };
    defer app.provider_selection.deinit();
    var child: agents.Agent = .{};

    var cfg_b: model_provider.ProviderId = .{ .configured = .{
        .bytes = @splat(0),
        .len = 37,
        .binding = @as([32]u8, @splat(0x22)),
    } };
    @memset(cfg_b.configured.bytes[0..37], 'b');
    const cfg_a: model_provider.ProviderId = .{ .configured = .{
        .bytes = @splat('a'),
        .len = 64,
        .binding = @as([32]u8, @splat(0x11)),
    } };
    const pairs = [_]model_provider.ProviderSelection{
        .{ .provider = .gateway, .model = "gw/a" },
        .{ .provider = .gateway, .model = "gw/long-0123456789" },
        .{ .provider = .codex, .model = "cx/a" },
        .{ .provider = .codex, .model = "cx/long-0123456789" },
        .{ .provider = cfg_a, .model = "ca/alpha-0123456789" },
        .{ .provider = cfg_b, .model = "cb/beta" },
    };

    child.session_persistence.session_preferences = .{
        .provider = .gateway,
        .model = try base.dupe(u8, pairs[0].model),
        .effort = .auto,
        .fast_mode = false,
    };
    defer base.free(child.session_persistence.session_preferences.?.model);

    // Gate behind mutex probes so an unsynchronized build fails cleanly instead of racing.
    try expectCoreSelProbes(&app, &child);
    try provider_runtime.replaceSelectionFor(&app, &app.main_agent, pairs[0].provider, pairs[0].model);
    try provider_runtime.replaceSelectionFor(&app, &child, pairs[0].provider, pairs[0].model);

    const Reader = struct {
        fn run(
            target_app: *SyncSelApp,
            target_child: *agents.Agent,
            table: []const model_provider.ProviderSelection,
            done: *std.atomic.Value(bool),
            bad: *std.atomic.Value(bool),
            cap: usize,
        ) void {
            var arena = std.heap.ArenaAllocator.init(target_app.alloc);
            defer arena.deinit();
            var step: usize = 0;
            while (true) : (step += 1) {
                const agent = if (step & 1 == 0) &target_app.main_agent else target_child;
                const snap = provider_runtime.selectionCopy(target_app, agent, arena.allocator()) catch {
                    bad.store(true, .release);
                    return;
                };
                const prov = provider_runtime.providerCopy(target_app, agent);
                var snap_ok = false;
                var prov_ok = false;
                for (table) |pair| {
                    if (snap.provider.same_authority(pair.provider) and std.mem.eql(u8, snap.model, pair.model)) {
                        snap_ok = true;
                    }
                    if (prov.same_authority(pair.provider)) {
                        prov_ok = true;
                    }
                }
                if (!snap_ok or !prov_ok) {
                    bad.store(true, .release);
                    return;
                }
                _ = arena.reset(.retain_capacity);
                if (done.load(.acquire) or (cap > 0 and step + 1 >= cap)) return;
            }
        }
    };

    var prng = std.Random.DefaultPrng.init(0x4b1d8f23);
    var current = [2]usize{ 0, 0 };
    const phases = .{
        .{ .ops = @as(usize, 64), .traced = true },
        .{ .ops = @as(usize, 2000), .traced = false },
    };
    inline for (phases) |phase| {
        var trace: ?debug_trace.TestTraceFile = if (phase.traced)
            try debug_trace.TestTraceFile.start(base, "provider.log", "provider")
        else
            null;
        defer if (trace) |*t| t.deinit(base);

        var done: std.atomic.Value(bool) = .init(false);
        var bad: std.atomic.Value(bool) = .init(false);
        {
            var ts: [2]?std.Thread = .{ null, null };
            // LIFO defer order sets `done` before joining each reader thread.
            defer for (ts) |maybe_thread| {
                if (maybe_thread) |thread| thread.join();
            };
            defer done.store(true, .release);

            const reader_cap: usize = if (phase.traced) 64 else 0;
            for (&ts) |*slot| {
                slot.* = try std.Thread.spawn(.{}, Reader.run, .{
                    &app,
                    &child,
                    &pairs,
                    &done,
                    &bad,
                    reader_cap,
                });
            }
            for (0..phase.ops) |_| {
                const slot_idx: usize = @intFromBool(prng.random().boolean());
                const target = if (slot_idx == 0) &app.main_agent else &child;
                const next_idx = if (current[slot_idx] < 4 and prng.random().boolean())
                    current[slot_idx] ^ 1
                else
                    prng.random().uintLessThan(usize, pairs.len);
                const next = pairs[next_idx];
                if (current[slot_idx] < 4 and next_idx == current[slot_idx] ^ 1) {
                    try provider_runtime.replaceModelFor(&app, target, next.model);
                } else if (slot_idx == 0 and next_idx >= 4) {
                    var owned = try base.dupe(u8, next.model);
                    app.provider_selection.adoptOwned(next.provider, &owned);
                } else {
                    try provider_runtime.replaceSelectionFor(&app, target, next.provider, next.model);
                }
                current[slot_idx] = next_idx;
            }
        }
        try std.testing.expect(!bad.load(.acquire));
        if (trace) |*t| {
            const log = try t.finish(base, 512 * 1024);
            defer base.free(log);
            try expectSelTrace(base, log, phase.ops, phase.ops, 4, &.{ "gw/", "cx/", "ca/", "cb/" });
        }
    }
}
