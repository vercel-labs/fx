const std = @import("std");
const skill_invocation = @import("../skills/skill_invocation.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const runtime_lifecycle = @import("../agent/runtime/lifecycle.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const secret = @import("../auth/secret.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const provider_set = @import("../gateway/provider_set.zig");
const auto_classifier = @import("../permissions/auto_classifier.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const file_mutation = @import("../tooling/file_mutation.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const model_tool_schema = @import("../tooling/model_tool_schema.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const toolbox = @import("../tooling/toolbox.zig");
const permissions = @import("../permissions/permissions.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const context_contract = @import("../workspace/context_contract.zig");
const hooks = @import("../hooks/hooks.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const gateway_error_format = @import("../shared/gateway_error_format.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const types = @import("../shared/types.zig");
const session_usage = @import("../session_usage/session_usage.zig");
const io_mod = @import("../shared/io.zig");
const diff_mod = @import("../output/diff.zig");
const domain = @import("domain.zig");
const execution = @import("execution.zig");
const profiles = @import("../profiles/profiles.zig");
const authority_mod = @import("authority.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_host = @import("tool_host.zig");
const child_state = @import("child_state.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const permission_request = @import("../permissions/permission_request.zig");
const mcp_call_capability = @import("../tool_bridge/tool_bridge.zig").capability;
const mcp_call_bridge = @import("../tool_bridge/tool_bridge.zig").bridge;

const Allocator = std.mem.Allocator;

fn childModelCapabilityResolver(
    parent: ?model_capabilities.Resolver,
) ?model_capabilities.Resolver {
    return parent;
}

pub const Config = struct {
    host: *tool_host.Runtime,
    tool_context: tool_runtime.Context,
    provider_set: provider_set.Set,
    system_prompt: []const u8,
    model_prompt_overlay: ?[]const u8 = null,
    skill_catalog: skill_invocation.Catalog = .{ .skills = &.{} },
    /// The built-in tools the parent offers through toolbox; the child offers
    /// those of them its profile allows.
    toolbox_behind: []const []const u8 = &toolbox.default_behind,
    /// Reads the tool names the child's first toolbox menu lists for the
    /// servers of its view; null lists them by name.
    mcp_tool_names: ?toolbox.ToolNamesReader = null,
    advertised_tool_names: []const []const u8 = &.{},
    advertised_functions: []const model_tool_schema.FunctionSchema = &.{},
    custom_tool_guidance: []const u8 = "",
    context_registry: context_contract.Registry,
    context_enabled: bool,
    project_context: []const u8 = "",
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
    /// The parent's capture target while `experimental.workspace_capture` is
    /// on; the child's own session receives its captures (D98).
    workspace_capture: ?turn_capture.Target = null,
    /// The parent's hooks runtime, or null when hooks run nowhere on this surface.
    user_hooks: ?*runtime_lifecycle.UserHooksRuntime = null,
    /// The surface's rule for the credential of a child's route, the one its
    /// main agent uses. Without one, a child whose parent's credential does
    /// not authorize its route reads that route's own sign-in.
    route_credential: ?RouteCredential = null,
    /// When the parent's credential in `tool_context` is due for a refresh;
    /// null when never. Only `route_credential` reads it.
    credential_refresh_after_ms: ?i64 = null,
    /// Per-request retry budget in milliseconds from a request's first failure.
    /// `fx ask` passes its own budget; ACP and libfx pass null to retry
    /// transient failures without a time cap.
    recovery_retry_budget_ms: ?u64,
    omit_reasoning_summary: bool = false,
};

pub const RouteCredentialError = auth_runtime.CredentialPreparationError || error{ProviderCredentialUnavailable};

/// A credential a turn would send as it is.
pub const CredentialInUse = struct {
    source: ?types.CredentialSource,
    token: []const u8,
    refresh_after_ms: ?i64,
    account_id: ?[]const u8 = null,
    gateway_team: ?[]const u8 = null,
};

/// The credential for a child's route. ACP gives its main agent's rule
/// (`server.prepareChildCredentialForRoute`), so a libfx child sends the host
/// marker on a route its host manages and the host's key on Gateway.
const RouteCredential = struct {
    context: *anyopaque,
    /// `copy` is the parent's credential as the child holds it, the one it
    /// sends unless its route needs another; null keeps it. A value is the
    /// caller's, allocated with `alloc`. A sign-in refresh goes through
    /// `transport`, which the child's cancel stops.
    /// `error.ProviderCredentialUnavailable` means the route has no credential.
    prepare_fn: *const fn (
        context: *anyopaque,
        alloc: Allocator,
        transport: oauth_transport.Provider,
        provider: model_provider.ProviderId,
        copy: CredentialInUse,
    ) RouteCredentialError!?credentials.Credential,
};

const Context = struct {
    config: Config,
    turn: *execution.TurnContext,
    admission: domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
    subagent_id: u64,
    turn_outcome: ?types.TurnPresentationOutcome = null,
    refreshed_credential: ?credentials.Credential = null,
    /// Guards the sign-in in `config.tool_context`, which a refresh on the
    /// run's thread replaces while a command's `fx mcp call` reads it.
    credential_mutex: std.Io.Mutex = .init,
    /// This run as the agent its commands' `fx mcp call` acts for, or 0
    /// where no bridge exists (`McpCallRun`).
    mcp_call: McpCallRun = .{},
    /// Whether this run offers `ask_user_question` (directly or behind
    /// toolbox) after projection and profile filtering.
    questions_answerable: bool = false,

    fn toolContext(self: *Context) tool_runtime.Context {
        var result = self.config.tool_context;
        result.worker = self.turn.workerRuntime();
        result.session = self.turn.sessionRuntime();
        result.cancel_flag = self.cancel;
        result.permission_mode = self.admission.permission_mode;
        result.permission_grants = self.admission.grants;
        result.session_grants = self.admission.grants;
        result.permission_rules = self.admission.rules;
        result.permission_state_override = &self.admission.permission_state;
        result.advertised_dynamic_tool_names = self.admission.integration_names;
        result.mcp_access = if (self.admission.mcp_view) |*view|
            .{ .scoped = .{ .captured = view } }
        else
            .disabled;
        result.subagent_host = self.config.host;
        result.subagent_caller_id = self.turn.child_id;
        result.session_child_capability = self.turn.childCapability() catch null;
        result.interactive = false;
        result.questions_go_to_parent = true;
        result.remote_setup_allowed = false;
        result.output_chunk_ctx = self;
        result.on_output_chunk = pushLiveOutputChunk;
        // A child's tool calls are no rows of the parent's, so neither are
        // the calls its commands make, nor their status lines or progress.
        result.nested_tool_lifecycle = null;
        result.command_status = null;
        result.mcp_progress = null;
        result.tool_progress = null;
        result.web_search_progress = null;
        result.web_fetch_progress = null;
        result.model_capability_resolver = childModelCapabilityResolver(
            result.model_capability_resolver,
        );
        result.lifecycle_scope = .{
            .kind = .subagent,
            .workspace_root = result.workspace_root,
            .session_id = self.turn.child_id,
            .subagent_id = self.subagent_id,
        };
        // Every child of this engine is in the one host of the chat's agent
        // (`subagent_host` above), so its own name is its whole path.
        result.program_identity = .{
            .session_id = self.config.tool_context.programIdentity().session_id,
            .agent = self.turn.child_name,
        };
        result.agent_trace = .{ .kind = .subagent, .parent_session_id = self.admission.parent_id };
        // Never the parent's: the child's commands act for the child.
        result.mcp_call_agent = if (self.mcp_call.id != 0)
            .{ .context = @ptrCast(self), .id = self.mcp_call.id, .open_fn = openMcpCall }
        else
            null;
        return result;
    }
};

/// A subagent's run outside the terminal app, as the agent its commands'
/// `fx mcp call` acts for. The child is checked by its parent only inside a
/// run, whose context lives as long as the run, so each run is an agent of
/// its own: during it, a command's call is checked as the child's own direct
/// call then, and asks the parent as such a call does; when it ends, the
/// bridge lets the calls of its commands go, and a later call is refused.
const McpCallRun = struct {
    id: u32 = 0,
    /// Set when the run ends, before the bridge hears it.
    ended: std.atomic.Value(bool) = .init(false),
    /// Requests that ask the parent now.
    asking: std.atomic.Value(u32) = .init(0),

    fn start(self: *McpCallRun) void {
        if (comptime !mcp_call_bridge.supported) return;
        self.id = mcp_call_capability.nextAgentId();
    }

    /// The run ends: a request that asks the parent hears no answer, and this
    /// returns once no request of the run's commands uses the run.
    fn end(self: *McpCallRun, turn: *execution.TurnContext) void {
        if (comptime !mcp_call_bridge.supported) return;
        if (self.id == 0) return;
        self.ended.store(true, .seq_cst);
        if (self.asking.load(.seq_cst) > 0) {
            debug_trace.logf("mcp-call", "subagent run ended while a command's fx mcp call asked its parent; the question is dropped dropped=bridge_approval", .{});
            // The run's own work is done, and the run's worker ends with it.
            // A hosted run's worker is the app's child agent's, which the
            // app's own end of the agent stops.
            if (turn.hosted_worker == null) turn.worker.requestStop();
        }
        mcp_call_bridge.agentEnded(self.id);
    }
};

fn mcpCallStopped(context: *const Context, cancel: ?*std.atomic.Value(bool)) bool {
    return context.mcp_call.ended.load(.seq_cst) or
        context.cancel.load(.seq_cst) or
        (cancel != null and cancel.?.load(.acquire));
}

fn buildMcpCallContext(context: *Context, arena: Allocator, cancel: ?*std.atomic.Value(bool), ctx: *tool_runtime.Context) anyerror!void {
    if (mcpCallStopped(context, cancel)) return error.AgentEnded;
    {
        context.credential_mutex.lockUncancelable(io_mod.getIo());
        defer context.credential_mutex.unlock(io_mod.getIo());
        ctx.* = context.toolContext();
        ctx.api_key = try arena.dupe(u8, ctx.api_key);
        ctx.gateway_team = if (ctx.gateway_team) |team| try arena.dupe(u8, team) else null;
        ctx.account_id = if (ctx.account_id) |id| try arena.dupe(u8, id) else null;
    }
    const snap = context.turn.resolveLiveAuthority(arena) catch |err|
        return if (err == error.ChildNotAttached) error.AgentEnded else err;
    if (mcpCallStopped(context, cancel)) return error.AgentEnded;
    ctx.permission_mode = snap.permission_mode;
    ctx.permission_rules = snap.rules;
    ctx.permission_grants = snap.grants;
    ctx.session_grants = snap.grants;
    const state = try arena.create(@TypeOf(snap.permission_state));
    state.* = snap.permission_state;
    ctx.permission_state_override = state;
    ctx.advertised_dynamic_tool_names = snap.integrations;
    if (snap.mcp_view == null) ctx.mcp_access = .disabled;
    // Its prompts go to the parent, as the child's own direct calls' do.
    const asker = try arena.create(RunAsker);
    asker.* = .{ .context = context };
    ctx.permission_prompter = .{ .context = @ptrCast(asker), .request_fn = RunAsker.request };
    // No command of its own, and no part of the run's cancel.
    ctx.mcp_call_agent = null;
    ctx.cancel_flag = null;
}

/// Runs on a bridge thread: one request's check and call, built from the
/// run's context now, with its own copy of the sign-in and live authority.
fn openMcpCall(raw: *anyopaque, arena: Allocator, opening: mcp_call_capability.Opening) anyerror!mcp_call_capability.Capability {
    const context: *Context = @ptrCast(@alignCast(raw));
    var bridge: tool_runtime.BridgeContext = .{ .ctx = undefined };
    try buildMcpCallContext(context, arena, opening.cancel, &bridge.ctx);
    return tool_runtime.openBridgeRequest(arena, bridge, opening);
}

/// The child's prompter, which a run's end can stop (`McpCallRun.end`).
const RunAsker = struct {
    context: *Context,

    fn request(
        raw: *anyopaque,
        alloc: Allocator,
        request_value: permission_request.PermissionRequest,
        call: types.ToolCall,
        review: ?*const diff_mod.FileReview,
        grants: ?[]const types.PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const self: *RunAsker = @ptrCast(@alignCast(raw));
        const bridge_run = &self.context.mcp_call;
        _ = bridge_run.asking.fetchAdd(1, .seq_cst);
        defer _ = bridge_run.asking.fetchSub(1, .seq_cst);
        if (bridge_run.ended.load(.seq_cst)) return error.PermissionPromptUnavailable;
        return self.context.turn.permissionPrompter().request(alloc, request_value, call, review, grants);
    }
};

pub fn run(
    config: Config,
    turn: *execution.TurnContext,
    message: domain.QueuedMessage,
    admission: domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    @branchHint(.cold);
    var arena_state = std.heap.ArenaAllocator.init(turn.alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const arena = arena_state.allocator();
    var routed_credential: ?credentials.Credential = null;
    defer if (routed_credential) |*credential| credential.deinit(turn.alloc);
    var routed_config = config;
    const provider = config.provider_set.select(admission.provider);
    routed_config.tool_context.agent_stream_provider = provider.agent_stream_or_unavailable();
    routed_config.tool_context.permission_reviewer_provider = provider.permission_reviewer;
    routed_config.tool_context.auto_classifier = auto_classifier.Classifier.disabled();
    // The child's cancel ends its refresh before the refresh sends.
    var transport: oauth_transport.Cancellable = .{
        .inner = config.tool_context.oauth_transport,
        .cancel_flag = cancel,
        .cancel_until_sent = true,
    };
    if (config.route_credential) |rule| {
        const copy: CredentialInUse = .{
            .source = config.tool_context.credential_source,
            .token = config.tool_context.api_key,
            .refresh_after_ms = config.credential_refresh_after_ms,
            .account_id = config.tool_context.account_id,
            .gateway_team = config.tool_context.gateway_team,
        };
        routed_credential = rule.prepare_fn(rule.context, turn.alloc, transport.provider(), admission.provider, copy) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Cancelled => return error.Cancelled,
            error.ProviderCredentialUnavailable => {
                turn.setFailureDiagnostic("model_credential_missing", admission.model);
                return error.ProviderFailed;
            },
            else => {
                turn.setFailureDiagnostic("model_credential_resolution_failed", @errorName(err));
                return error.ProviderFailed;
            },
        };
    } else if (admission.provider == .configured or !model_provider.authorizesCredential(
        admission.provider,
        config.tool_context.credential_source,
    )) {
        routed_credential = auth_runtime.prepareCredential(
            turn.alloc,
            transport.provider(),
            config.tool_context.secret_store,
            admission.provider,
            config.tool_context.credential_source,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.Cancelled) return error.Cancelled;
            turn.setFailureDiagnostic("model_credential_resolution_failed", @errorName(err));
            return error.ProviderFailed;
        };
        if (routed_credential == null) {
            turn.setFailureDiagnostic("model_credential_missing", admission.model);
            return error.ProviderFailed;
        }
    }
    if (routed_credential) |*credential| {
        routed_config.tool_context.api_key = credential.token;
        routed_config.tool_context.gateway_team = credential.gatewayTeam();
        routed_config.tool_context.credential_source = credential.source;
        routed_config.tool_context.account_id = credential.accountId();
    }
    // The child's turn starts from its parent's settings, with the effort its
    // admission chose. Both speed modes follow the child's admission and stay
    // capped by the parent's current turn settings, so a different child model
    // does not inherit speed and a parent without speed caps a resumed child.
    // The copy owns its lists, in the run's arena.
    const parent_settings = config.tool_context.agent_settings;
    const child_settings = try worker_runtime.AgentTurnSettings.forChild(arena, parent_settings, .{
        .effort = admission.effort,
        .fast_mode = parent_settings.fast_mode and admission.fast_mode,
        .ultrafast_allowed = admission.ultrafast_mode,
    });
    routed_config.tool_context.model = admission.model;
    routed_config.tool_context.provider = admission.provider;
    routed_config.tool_context.agent_settings = child_settings;
    routed_config.tool_context.provider_capabilities = config.provider_set.select(admission.provider).capabilities;
    debug_trace.logf(
        "subagent",
        "child turn routed child_id={s} provider={s} model={s} effort={s}",
        .{
            turn.child_id orelse "unknown",
            @tagName(admission.provider),
            admission.model,
            admission.effort.label(),
        },
    );
    if (!routed_config.tool_context.provider_capabilities.fx_search) {
        routed_config.tool_context.web_search_backend = null;
        routed_config.tool_context.web_search_runtime_ready = false;
    }
    const trace_context = debug_trace.TraceContext{
        .turn_id = debug_trace.nextTurnId(),
        .subagent_id = debug_trace.nextSubagentId(),
    };
    if (!turn.workerRuntime().beginDirectProcessing(trace_context.turn_id)) {
        return error.ProviderFailed;
    }
    defer turn.workerRuntime().finishProcessing();
    // The run's worker runs only this work, and its begin spent the worker's
    // own cancel: a stop that came first still holds the work's flag, so
    // the turn begins stopped (RULES D6). The child's session keeps the stop
    // by the slot's flag (`watchChildCancel`).
    if (cancel.load(.seq_cst)) turn.workerRuntime().requestCancel();
    var context = Context{
        .config = routed_config,
        .turn = turn,
        .admission = admission,
        .cancel = cancel,
        .subagent_id = trace_context.subagent_id,
    };
    // The parent's runtime outlives this frame, as the one `fx acp` holds does, so a command this run
    // yielded must not call back into `context` after return.
    defer if (context.refreshed_credential) |*credential| credential.deinit(turn.alloc);
    // Declared after the deinit above, so it runs first: no field of `context` changes before it is detached.
    defer if (routed_config.tool_context.managed_executions) |runtime| runtime.detachOutputContext(@ptrCast(&context));
    context.mcp_call.start();
    // Declared last, so it runs first: the calls of the run's commands use `context`.
    defer context.mcp_call.end(turn);
    turn.workspace_capture = config.workspace_capture;
    turn.capture_cancel = cancel;
    // Name the turn before opening its log turn so `open_owner` keeps cancels (D108).
    const turn_cancel = watchChildCancel(&context);
    turn.beginTurn() catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        turn.setFailureDiagnostic("turn_open_failed", @errorName(err));
        return error.ProviderFailed;
    };
    // The child has done work in this run, whatever its replies report: the
    // run's `subagents` result lists it (`usage_ledger.zig`).
    if (turn.child_id) |child_id| try config.host.noteChildTurnStarted(child_id, turn.child_name);
    const history = try turn.sessionRuntime().snapshotHistory(arena);
    const prompt = worker_runtime.QueuedPrompt{
        .turn_id = trace_context.turn_id,
        // The parent's message opens the child's turn. The child trusts only
        // the user's words the parent passes down in the config below.
        .author = .parent,
        .prompt = try arena.dupe(u8, message.content),
        .images = &.{},
        .model = try arena.dupe(u8, admission.model),
        // The child's own provider decides its routing, not its parent's
        // (`AgentTurnSettings.gatewayRouting`).
        .provider = admission.provider,
        .api_key = try arena.dupe(u8, routed_config.tool_context.api_key),
        .gateway_team = if (routed_config.tool_context.gateway_team) |team|
            try arena.dupe(u8, team)
        else
            null,
        .credential_source = routed_config.tool_context.credential_source,
        .account_id = if (routed_config.tool_context.account_id) |account_id|
            try arena.dupe(u8, account_id)
        else
            null,
        .permission_mode = admission.permission_mode,
        .history = history,
        .grants = try types.dupePermissionGrantSlice(arena, admission.grants),
        .agent_settings = child_settings,
    };
    // The profile the child started in, cached when its admission resolved.
    // The child is shown only the built-in tools it allows, the ones its live
    // authority lets it call.
    const profile = childProfile(turn.live_authority, turn.child_id);
    const child_tool_names = try childToolNames(
        arena,
        config.advertised_tool_names,
        config.tool_context.tool_registry,
        .{ .profile = .{ .value = profile, .behind = config.toolbox_behind } },
    );
    const child_functions = try childFunctions(
        arena,
        config.advertised_functions,
        config.tool_context.tool_registry,
        .{ .profile = .{ .value = profile, .behind = config.toolbox_behind } },
    );
    // Its toolbox lists, finds, and opens only the tools behind it that the
    // profile allows, as it is sent only those it allows directly.
    const child_behind = try childToolNames(
        arena,
        config.toolbox_behind,
        config.tool_context.tool_registry,
        .{ .profile = .{ .value = profile, .behind = config.toolbox_behind } },
    );
    context.questions_answerable = childOffersQuestionTool(
        config.tool_context.tool_registry,
        child_tool_names,
        child_behind,
    );
    // This engine never gives a child subagents of its own, so main
    // started every child it runs.
    const child_prompt = try childPrompt(
        arena,
        profile,
        config.system_prompt,
        .{ .name = turn.child_name orelse turn.child_id orelse "subagent", .parent = profiles.main_name },
        message.system_prompt_overlay,
    );
    debug_trace.eventf(
        "subagent",
        "trace_identity",
        trace_context,
        "child_id={s} parent_id={s} work_id={s}",
        .{
            turn.child_id orelse "unknown",
            admission.parent_id,
            turn.active_work_id orelse "unknown",
        },
    );
    // The child's toolbox menu lists the MCP servers its view may use.
    var toolbox_arena_state = std.heap.ArenaAllocator.init(turn.alloc);
    defer toolbox_arena_state.deinit();
    const arena_for_toolbox = toolbox_arena_state.allocator();
    const deps = runtimeDeps(&context, turn_cancel);
    agent_runtime.processAgentPrompt(
        &turn.sessionRuntime().agent,
        &deps,
        null,
        .{
            .view = config.lifecycle_view,
            .scope = .{
                .kind = .subagent,
                .workspace_root = config.tool_context.workspace_root,
                .session_id = turn.child_id,
                .subagent_id = trace_context.subagent_id,
            },
            .outcome_allocator = turn.alloc,
            .user_hooks = config.user_hooks,
            .trust_required = true,
            .parent_session_id = admission.parent_id,
            // The same chat and name as the child's programs get (`Context.toolContext`).
            .program_identity = .{
                .session_id = config.tool_context.programIdentity().session_id,
                .agent = turn.child_name,
            },
        },
        .{
            .system_prompt = child_prompt.system_prompt,
            .subagent_context = child_prompt.subagent_context,
            .model_prompt_overlay = config.model_prompt_overlay,
            .skill_catalog = config.skill_catalog,
            .toolbox_behind = child_behind,
            .toolbox_mcp_servers = try viewServerNames(
                arena_for_toolbox,
                if (admission.mcp_view) |*view| view else null,
            ),
            .toolbox_mcp_tools = childMenuTools(
                config.mcp_tool_names,
                context.turn.liveToolAuthorityProvider().livePermissionMode(arena_for_toolbox) orelse admission.permission_mode,
                admission.rules,
            ),
            .gateway_retry_count = config.tool_context.gateway_retry_count,
            .advertised_tool_names = child_tool_names,
            .advertised_functions = child_functions,
            .provider_capabilities = config.provider_set.select(admission.provider).capabilities,
            .custom_tool_guidance = config.custom_tool_guidance,
            .agent_step_limit = config.tool_context.agent_step_limit,
            .cancel_flag = cancel,
            .recovery_retry_budget_ms = config.recovery_retry_budget_ms,
            .omit_reasoning_summary = config.omit_reasoning_summary,
            .workspace_root = config.tool_context.workspace_root,
            .access_scope = config.tool_context.access_scope,
            .origin = .subagent,
            .root_user_intent_context = message.root_user_intent_context,
            .root_user_messages = message.root_user_messages,
            .root_user_evidence_complete = message.root_user_evidence_complete,
            .session_child_capability = turn.childCapability() catch null,
            .subagent_id = trace_context.subagent_id,
            .subagent_name = turn.child_name orelse "",
            .trace_chat = config.tool_context.trace_chat,
            .context_limits = config.tool_context.context_limits,
        },
        prompt,
    ) catch |err| {
        const mapped: execution.ServiceError = switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Cancelled => error.Cancelled,
            else => error.ProviderFailed,
        };
        turn.setFailureDiagnostic("agent_turn_failed", @errorName(err));
        debug_trace.eventf("subagent", "child_execution_failed", trace_context, "child_id={s} err={t}", .{ turn.child_id orelse "unknown", err });
        return mapped;
    };
    return finalRunOutcome(context.turn_outcome);
}

fn finalRunOutcome(outcome: ?types.TurnPresentationOutcome) error{ProviderFailed}!execution.RunOutcome {
    return switch (outcome orelse return error.ProviderFailed) {
        .completed => .completed,
        .failed => error.ProviderFailed,
        .interrupted, .paused => .paused,
    };
}

test "subagent finalization preserves every outcome and fails closed on absence" {
    const cases = [_]struct {
        outcome: ?types.TurnPresentationOutcome,
        expected: error{ProviderFailed}!execution.RunOutcome,
    }{
        .{ .outcome = .completed, .expected = .completed },
        .{ .outcome = .failed, .expected = error.ProviderFailed },
        .{ .outcome = .interrupted, .expected = .paused },
        .{ .outcome = .paused, .expected = .paused },
        .{ .outcome = null, .expected = error.ProviderFailed },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, finalRunOutcome(case.outcome));
    }
}

/// The profile child `child_id` started in, cached when its admission resolved.
pub fn childProfile(resolver: ?*authority_mod.Resolver, child_id: ?[]const u8) ?*const profiles.Profile {
    const value = resolver orelse return null;
    const cache = value.profiles orelse return null;
    return cache.find(child_id orelse return null);
}

/// Who a subagent is, for its system prompt: its own name, and the name of
/// the agent that started it, `main` unless that is another subagent.
pub const Role = struct { name: []const u8, parent: []const u8 };

/// A child's prompt split at the cache boundary: `system_prompt` is shared by
/// every child in the same profile (before breakpoint 1), while
/// `subagent_context` carries its name, parent, and `<subagent_instructions>`
/// overlay (after breakpoint 2).
const ChildPrompt = struct {
    system_prompt: []const u8,
    subagent_context: []const u8,
};

pub fn childPrompt(
    alloc: Allocator,
    profile: ?*const profiles.Profile,
    base: []const u8,
    role: Role,
    overlay: []const u8,
) Allocator.Error!ChildPrompt {
    const system_prompt = if (profile) |value| try profiles.systemPrompt(alloc, value, base) else base;
    const role_block = try alloc.print(
        "<subagent_role>\nYou are the subagent \"{s}\", started by \"{s}\". When work it gives you " ++
            "ends, your output becomes your report, which reaches it on its own unless it asked to hear only of " ++
            "failures. To message it sooner, for example when the " ++
            "user asks you to tell {s} something, call the subagent tool with action \"message\" and agent " ++
            "\"parent\", if you have that tool. Your questions go to {s}, never the user: ask_user_question sends " ++
            "them to it, and its answer comes back as a message.\n</subagent_role>",
        .{ role.name, role.parent, role.parent, role.parent },
    );
    const subagent_context = if (overlay.len == 0)
        role_block
    else
        try alloc.print(
            "{s}\n\n<subagent_instructions>\n{s}\n</subagent_instructions>",
            .{ role_block, overlay },
        );
    return .{ .system_prompt = system_prompt, .subagent_context = subagent_context };
}

/// Which built-in tools a child is shown. MCP and dynamic tools follow its
/// integrations instead.
pub const Shown = union(enum) {
    /// The old engine's: the ones its profile allows, never `subagent`,
    /// because it has no host for a child's own subagents. `behind` names
    /// the built-in tools the run offers through toolbox.
    profile: struct { value: ?*const profiles.Profile, behind: []const []const u8 },
    /// The interactive app's: the ones its run was admitted with, its
    /// parent's narrowed by its profile, so it is never shown a tool its
    /// parent lacks. `subagent` is among them
    /// only once it has its own host to start subagents on.
    admitted: struct { tools: []const []const u8, starts_subagents: bool },
};

fn childSees(registry: tool_dispatch.Registry, shown: Shown, name: []const u8) bool {
    const subagent = std.mem.eql(u8, name, "subagent");
    switch (shown) {
        .profile => |profile| {
            if (subagent) return false;
            const value = profile.value orelse return true;
            if (registry.lookup(name) == null) return true;
            return profiles.allowsTool(value, name, profile.behind);
        },
        .admitted => |admitted| {
            if (subagent and !admitted.starts_subagents) return false;
            if (registry.lookup(name) == null) return true;
            for (admitted.tools) |tool| if (std.mem.eql(u8, tool, name)) return true;
            return false;
        },
    }
}

pub fn childToolNames(
    alloc: Allocator,
    names: []const []const u8,
    registry: tool_dispatch.Registry,
    shown: Shown,
) ![]const []const u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    for (names) |name| if (childSees(registry, shown, name)) try kept.append(alloc, name);
    return kept.items;
}

pub fn childFunctions(
    alloc: Allocator,
    functions: []const model_tool_schema.FunctionSchema,
    registry: tool_dispatch.Registry,
    shown: Shown,
) ![]const model_tool_schema.FunctionSchema {
    var kept: std.ArrayList(model_tool_schema.FunctionSchema) = .empty;
    for (functions) |function| if (childSees(registry, shown, function.name)) try kept.append(alloc, function);
    return kept.items;
}

fn childOffersQuestionTool(
    registry: tool_dispatch.Registry,
    advertised: []const []const u8,
    behind: []const []const u8,
) bool {
    if (listsQuestionTool(registry, advertised)) return true;
    return toolbox.isAdvertised(advertised) and listsQuestionTool(registry, behind);
}

fn listsQuestionTool(registry: tool_dispatch.Registry, names: []const []const u8) bool {
    for (names) |name| {
        const tool = registry.lookup(name) orelse continue;
        if (tool.executor_kind == .ask_user_question) return true;
    }
    return false;
}

fn runtimeDeps(context: *Context, turn_cancel: ?agent_runtime.AgentRuntimeDeps.TurnCancel) agent_runtime.AgentRuntimeDeps {
    return .{
        .ctx = context,
        .observer = context.config.tool_context.observer,
        .agent_stream_provider = context.config.tool_context.agent_stream_provider,
        .tool_registry = context.config.tool_context.tool_registry,
        .context_registry = context.config.context_registry,
        .context_enabled = context.config.context_enabled,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
        .finalize_turn = finalizeTurn,
        .take_steering_boundary = takeChildSteeringBoundary,
        .admit_model_request = admitChildModelRequest,
        .deliver_model_request = deliverChildModelRequest,
        .withdraw_model_request = withdrawChildModelRequest,
        .confirm_model_request = confirmChildModelRequest,
        .release_agent_terminal_lease = releaseAgentTerminalLease,
        .turn_ends_by_explicit_cancel = turnEndsByExplicitCancel,
        .stop_steering_detached_commands = stopSteeringDetachedCommands,
        .live_tool_authority = context.turn.liveToolAuthorityProvider(),
        .append_runtime_context = appendRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call_texts = validateToolCallTexts,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .check_tool_availability = checkToolAvailability,
        .resolve_unselected_mcp_tool = resolveUnselectedMcpTool,
        .request_tool_permission = requestToolPermission,
        .instruction_read_allowed = instructionReadAllowed,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermission,
        .resolve_tool_action_display_target = resolveToolActionDisplayTarget,
        .resolve_command_placement = resolveCommandPlacement,
        .describe_tool_action = describeToolAction,
        .describe_tool_action_completed = describeToolActionCompleted,
        .describe_tool_action_denied = describeToolActionDenied,
        .permission_target_for_call = permissionTargetForCall,
        .mcp_permission_for_call = mcpPermissionForCall,
        .execute_tool_call = executeToolCall,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .propagate_history_turn = propagateHistoryTurn,
        .start_workspace_capture = if (context.turn.capturesWorkspace()) startWorkspaceCapture else null,
        .reach_workspace = if (context.turn.capturesWorkspace()) reachWorkspace else null,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .propagate_grant = discardGrant,
        .push_event = pushLiveEvent,
        .push_text = pushLiveText,
        .push_tool_lifecycle = pushLiveToolLifecycle,
        .push_system_notice = pushLiveNotice,
        .save_route_recovery_status = saveRouteRecoveryStatus,
        .push_command_output_complete = pushLiveCommandOutputComplete,
        .push_http_error = captureHttpError,
        .refresh_gateway_credential = refreshGatewayCredential,
        .format_tool_execution_error = formatToolExecutionError,
        .record_usage = recordUsage,
        .sync_session_log = if (context.turn.child != null) syncSessionLog else null,
        .turn_cancel = turn_cancel,
    };
}

/// The child's own session writes the cancel's durable mark, in the child's
/// log, by its work's record (D108): a stop or a cancel that came before the
/// turn began asked for the mark of the work's turn, and the slot that holds
/// the record outlives the session. A hosted run's child agent saves its
/// turns, and wires its own.
fn watchChildCancel(context: *Context) ?agent_runtime.AgentRuntimeDeps.TurnCancel {
    const child = context.turn.child orelse return null;
    const marks = context.turn.turn_marks orelse return null;
    child.watchTurns(marks);
    child.turnBegins(context.turn.host_turn);
    return .{ .marks = marks, .turn = context.turn.host_turn };
}

fn startWorkspaceCapture(raw: *anyopaque, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.startWorkspaceCapture(fresh, step);
}

fn reachWorkspace(raw: *anyopaque, dir: []const u8, tool_name: []const u8) void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.reachWorkspace(dir, tool_name);
}

fn availableModelCapabilities(raw: *anyopaque, model: []const u8) model_capabilities.Capabilities {
    const context: *Context = @ptrCast(@alignCast(raw));
    const provider = context.config.provider_set.select(context.admission.provider);
    if (provider.model_catalog) |catalog| {
        if (catalog.lookupCapabilities(model)) |capabilities| return capabilities;
    }
    return model_capabilities.capabilitiesForModel(model);
}

fn resolveModelCapabilities(raw: *anyopaque, arena: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
    const context: *Context = @ptrCast(@alignCast(raw));
    if (context.cancel.load(.seq_cst)) return error.Cancelled;
    // Prefer the host's shared resolver: it waits for the provider catalog and
    // merges the loaded model cache, so gateway-hosted children resolve the
    // same capabilities as the parent. The provider bundle's synchronous
    // lookup is empty for providers that only fetch asynchronously (gateway),
    // which previously left every gateway child at "unknown" support.
    if (context.config.tool_context.model_capability_resolver) |resolver| {
        return resolver.resolve(arena, model);
    }
    return availableModelCapabilities(raw, model);
}

test "child runtime capability callbacks preserve fallback and child cancellation" {
    const catalog = @import("../gateway/model_catalog.zig");
    const authority = @import("authority.zig");
    const Fixture = struct {
        fetches: usize = 0,
        lookups: usize = 0,
        resolutions: usize = 0,

        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
        }
        fn fetch(raw: ?*anyopaque, _: Allocator, _: catalog.FetchInput) Allocator.Error!catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.fetches += 1;
            return .{ .failure = .{ .category = .runtime } };
        }
        fn lookup(raw: ?*anyopaque, model: []const u8) model_capabilities.Capabilities {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.lookups += 1;
            return if (std.mem.eql(u8, model, "child-model")) .{ .context_window = 32768, .max_output_tokens = 512 } else .{};
        }
        fn resolveCapabilities(raw: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.resolutions += 1;
            return if (std.mem.eql(u8, model, "child-model")) .{ .supports_vision = true, .image_input_support = .native } else .{};
        }
        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}
        fn progress(_: *anyopaque, _: types.ToolLifecycleId, _: []const u8) void {}
    };
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const root = parent.home;
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Fixture.resolve }, .{});
    defer host.deinit();
    const child = try parent.openChild("capability-child", &.{});
    defer child.close();
    var turn = try execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    var admission = try domain.captureAdmission(alloc, .{ .parent_id = parent.parent.id(), .source_id = parent.parent.id(), .model = "parent-model", .effort = .auto });
    defer admission.deinit(alloc);
    var fixture: Fixture = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var parent_cancel = std.atomic.Value(bool).init(false);
    const registry = context_contract.Registry{ .default_provider = context_contract.empty_provider };
    var context = Context{
        .config = .{
            .host = host,
            .tool_context = .{
                .workspace_root = root,
                .ignored_list_entries = &.{},
                .max_list_entries = 100,
                .max_read_file_lines = 400,
                .max_read_file_line_len = 2000,
                .max_command_output_bytes = 65536,
                .api_key = "",
                .model = "parent-model",
                .provider = .grok,
                .gateway_retry_count = 1,
                .gateway_chat_url = "",
                .agent_step_limit = 8,
                .permission_mode = .ask,
                .permission_grants = &.{},
                .permission_rules = .{},
                .worker = turn.workerRuntime(),
                .session = turn.sessionRuntime(),
                .output_chunk_ctx = &fixture,
                .on_output_chunk = Fixture.output,
                .cancel_flag = &parent_cancel,
            },
            .provider_set = .{ .gateway = .{ .model_catalog = .{ .context = &fixture, .fetch_fn = Fixture.fetch } }, .codex = .{}, .grok = .{}, .google = .{} },
            .system_prompt = "",
            .context_registry = registry,
            .context_enabled = false,
            .recovery_retry_budget_ms = null,
        },
        .turn = &turn,
        .admission = admission,
        .cancel = &cancel,
        .subagent_id = 1,
    };
    // The work's slot holds its cancels (`managed_owner.zig` Slot.turn_marks).
    const session_adapter = @import("../session/session_adapter.zig");
    var work_marks: session_adapter.TurnMarks = .{};
    turn.turn_marks = &work_marks;
    turn.host_turn = 3;
    const deps = runtimeDeps(&context, watchChildCancel(&context));
    // The child's session and the turn's request read the work's record,
    // never the worker's in the turn's context: that is freed before the
    // child's session closes. Both read the work's turn, which a stop that
    // came before the turn began already named (D108).
    try std.testing.expectEqual(@as(?*const session_adapter.TurnMarks, &work_marks), deps.turn_cancel.?.marks);
    try std.testing.expectEqual(@as(u64, 3), deps.turn_cancel.?.turn);
    try std.testing.expectEqual(@as(?*session_adapter.TurnMarks, &work_marks), child.turn_marks.load(.acquire));
    try std.testing.expectEqual(@as(u64, 3), child.writer_turn.load(.seq_cst));
    // A child's tool context never starts remote setup (spec U2).
    try std.testing.expect(!context.toolContext().remote_setup_allowed);
    // A child's calls are no rows of the parent's, so the parent's rows take
    // none of their progress.
    context.config.tool_context.mcp_progress = .{ .context = &fixture, .show_fn = Fixture.progress };
    context.config.tool_context.tool_progress = .{ .context = &fixture, .show_fn = Fixture.progress };
    try std.testing.expect(context.toolContext().mcp_progress == null);
    try std.testing.expect(context.toolContext().tool_progress == null);
    const fallback = model_capabilities.capabilitiesForModel("legacy-fast");
    try model_capabilities.expectCapabilitiesEqualForTest(fallback, deps.available_model_capabilities(deps.ctx, "legacy-fast"));
    try model_capabilities.expectCapabilitiesEqualForTest(fallback, try deps.resolve_model_capabilities(deps.ctx, alloc, "legacy-fast"));
    context.config.provider_set.gateway.model_catalog.?.lookup_capabilities_fn = Fixture.lookup;
    const available = deps.available_model_capabilities(deps.ctx, "child-model");
    try std.testing.expectEqual(@as(?u32, 512), available.max_output_tokens);
    try std.testing.expectEqual(@as(?u32, 32768), available.context_window);
    try model_capabilities.expectCapabilitiesEqualForTest(available, try deps.resolve_model_capabilities(deps.ctx, alloc, "child-model"));
    try model_capabilities.expectCapabilitiesEqualForTest(.{}, deps.available_model_capabilities(deps.ctx, "unknown-fast"));
    context.config.tool_context.model_capability_resolver = .{ .ctx = &fixture, .resolve_fn = Fixture.resolveCapabilities };
    const resolved = try deps.resolve_model_capabilities(deps.ctx, alloc, "child-model");
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.native, resolved.image_input_support);
    try std.testing.expectEqual(@as(usize, 1), fixture.resolutions);
    try std.testing.expectEqual(@as(?u32, 512), deps.available_model_capabilities(deps.ctx, "child-model").max_output_tokens);
    const lookups = fixture.lookups;
    cancel.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, deps.resolve_model_capabilities(deps.ctx, alloc, "child-model"));
    try std.testing.expectEqual(lookups, fixture.lookups);
    try std.testing.expectEqual(@as(usize, 1), fixture.resolutions);
    try std.testing.expectEqual(@as(usize, 0), fixture.fetches);
    // CLI/ACP subagents wire `sync_session_log` to `child.syncWritten()` (D126);
    // hosted subagents with no child session leave it null.
    const sync_fn = deps.sync_session_log orelse return error.TestUnexpectedResult;
    try child.beginTurn();
    try child.recordUsage(.{ .usage = .{ .input_tokens = 9 } });
    const io = io_mod.getIo();
    child.handle.inner.sync_mutex.lockUncancelable(io);
    const before_sync = child.handle.inner.synced_seq;
    child.handle.inner.sync_mutex.unlock(io);
    try std.testing.expect(before_sync < child.last_seq);
    try sync_fn(deps.ctx);
    child.handle.inner.sync_mutex.lockUncancelable(io);
    const after_sync = child.handle.inner.synced_seq;
    child.handle.inner.sync_mutex.unlock(io);
    try std.testing.expect(after_sync >= child.last_seq);
    turn.child = null;
    defer turn.child = child;
    try std.testing.expect(runtimeDeps(&context, null).sync_session_log == null);
}

fn takeChildSteeringBoundary(
    raw: *anyopaque,
    arena: Allocator,
    turn_id: u64,
    kind: worker_runtime.SteeringBoundaryKind,
) !worker_runtime.SteeringBoundaryResult {
    const context: *Context = @ptrCast(@alignCast(raw));
    if (context.cancel.load(.seq_cst)) return if (kind == .cancelled) .interrupt else .none;
    return context.turn.workerRuntime().takeSteeringBoundaryInto(context.turn.alloc, arena, turn_id, kind);
}

fn admitChildModelRequest(raw: *anyopaque, turn_id: u64) bool {
    const context: *Context = @ptrCast(@alignCast(raw));
    return context.turn.workerRuntime().admitModelRequest(turn_id);
}

fn deliverChildModelRequest(raw: *anyopaque, turn_id: u64) bool {
    const context: *Context = @ptrCast(@alignCast(raw));
    return context.turn.workerRuntime().deliverModelRequest(turn_id);
}

fn withdrawChildModelRequest(raw: *anyopaque, turn_id: u64) void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.workerRuntime().withdrawModelRequest(turn_id);
}

fn confirmChildModelRequest(raw: *anyopaque, turn_id: u64) void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.workerRuntime().confirmModelRequest(turn_id);
}

fn releaseAgentTerminalLease(raw: *anyopaque, session_id: []const u8) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.release_agent_terminal_lease(context.toolContext(), session_id);
}

fn turnEndsByExplicitCancel(raw: *anyopaque, turn_id: u64) bool {
    const context: *Context = @ptrCast(@alignCast(raw));
    return turn_id != 0 and (context.cancel.load(.seq_cst) or context.turn.workerRuntime().turnEndsByExplicitCancel(turn_id));
}

fn stopSteeringDetachedCommands(raw: *anyopaque, turn_id: u64) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.stop_steering_detached_commands(context.toolContext(), turn_id);
}

fn refreshGatewayCredential(
    raw: *anyopaque,
    alloc: Allocator,
    source: types.CredentialSource,
    mode: auth_runtime.CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    rejected_token: ?[]const u8,
) !?agent_runtime.RefreshedGatewayCredential {
    const context: *Context = @ptrCast(@alignCast(raw));
    var transport: oauth_transport.Cancellable = .{
        .inner = context.config.tool_context.oauth_transport,
        .cancel_flag = context.cancel,
        .cancel_until_sent = true,
    };
    var refreshed = (try auth_runtime.refreshRequestPathCredential(
        transport.provider(),
        context.turn.alloc,
        source,
        mode,
        expected_account_id,
        rejected_token,
    )) orelse return null;
    defer refreshed.deinit(context.turn.alloc);
    if (context.config.tool_context.credential_source != refreshed.source or
        !optionalCredentialFieldEqual(
            context.config.tool_context.account_id,
            refreshed.accountId(),
        ) or
        !optionalCredentialFieldEqual(
            context.config.tool_context.gateway_team,
            refreshed.gatewayTeam(),
        ))
    {
        auth_runtime.invalidateRequestPathCredentialVerification(source);
        return error.CredentialAuthorityChanged;
    }

    const worker_token = try alloc.dupe(u8, refreshed.token);
    errdefer secret.zeroAndFree(alloc, worker_token);
    // A command's `fx mcp call` copies the sign-in under this lock.
    context.credential_mutex.lockUncancelable(io_mod.getIo());
    defer context.credential_mutex.unlock(io_mod.getIo());
    if (context.refreshed_credential) |*current| current.deinit(context.turn.alloc);
    context.refreshed_credential = refreshed;
    refreshed.token = &.{};
    refreshed.account_id = null;
    refreshed.team_id = null;
    refreshed.team_slug = null;
    const current = &context.refreshed_credential.?;
    context.config.tool_context.api_key = current.token;
    context.config.tool_context.credential_source = current.source;
    context.config.tool_context.account_id = current.accountId();
    context.config.tool_context.gateway_team = current.gatewayTeam();
    // A team change is refused above, so the request keeps its team.
    return .{ .token = worker_token };
}

fn optionalCredentialFieldEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn finalizeTurn(raw: *anyopaque, finished: types.TurnFinished) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn_outcome = finished.outcome;
    if (finished.outcome == .completed and finished.recovered_from_retry) {
        context.turn.recovered_from_retry = true;
    }
    if (finished.refusal_fallback.active) context.turn.refusal_fallback = finished.refusal_fallback;
    // The parent hears why, such as the provider's refusal or a reply cut off
    // at the output limit, in place of `agent_turn_failed`; a failure set
    // earlier stays first.
    if (context.turn.failureDiagnostic() == null) {
        if (types.turnFailureFor(finished)) |failure| {
            context.turn.failure_diagnostic = failure;
        }
    }
}

fn appendRuntimeContext(raw: *anyopaque, arena: Allocator, model: []const u8, messages: *std.ArrayList(types.ChatMessage)) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    const tool_ctx = context.toolContext();
    try context.config.context_registry.appendDefaultTransient(.{
        .workspace_root = tool_ctx.workspace_root,
        .access_scope = tool_ctx.access_scope,
        .interactive = false,
        .questions_answerable = tool_ctx.questions_go_to_parent and context.questions_answerable,
        // The mode the child's tool calls resolve now, as its hooks report
        // it, so a change during the turn reaches the model at its next step.
        .permission_mode = context.turn.liveToolAuthorityProvider().livePermissionMode(arena) orelse context.admission.permission_mode,
        .model = model,
    }, arena, messages);
}

test "childOffersQuestionTool matches direct, toolbox-behind, toolbox-denied, and excluded availability" {
    const builtin_tools = @import("../../builtins/tools.zig");
    const registry = builtin_tools.registry;
    const empty_registry: tool_dispatch.Registry = .{};

    // Direct advertisement.
    try std.testing.expect(childOffersQuestionTool(registry, &.{ "read_file", "ask_user_question" }, &.{}));
    // Behind toolbox when toolbox is advertised.
    try std.testing.expect(childOffersQuestionTool(registry, &.{ "read_file", toolbox.tool_name }, &.{"ask_user_question"}));
    // Behind toolbox when toolbox is denied or omitted.
    try std.testing.expect(!childOffersQuestionTool(registry, &.{"read_file"}, &.{"ask_user_question"}));
    // ask_user_question denied or excluded (neither direct nor behind toolbox).
    try std.testing.expect(!childOffersQuestionTool(registry, &.{ "read_file", toolbox.tool_name }, &.{}));
    // Unregistered name does not count (checks executor_kind == .ask_user_question).
    try std.testing.expect(!childOffersQuestionTool(empty_registry, &.{"ask_user_question"}, &.{}));

    // Profile filtering removes ask_user_question before the check.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parent_tools = [_][]const u8{ "read_file", "ask_user_question" };
    const no_ask_tools = [_][]const u8{ "*", "!ask_user_question" };
    const no_ask_profile: profiles.Profile = .{ .name = "no-ask", .description = "", .source = .home, .tools = &no_ask_tools };
    const filtered = try childToolNames(arena, &parent_tools, registry, .{ .profile = .{ .value = &no_ask_profile, .behind = &.{} } });
    try std.testing.expect(!childOffersQuestionTool(registry, filtered, &.{}));
    const with_ask_profile: profiles.Profile = .{ .name = "with-ask", .description = "", .source = .home, .tools = &parent_tools };
    const kept = try childToolNames(arena, &parent_tools, registry, .{ .profile = .{ .value = &with_ask_profile, .behind = &.{} } });
    try std.testing.expect(childOffersQuestionTool(registry, kept, &.{}));
}

test "appendRuntimeContext forwards questions_answerable while keeping interactive false" {
    const builtin_tools = @import("../../builtins/tools.zig");
    const Hooks = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            return authority_mod.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
        }
        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}
        fn appendTransient(input: context_contract.TransientContextInput, arena: Allocator, messages: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {
            const summary = try arena.print("interactive={} answerable={}", .{ input.interactive, input.questions_answerable });
            try messages.append(arena, .{ .role = .system, .content = summary });
        }
    };
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Hooks.resolve }, .{});
    defer host.deinit();
    const child = try parent.openChild("question-note-child", &.{});
    defer child.close();
    var turn = try execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    var admission = try domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "parent-model",
        .effort = .auto,
        .permission_mode = .auto,
        .provider = .gateway,
    });
    defer admission.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    var parent_cancel = std.atomic.Value(bool).init(false);
    const provider = context_contract.Provider{
        .id = "test.subagent_question_note",
        .gather_project_context_fn = context_contract.empty_provider.gather_project_context_fn,
        .select_applicable_project_context_fn = context_contract.empty_provider.select_applicable_project_context_fn,
        .append_static_fn = context_contract.empty_provider.append_static_fn,
        .append_transient_fn = Hooks.appendTransient,
    };
    const registry = context_contract.Registry{ .default_provider = provider };
    const config = Config{
        .host = host,
        .recovery_retry_budget_ms = null,
        .tool_context = .{
            .workspace_root = "/tmp/workspace",
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 65536,
            .api_key = "",
            .model = "parent-model",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
            .gateway_retry_count = 1,
            .gateway_chat_url = "",
            .agent_step_limit = 8,
            .permission_mode = .auto,
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = turn.workerRuntime(),
            .session = turn.sessionRuntime(),
            .tool_registry = builtin_tools.registry,
            .output_chunk_ctx = undefined,
            .on_output_chunk = Hooks.output,
            .cancel_flag = &parent_cancel,
        },
        .provider_set = .{ .gateway = .{}, .codex = .{}, .grok = .{}, .google = .{} },
        .system_prompt = "",
        .context_registry = registry,
        .context_enabled = false,
    };
    var context: Context = .{
        .config = config,
        .turn = &turn,
        .admission = admission,
        .cancel = &cancel,
        .subagent_id = 0,
    };
    const tool_ctx = context.toolContext();
    try std.testing.expect(!tool_ctx.interactive);
    try std.testing.expect(tool_ctx.questions_go_to_parent);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var off: std.ArrayList(types.ChatMessage) = .empty;
    try appendRuntimeContext(&context, arena, "parent-model", &off);
    try std.testing.expectEqual(@as(usize, 1), off.items.len);
    try std.testing.expectEqualStrings("interactive=false answerable=false", off.items[0].content.?);

    context.questions_answerable = true;
    var on: std.ArrayList(types.ChatMessage) = .empty;
    try appendRuntimeContext(&context, arena, "parent-model", &on);
    try std.testing.expectEqual(@as(usize, 1), on.items.len);
    try std.testing.expectEqualStrings("interactive=false answerable=true", on.items[0].content.?);
}

fn appendStaticContext(raw: *anyopaque, arena: Allocator, messages: *std.ArrayList(types.ChatMessage)) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.config.context_registry.appendDefaultStatic(.{
        .project_context = context.config.project_context,
    }, arena, messages);
    // The toolbox menu lists the child's MCP servers (its config's
    // toolbox_mcp_servers), so there is no MCP block here.
}

/// Where the child's first toolbox menu reads its servers' tool names: under
/// the rules of the mode its tool calls resolve now, as they hide a tool
/// (`permissions.mcpRules`). `rules` are the admission's, which outlive the turn.
fn childMenuTools(reader: ?toolbox.ToolNamesReader, mode: types.PermissionMode, rules: types.PermissionRuleSet) ?toolbox.MenuTools {
    return .{ .reader = reader orelse return null, .rules = permissions.mcpRules(mode, rules) };
}

test "a subagent's first menu reads its servers' tool names under the rules of its own mode" {
    const Reader = struct {
        rules_seen: usize = 0,

        fn read(raw: *anyopaque, _: Allocator, _: []const []const u8, rules: types.PermissionRuleSet) []const toolbox.ServerTools {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.rules_seen = rules.rules.len;
            return &.{};
        }
    };
    var reader: Reader = .{};
    const names: toolbox.ToolNamesReader = .{ .context = &reader, .read_fn = Reader.read };
    var deny = [_]types.PermissionRule{.{ .permission = @constCast("mcp_paper_*"), .pattern = @constCast("*"), .action = .deny }};
    const rules: types.PermissionRuleSet = .{ .rules = &deny };

    try std.testing.expect(childMenuTools(null, .auto, rules) == null);
    _ = childMenuTools(names, .auto, rules).?.read(std.testing.allocator, &.{"paper"});
    try std.testing.expectEqual(@as(usize, 1), reader.rules_seen);
    // Full access hides no MCP tool, whatever the rules say.
    _ = childMenuTools(names, .yolo, rules).?.read(std.testing.allocator, &.{"paper"});
    try std.testing.expectEqual(@as(usize, 0), reader.rules_seen);
}

/// The names of the MCP servers in the child's captured view, for its
/// toolbox menu. `alloc` owns the slice and each name.
pub fn viewServerNames(alloc: Allocator, maybe_view: ?*const mcp_access.View) ![]const []const u8 {
    const view = maybe_view orelse return &.{};
    const names = try alloc.alloc([]const u8, view.servers.len);
    var initialized: usize = 0;
    errdefer {
        for (names[0..initialized]) |name| alloc.free(name);
        alloc.free(names);
    }
    for (view.servers, names) |server, *name| {
        name.* = try alloc.dupe(u8, server.name);
        initialized += 1;
    }
    return names;
}

test "a subagent's toolbox lists every server in its captured view" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var servers = [_]mcp_access.ServerIdentity{ .{
        .name = @constCast("chrome-devtools"),
    }, .{
        .name = @constCast("later"),
    } };
    const view = mcp_access.View{
        .runtime_generation = 1,
        .owner_id = @constCast("child"),
        .parent_id = @constCast("parent"),
        .servers = &servers,
        .tools = &.{},
    };
    const names = try viewServerNames(arena_state.allocator(), &view);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("chrome-devtools", names[0]);
    // A server whose list hadn't loaded is listed too: it starts on demand.
    try std.testing.expectEqualStrings("later", names[1]);
    try std.testing.expectEqual(@as(usize, 0), (try viewServerNames(arena_state.allocator(), null)).len);
}

test "subagent inherits model capabilities" {
    const ResolverFixture = struct {
        fn resolve(
            _: *anyopaque,
            _: Allocator,
            _: []const u8,
        ) model_capabilities.ResolveError!model_capabilities.Capabilities {
            return .{};
        }
    };
    var resolver_context: u8 = 0;
    const resolver = model_capabilities.Resolver{
        .ctx = &resolver_context,
        .resolve_fn = ResolverFixture.resolve,
    };
    const inherited = childModelCapabilityResolver(resolver);
    try std.testing.expect(inherited != null);
    try std.testing.expectEqual(resolver.ctx, inherited.?.ctx);
    try std.testing.expectEqual(resolver.resolve_fn, inherited.?.resolve_fn);
}

fn snapshotMcpDefinition(raw: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.snapshotMcpDefinition(context.toolContext(), arena, name, known);
}

fn validateToolCallTexts(raw: *anyopaque, arena: Allocator, call: types.ToolCall) !agent_runtime.ToolCallValidationTexts {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.validateToolCallTexts(context.toolContext(), arena, call);
}

/// An MCP tool the child's request didn't send, for a toolbox run that carries
/// it: the child runs it as its own direct call, under its MCP access.
fn resolveUnselectedMcpTool(raw: *anyopaque, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.resolveUnselectedMcpTool(context.toolContext(), arena, name);
}

fn checkToolAvailability(raw: *anyopaque, arena: Allocator, call: types.ToolCall) !?[]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.checkToolAvailability(context.toolContext(), arena, call);
}

fn admissionContext(
    context: *Context,
    dynamic_names: []const []const u8,
    review: ?auto_classifier.ReviewTurnContext,
) tool_runtime.Context {
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(context.toolContext(), dynamic_names);
    tool_ctx.permission_review_turn = review;
    tool_ctx.permission_prompter = context.turn.permissionPrompter();
    return tool_ctx;
}

fn requestToolPermission(
    raw: *anyopaque,
    arena: Allocator,
    call: types.ToolCall,
    review: auto_classifier.ReviewTurnContext,
    mode: types.PermissionMode,
    grants: []const types.PermissionGrant,
    live: ?agent_runtime.LiveToolAuthority,
    revalidation: ?agent_runtime.LivePermissionRevalidation,
    dynamic_names: []const []const u8,
    mcp_review_schema_json: ?[]const u8,
) !command_admission.PermissionOutcome {
    const context: *Context = @ptrCast(@alignCast(raw));
    var tool_ctx = admissionContext(context, dynamic_names, review);
    tool_ctx.mcp_review_schema_json = mcp_review_schema_json;
    if (revalidation) |request| return switch (request) {
        .action => |action| tool_admission.revalidateLiveActionPermissionOutcome(
            tool_ctx.admissionInputWithLiveAuthority(live),
            arena,
            call,
            mode,
            grants,
            action.authority,
            action.human_approval,
        ),
    };
    return tool_admission.requestPermissionOutcome(
        tool_ctx.admissionInputWithLiveAuthority(live),
        arena,
        call,
        mode,
        grants,
    );
}

/// The agent loop has resolved the child's live authority, mode, and grants
/// for this read (`InstructionReadCheck`); admission judges it as the child's
/// own `read_file`.
fn instructionReadAllowed(
    raw: *anyopaque,
    arena: Allocator,
    path: []const u8,
    mode: types.PermissionMode,
    grants: []const types.PermissionGrant,
    live: ?agent_runtime.LiveToolAuthority,
) !bool {
    const context: *Context = @ptrCast(@alignCast(raw));
    const tool_ctx = admissionContext(context, &.{}, null);
    return tool_admission.instructionReadAllowed(tool_ctx.admissionInputWithLiveAuthority(live), arena, path, mode, grants);
}

fn requestPreparedFileMutationPermission(
    raw: *anyopaque,
    arena: Allocator,
    call: types.ToolCall,
    prepared: *tool_admission.PreparedFileMutationCall,
    review: auto_classifier.ReviewTurnContext,
    mode: types.PermissionMode,
    grants: []const types.PermissionGrant,
    live: ?agent_runtime.LiveToolAuthority,
    dynamic_names: []const []const u8,
) !command_admission.PermissionOutcome {
    const context: *Context = @ptrCast(@alignCast(raw));
    const tool_ctx = admissionContext(context, dynamic_names, review);
    return tool_admission.requestPreparedFileMutationPermissionOutcome(
        tool_ctx.admissionInputWithLiveAuthority(live),
        arena,
        call,
        prepared,
        mode,
        grants,
    );
}

fn describeToolAction(raw: *anyopaque, arena: Allocator, call: types.ToolCall, file_path: ?[]const u8, _: []const []const u8) ![]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = context.config.tool_context.tool_registry,
        .call = try tool_runtime.withMcpToolName(context.toolContext(), arena, call),
        .workspace_root = context.config.tool_context.workspace_root,
        .display_target = file_path,
        .command_placement = call.command_placement,
    });
}

fn resolveToolActionDisplayTarget(raw: *anyopaque, arena: Allocator, call: types.ToolCall) !?[]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_presentation.resolveTerminalDisplayTarget(
        arena,
        context.config.tool_context.tool_registry,
        context.config.tool_context.workspace_root,
        context.config.tool_context.terminal_client,
        context.config.tool_context.managed_executions,
        call,
    );
}

fn resolveCommandPlacement(raw: *anyopaque, arena: Allocator, call: types.ToolCall) !?types.CommandPlacement {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_admission.runCommandPlacement(context.toolContext().admissionInput(), arena, call);
}

/// A call of an MCP tool reads in an MCP call's words, as `fx ask` names
/// it: "Used Fixture to echo".
fn describeToolActionCompleted(raw: *anyopaque, arena: Allocator, call: types.ToolCall, file_path: ?[]const u8, dynamic_names: []const []const u8) ![]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    const named = try tool_runtime.withMcpToolName(context.toolContext(), arena, call);
    if (try tool_presentation.formatMcpCallPlainAction(arena, context.config.tool_context.tool_registry, named, .completed)) |line| return line;
    return describeToolAction(raw, arena, call, file_path, dynamic_names);
}

/// A call of an MCP tool reads in an MCP call's words, as `fx ask` names
/// it: "Didn't use Fixture to echo · denied".
fn describeToolActionDenied(raw: *anyopaque, arena: Allocator, call: types.ToolCall, file_path: ?[]const u8, label: []const u8, dynamic_names: []const []const u8) ![]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    const named = try tool_runtime.withMcpToolName(context.toolContext(), arena, call);
    if (try tool_presentation.formatMcpCallPlainAction(arena, context.config.tool_context.tool_registry, named, .{ .ended = label })) |line| return line;
    const action = try describeToolAction(raw, arena, call, file_path, dynamic_names);
    return arena.print("{s}: {s}", .{ label, action });
}

fn mcpPermissionForCall(raw: *anyopaque, arena: Allocator, call: types.ToolCall, dynamic_names: []const []const u8) !?types.McpPermission {
    const context: *Context = @ptrCast(@alignCast(raw));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(context.toolContext(), dynamic_names);
    return tool_admission.mcpPermissionForCall(tool_ctx.admissionInput(), arena, call);
}

fn permissionTargetForCall(raw: *anyopaque, arena: Allocator, call: types.ToolCall, dynamic_names: []const []const u8) ![]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(context.toolContext(), dynamic_names);
    return tool_admission.permissionTargetForLiveAuthority(
        tool_ctx.admissionInput(),
        arena,
        call,
    );
}

fn executeToolCall(raw: *anyopaque, request: agent_runtime.ToolExecutionRequest) !agent_runtime.ToolExecutionResult {
    const context: *Context = @ptrCast(@alignCast(raw));
    var tool_ctx = context.toolContext();
    tool_ctx.root_user_intent_context = request.root_user_intent_context;
    tool_ctx.root_user_evidence_complete = request.root_user_evidence_complete;
    return tool_runtime.executeToolCallAuthorized(tool_ctx, request);
}

fn propagateHistoryTurn(raw: *anyopaque, turn: types.HistoryTurn) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.turn.commit(context.turn.active_work_id orelse return error.StaleWork, turn);
}

fn commitContextCompaction(
    raw: *anyopaque,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn,
    retained_from: ?types.ContextHistoryCut,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.turn.commitContextCompaction(summary, active_prefix, retained_from);
}

/// Saves each reply's usage in the child's own log, as the root saves its
/// own (D92). The parent's total leaves the child's out.
fn recordUsage(raw: *anyopaque, reply: session_usage.Reply) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    // The reply was billed whether or not it is saved, so the run's result
    // counts it first (`usage_ledger.zig`).
    if (context.turn.child_id) |child_id| context.config.host.noteChildUsage(child_id, reply.usage);
    // A hosted run has no session here; its own agent saves its usage.
    const child = context.turn.child orelse return;
    try child.recordUsage(reply);
}

fn syncSessionLog(raw: *anyopaque) anyerror!void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.turn.child.?.syncWritten();
}

/// Saves a recovery status in the child's own log, as the root saves its
/// own (`model_recovery`).
fn saveRouteRecoveryStatus(raw: *anyopaque, status: types.RouteRecoveryStatus) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    // A hosted run has no session here; its own agent saves its statuses.
    const child = context.turn.child orelse return;
    try child.saveModelRecovery(status);
}

fn publishCommittedFileHandoff(_: *anyopaque, _: file_mutation.CommittedFileHandoff) agent_runtime.SecondaryPublicationReport {
    return .{ .diff = .skipped, .tracker = .skipped };
}

fn formatToolExecutionError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return tool_result_errors.formatToolExecutionErrorJson(arena, tool_name, err);
}

fn discardGrant(_: *anyopaque, _: []const u8, _: []const u8, _: u64) !void {}
fn pushLiveText(_: *anyopaque, _: agent_runtime.TextEmission) !void {}
fn pushLiveNotice(_: *anyopaque, _: []const u8) !void {}

fn pushLiveToolLifecycle(
    raw: *anyopaque,
    event: types.ToolLifecycleEvent,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.workerRuntime().noteToolLifecycle(if (context.turn.hosted_worker != null) std.heap.c_allocator else context.turn.alloc, event);
    noteCallActivity(context, event);
}

/// Keeps the turn's current call, with the label its own rows use, for the
/// parent's status, and relays a shell command that crossed the quiet limit
/// to the parent (`Runtime.noteChildQuiet`).
fn noteCallActivity(context: *Context, event: types.ToolLifecycleEvent) void {
    switch (event) {
        .authoritative_started => |started| {
            const metrics = context.turn.live_metrics orelse return;
            var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer arena.deinit();
            const call: types.ToolCall = .{
                .id = started.id.call_id,
                .name = started.tool_name,
                .arguments_json = started.arguments_json orelse "{}",
                .mcp_tool = started.mcp_tool,
                .toolbox_entry = started.toolbox_entry,
                .mcp_server_hint = started.mcp_server_hint,
            };
            const target = resolveToolActionDisplayTarget(context, arena.allocator(), call) catch null;
            const label = describeToolAction(context, arena.allocator(), call, target, &.{}) catch started.tool_name;
            metrics.callStarted(started.id.call_id, label, io_mod.awakeMilliTimestamp());
        },
        .terminal => |terminal| {
            if (context.turn.live_metrics) |metrics| metrics.callEnded(terminal.id.call_id);
            const memory = terminal.result_memory orelse return;
            const crossing = memory.quiet_crossing orelse return;
            const child_id = context.turn.child_id orelse return;
            context.config.host.noteChildQuiet(child_id, context.turn.child_name orelse child_id, crossing);
        },
        .provisional, .progress, .command_status, .turn_finished => {},
    }
}

fn pushLiveCommandOutputComplete(
    _: *anyopaque,
    _: ?types.ToolLifecycleId,
) !void {}

fn captureHttpError(
    raw: *anyopaque,
    status: std.http.Status,
    detail: []const u8,
    _: ?types.CredentialSource,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    const formatted = try gateway_error_format.formatHttpErrorMessage(
        context.turn.alloc,
        status,
        detail,
    );
    defer context.turn.alloc.free(formatted);
    const masked = try execution_memory.maskTextForDisplay(context.turn.alloc, formatted);
    defer context.turn.alloc.free(masked);
    context.turn.setFailureDiagnostic("provider_http_error", masked);
}

fn pushLiveEvent(raw: *anyopaque, event: worker_runtime.WorkerEvent) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    if (event == .turn_phase_update) if (context.turn.live_metrics) |metrics| {
        metrics.notePhase(event.turn_phase_update.step_id, event.turn_phase_update.phase, io_mod.awakeMilliTimestamp());
    };
    worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
}

fn pushLiveOutputChunk(
    _: *anyopaque,
    _: ?types.ToolLifecycleId,
    _: command_output_content.Stream,
    _: []const u8,
) anyerror!void {}

test "childPrompt names a child and who started it in subagent_context, then wraps the run's overlay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const role: Role = .{ .name = "reviewer", .parent = "main" };
    const expected_role = "<subagent_role>\nYou are the subagent \"reviewer\", started by \"main\". When work it " ++
        "gives you ends, your output becomes your report, which reaches it on its own unless it asked to hear only " ++
        "of failures. To message it sooner, for example when " ++
        "the user asks you to tell main something, call the subagent tool with action \"message\" and agent " ++
        "\"parent\", if you have that tool. Your questions go to main, never the user: ask_user_question sends " ++
        "them to it, and its answer comes back as a message.\n</subagent_role>";
    const plain = try childPrompt(arena.allocator(), null, "base prompt", role, "");
    try std.testing.expectEqualStrings("base prompt", plain.system_prompt);
    try std.testing.expectEqualStrings(expected_role, plain.subagent_context);
    const overlaid = try childPrompt(arena.allocator(), null, "base prompt", role, "be brief");
    try std.testing.expectEqualStrings("base prompt", overlaid.system_prompt);
    try std.testing.expectEqualStrings(
        expected_role ++ "\n\n<subagent_instructions>\nbe brief\n</subagent_instructions>",
        overlaid.subagent_context,
    );
}

test "childPrompt with a profile that replaces the system prompt still leaves a child its role" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const profile: profiles.Profile = .{ .name = "review", .description = "", .source = .home, .prompt = "Review only.", .prompt_mode = .replace };
    const prompt = try childPrompt(arena.allocator(), &profile, "base prompt", .{ .name = "helper", .parent = "lead" }, "");
    try std.testing.expectEqualStrings("Review only.", prompt.system_prompt);
    try std.testing.expect(std.mem.startsWith(u8, prompt.subagent_context, "<subagent_role>\n"));
    try std.testing.expect(std.mem.find(u8, prompt.subagent_context, "You are the subagent \"helper\", started by \"lead\".") != null);
    try std.testing.expect(std.mem.find(u8, prompt.system_prompt, "base prompt") == null);
    try std.testing.expect(std.mem.find(u8, prompt.subagent_context, "base prompt") == null);
}

test "a yielded command that prints after its subagent's run returns never reaches the run's context" {
    const agent_stream = @import("../agent/stream_provider.zig");
    const authority = @import("authority.zig");
    const builtin_tools = @import("../../builtins/tools.zig");
    const managed_execution = @import("../execution/managed_execution.zig");
    const Hooks = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(alloc, &.{"shell"}, &.{}, .{}, &.{});
        }
        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}
    };
    // The model's first reply calls shell; once that call yields, its second reply ends the turn.
    const YieldingModel = struct {
        managed: *managed_execution.Runtime,
        call: types.ToolCall,
        captured: ?*anyopaque = null,
        turns: usize = 0,

        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream.ModelRequest) anyerror!agent_stream.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.turns += 1;
            if (self.turns == 1) {
                return .{ .completed = .{
                    .completion = .{
                        .content = "",
                        .tool_calls = (&self.call)[0..1],
                        .finish_reason = .tool_calls,
                    },
                } };
            }
            // The command has yielded and still waits for the gate file, so it is the run's output target now.
            self.captured = commandOutputTarget(self.managed) orelse return error.TestNoCommandTarget;
            try std.testing.expect(self.managed.commandRunningForOutputContext(self.captured.?, self.call.id));
            return .{ .completed = .{
                .completion = .{
                    .content = "done",
                    .finish_reason = .stop,
                },
            } };
        }

        fn commandOutputTarget(managed: *managed_execution.Runtime) ?*anyopaque {
            const io = io_mod.getIo();
            managed.mutex.lockUncancelable(io);
            defer managed.mutex.unlock(io);
            for (managed.entries) |slot| {
                const entry = slot orelse continue;
                entry.output_mutex.lockUncancelable(io);
                defer entry.output_mutex.unlock(io);
                if (entry.output_chunk_ctx) |target| return target;
            }
            return null;
        }
    };

    // Last, after the run, its command, and the managed runtime ended: with
    // the child_cooperation experiment on, the run's command registers with
    // the bridge, and its end ends the bridge's last registration, whose stop
    // the test's end collects, as the bridge's owner does at its end.
    defer if (comptime mcp_call_bridge.supported) {
        if (!mcp_call_bridge.leaveStopForExit(io_mod.awakeMilliTimestamp() + 5_000)) std.debug.panic("the fx mcp call bridge did not settle after the subagent's command", .{});
    };
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "w");
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "w");
    defer alloc.free(dir);
    const gate = try std.Io.Dir.path.join(arena, &.{ dir, "gate" });
    // The command prints only after the test makes the gate file, which is after run returns.
    const command = try arena.print(
        "PATH=/usr/bin:/bin; until [ -f '{s}' ]; do sleep 0.05; done; printf 'LATE-OUTPUT\\n'",
        .{gate},
    );
    var arguments: std.Io.Writer.Allocating = .init(arena);
    try arguments.writer.writeAll("{\"action\":\"run\",\"yield_time_ms\":0,\"timeout_ms\":30000,\"command\":");
    try std.json.Stringify.value(command, .{}, &arguments.writer);
    try arguments.writer.writeAll("}");
    const call: types.ToolCall = .{
        .id = "shell-yield",
        .name = "shell",
        .arguments_json = try arguments.toOwnedSlice(),
    };

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Hooks.resolve }, .{});
    defer host.deinit();
    const session_adapter = @import("../session/session_adapter.zig");
    const child = try session_adapter.Session.openChild(alloc, &parent.store, parent.parent.id(), "yielding-child", parent.home, parent.seed(""));
    defer child.close();
    var turn = try execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    turn.active_work_id = "work-yield";
    const store = parent.stateStore();
    var child_registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer child_registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-yield"),
        .message = try alloc.dupe(u8, "run the command"),
        .permission_mode = .yolo,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try child_registry.appendPersistent(alloc, "yielding-child", "worker", "", work);
    try store.save(alloc, child_registry);
    var resolver = authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Hooks.resolve },
    };
    turn.live_authority = &resolver;
    turn.child_id = "yielding-child";
    var admission = try domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "parent-model",
        .effort = .auto,
        .permission_mode = .yolo,
    });
    defer admission.deinit(alloc);
    // The parent's runtime outlives this run, as the one `fx acp` holds does.
    var managed = managed_execution.Runtime.init(alloc);
    defer managed.deinit();

    var model = YieldingModel{ .managed = &managed, .call = call };
    var cancel = std.atomic.Value(bool).init(false);
    var parent_cancel = std.atomic.Value(bool).init(false);
    const registry = context_contract.Registry{ .default_provider = context_contract.empty_provider };
    const config = Config{
        .host = host,
        .tool_context = .{
            .workspace_root = dir,
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 65536,
            .api_key = "",
            .model = "parent-model",
            .provider = .gateway,
            .credential_source = .host_managed,
            .gateway_retry_count = 1,
            .gateway_chat_url = "",
            .agent_step_limit = 8,
            .permission_mode = .yolo,
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = turn.workerRuntime(),
            .session = turn.sessionRuntime(),
            .tool_registry = builtin_tools.registry,
            .managed_executions = &managed,
            .output_chunk_ctx = undefined,
            .on_output_chunk = Hooks.output,
            .cancel_flag = &parent_cancel,
        },
        .provider_set = .{
            .gateway = .{ .agent_stream = .{ .context = &model, .stream_fn = YieldingModel.stream } },
            .codex = .{},
            .grok = .{},
            .google = .{},
        },
        .system_prompt = "",
        .advertised_tool_names = &.{"shell"},
        .context_registry = registry,
        .context_enabled = false,
        .recovery_retry_budget_ms = null,
    };
    const message: domain.QueuedMessage = .{
        .id = @constCast("yield-message"),
        .source_id = @constCast("parent"),
        .content = @constCast("run the command"),
        .created_at_ms = 0,
    };

    const outcome = try run(config, &turn, message, admission, &cancel);
    try std.testing.expectEqual(execution.RunOutcome.completed, outcome);
    const captured = model.captured orelse return error.TestNoCommandTarget;
    // The command still runs, because the gate file does not exist yet, but run's detach already unbound it.
    const bound_to_run_context = managed.commandRunningForOutputContext(captured, call.id);
    try std.testing.expect(!bound_to_run_context);

    // Read the execution while the command waits for the gate file: `list` skips an entry that has ended.
    const items = try managed.list(arena);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    var gate_file = try tmp.dir.createFile(io_mod.getIo(), "w/gate", .{});
    gate_file.close(io_mod.getIo());
    var finished = try managed.wait(alloc, items[0].execution_id, 30_000, null);
    defer finished.deinit(alloc);
    try std.testing.expect(std.meta.activeTag(finished.snapshot.state) == .completed);
    try std.testing.expect(std.mem.find(u8, finished.snapshot.output_delta, "LATE-OUTPUT") != null);
}

test "a cancel during a child's expired Codex login refresh ends the run as a cancel" {
    const authority = @import("authority.zig");
    const profile_paths = @import("../shared/profile_paths.zig");
    const stored_login_testing = @import("../auth/stored_login_testing.zig");
    const builtin_tools = @import("../../builtins/tools.zig");
    const Hooks = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
        }
        /// Sets the child's cancel while the refresh waits before its send, as
        /// a Ctrl-C does, and ends the refresh through its gate.
        fn execute(raw: ?*anyopaque, _: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const cancel: *std.atomic.Value(bool) = @ptrCast(@alignCast(raw.?));
            const gate = request.send_gate orelse return error.TestUnexpectedResult;
            cancel.store(true, .seq_cst);
            if (gate.cancelBeforeSend()) return error.Cancelled;
            return error.TestUnexpectedResult;
        }
        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}
    };
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = ".fx/" ++ profile_paths.chatgpt_auth_file_name,
        .data = "{\"version\":1,\"access_token\":\"expired-access\",\"refresh_token\":\"saved-refresh\",\"expires_at_ms\":1,\"account_id\":\"acct_fixture\"}",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
    });
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Hooks.resolve }, .{});
    defer host.deinit();
    const child = try parent.openChild("cancelled-refresh-child", &.{});
    defer child.close();
    var turn = try execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    var admission = try domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "gpt-5.4-mini",
        .effort = .auto,
        .permission_mode = .yolo,
        .provider = .codex,
    });
    defer admission.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    var parent_cancel = std.atomic.Value(bool).init(false);
    const registry = context_contract.Registry{ .default_provider = context_contract.empty_provider };
    const config = Config{
        .host = host,
        .tool_context = .{
            .workspace_root = "/tmp/workspace",
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 65536,
            .api_key = "",
            .model = "parent-model",
            .provider = .gateway,
            // Unauthorized for Codex, so run asks for the Codex login.
            .credential_source = .ai_gateway_api_key,
            .gateway_retry_count = 1,
            .gateway_chat_url = "",
            .agent_step_limit = 8,
            .permission_mode = .yolo,
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = turn.workerRuntime(),
            .session = turn.sessionRuntime(),
            .tool_registry = builtin_tools.registry,
            .output_chunk_ctx = undefined,
            .on_output_chunk = Hooks.output,
            .cancel_flag = &parent_cancel,
            .oauth_transport = .{ .context = &cancel, .execute_fn = Hooks.execute },
        },
        .provider_set = .{
            .gateway = .{},
            .codex = .{},
            .grok = .{},
            .google = .{},
        },
        .system_prompt = "",
        .advertised_tool_names = &.{"shell"},
        .context_registry = registry,
        .context_enabled = false,
        .recovery_retry_budget_ms = null,
    };
    const message: domain.QueuedMessage = .{
        .id = @constCast("cancel-message"),
        .source_id = @constCast("parent"),
        .content = @constCast("hello"),
        .created_at_ms = 0,
    };

    try std.testing.expectError(error.Cancelled, run(config, &turn, message, admission, &cancel));
}

test "a cancel during a mid-turn Codex login refresh ends the refresh as a cancel" {
    const authority = @import("authority.zig");
    const profile_paths = @import("../shared/profile_paths.zig");
    const stored_login_testing = @import("../auth/stored_login_testing.zig");
    const builtin_tools = @import("../../builtins/tools.zig");
    const Hooks = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
        }
        fn execute(raw: ?*anyopaque, _: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const cancel: *std.atomic.Value(bool) = @ptrCast(@alignCast(raw.?));
            const gate = request.send_gate orelse return error.TestUnexpectedResult;
            cancel.store(true, .seq_cst);
            if (gate.cancelBeforeSend()) return error.Cancelled;
            return error.TestUnexpectedResult;
        }
        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}
    };
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = ".fx/" ++ profile_paths.chatgpt_auth_file_name,
        .data = "{\"version\":1,\"access_token\":\"expired-access\",\"refresh_token\":\"saved-refresh\",\"expires_at_ms\":1,\"account_id\":\"acct_fixture\"}",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
    });
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Hooks.resolve }, .{});
    defer host.deinit();
    const child = try parent.openChild("mid-turn-refresh-child", &.{});
    defer child.close();
    var turn = try execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    var admission = try domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "gpt-5.4-mini",
        .effort = .auto,
        .permission_mode = .yolo,
        .provider = .codex,
    });
    defer admission.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    var parent_cancel = std.atomic.Value(bool).init(false);
    const registry = context_contract.Registry{ .default_provider = context_contract.empty_provider };
    const config = Config{
        .host = host,
        .tool_context = .{
            .workspace_root = "/tmp/workspace",
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 65536,
            .api_key = "",
            .model = "parent-model",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
            .gateway_retry_count = 1,
            .gateway_chat_url = "",
            .agent_step_limit = 8,
            .permission_mode = .yolo,
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = turn.workerRuntime(),
            .session = turn.sessionRuntime(),
            .tool_registry = builtin_tools.registry,
            .output_chunk_ctx = undefined,
            .on_output_chunk = Hooks.output,
            .cancel_flag = &parent_cancel,
            .oauth_transport = .{ .context = &cancel, .execute_fn = Hooks.execute },
        },
        .provider_set = .{
            .gateway = .{},
            .codex = .{},
            .grok = .{},
            .google = .{},
        },
        .system_prompt = "",
        .advertised_tool_names = &.{"shell"},
        .context_registry = registry,
        .context_enabled = false,
        .recovery_retry_budget_ms = null,
    };
    var context: Context = .{
        .config = config,
        .turn = &turn,
        .admission = admission,
        .cancel = &cancel,
        .subagent_id = 0,
    };
    try std.testing.expectError(error.Cancelled, refreshGatewayCredential(&context, alloc, .chatgpt_subscription, .force, null, null));
}

/// What a child's model request carried, and how often its run reached the
/// OAuth transport or the secret store.
const RoutedChildForTest = struct {
    source: ?types.CredentialSource = null,
    secret_buf: [64]u8 = undefined,
    secret_len: usize = 0,
    requests: usize = 0,
    transport_calls: usize = 0,
    store_calls: usize = 0,
    /// Why the run failed, when it did.
    failure: ?types.ModelFailureDiagnostic = null,
    /// The error the run returned: `ProviderFailed` or `Cancelled`.
    run_error: ?execution.ServiceError = null,
    rule_calls: usize = 0,
    rule_saw_raw_transport: bool = false,
    capture_alloc: ?Allocator = null,
    captured_instructions: std.ArrayList(CapturedInstruction) = .empty,

    const CapturedInstruction = struct {
        content: []u8,
        cache_breakpoint: bool,
    };

    fn deinitCaptured(self: *RoutedChildForTest) void {
        const alloc = self.capture_alloc orelse return;
        for (self.captured_instructions.items) |item| alloc.free(item.content);
        self.captured_instructions.deinit(alloc);
        self.captured_instructions = .empty;
    }

    fn secret(self: *const RoutedChildForTest) []const u8 {
        return self.secret_buf[0..self.secret_len];
    }

    fn stream(raw: ?*anyopaque, _: Allocator, request: @import("../agent/stream_provider.zig").ModelRequest) anyerror!@import("../agent/stream_provider.zig").Result {
        const self: *RoutedChildForTest = @ptrCast(@alignCast(raw.?));
        try request.admission.admit();
        self.requests += 1;
        self.source = request.credential.credentialSource();
        const bytes = request.credential.secret() orelse "";
        self.secret_len = @min(bytes.len, self.secret_buf.len);
        @memcpy(self.secret_buf[0..self.secret_len], bytes[0..self.secret_len]);
        if (self.capture_alloc) |alloc| {
            for (request.instructions) |instruction| {
                const content = try alloc.dupe(u8, instruction.content orelse "");
                errdefer alloc.free(content);
                try self.captured_instructions.append(alloc, .{
                    .content = content,
                    .cache_breakpoint = instruction.cache_breakpoint,
                });
            }
        }
        return .{ .completed = .{ .completion = .{ .content = "done", .finish_reason = .stop } } };
    }

    fn execute(raw: ?*anyopaque, _: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *RoutedChildForTest = @ptrCast(@alignCast(raw.?));
        self.transport_calls += 1;
        return error.TestUnexpectedResult;
    }

    fn storePresence(raw: ?*anyopaque) @import("../hosts/host.zig").SecretStorePresence {
        const self: *RoutedChildForTest = @ptrCast(@alignCast(raw.?));
        self.store_calls += 1;
        return .missing;
    }

    fn storeLoad(raw: ?*anyopaque, _: Allocator) @import("../hosts/host.zig").SecretStoreLoadError!?[]u8 {
        const self: *RoutedChildForTest = @ptrCast(@alignCast(raw.?));
        self.store_calls += 1;
        return null;
    }

    fn storeWrite(raw: ?*anyopaque, _: Allocator, _: []const u8) @import("../hosts/host.zig").SecretStoreWriteError!void {
        const self: *RoutedChildForTest = @ptrCast(@alignCast(raw.?));
        self.store_calls += 1;
    }

    fn storeInteractive(raw: ?*anyopaque) @import("../hosts/host.zig").SecretStoreWriteError!bool {
        const self: *RoutedChildForTest = @ptrCast(@alignCast(raw.?));
        self.store_calls += 1;
        return false;
    }

    fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) @import("authority.zig").HostResolveError!@import("authority.zig").HostAuthority {
        return @import("authority.zig").HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
    }

    fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}

    const configured_provider = @import("../config/configured_provider.zig");
    const definitions = [_]configured_provider.Definition{.{
        .id = "local-llama",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:1",
        .auth = .none,
    }};

    fn configuredBundle(raw: ?*anyopaque, _: *const configured_provider.Definition) provider_set.Bundle {
        return .{ .agent_stream = .{ .context = raw, .stream_fn = stream } };
    }
};

/// One routed child's turn: its route and the parent it runs under.
const RoutedChildCase = struct {
    provider: model_provider.ProviderId,
    model: []const u8,
    /// A libfx parent on a route its host manages holds the host marker
    /// instead of a Gateway key.
    parent_holds_host_marker: bool = false,
    /// Gives the child a libfx host's route rule, as ACP's does; without it,
    /// the child takes the CLI's.
    host_rule: bool = false,
    /// The Gateway key the libfx host hands fx, if any.
    host_gateway_key: ?[]const u8 = "host-gateway-key",
    /// A test's own route rule, in place of the host's.
    rule: ?RouteCredential = null,
    /// When the parent's credential is due for a refresh; null when never.
    credential_refresh_after_ms: ?i64 = null,
    child_name: ?[]const u8 = null,
    system_prompt: []const u8 = "",
    model_prompt_overlay: ?[]const u8 = null,
    overlay: []const u8 = "",
    capture_instructions: bool = false,
};

/// A refresh time long past, so the parent's credential is due now.
const refresh_long_past_ms: i64 = 1;
/// A refresh time in 2100, so the parent's credential is not yet due.
const refresh_far_future_ms: i64 = 4102444800000;

/// A route rule that keeps the child's copy until its refresh time and then
/// makes a new credential, as ACP's `server.credentialFits` does. It records
/// the copy it got.
const RefreshingRuleForTest = struct {
    calls: usize = 0,
    seen_refresh_after_ms: ?i64 = null,

    fn rule(self: *RefreshingRuleForTest) RouteCredential {
        return .{ .context = self, .prepare_fn = prepare };
    }

    fn prepare(
        raw: *anyopaque,
        alloc: Allocator,
        _: oauth_transport.Provider,
        _: model_provider.ProviderId,
        copy: CredentialInUse,
    ) RouteCredentialError!?credentials.Credential {
        const self: *RefreshingRuleForTest = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.seen_refresh_after_ms = copy.refresh_after_ms;
        const refresh_after_ms = copy.refresh_after_ms orelse return null;
        if (refresh_after_ms > io_mod.milliTimestamp()) return null;
        return .{ .token = try alloc.dupe(u8, "refreshed-key"), .source = copy.source.? };
    }
};

/// A route rule that fails with `err`.
const FailingRuleForTest = struct {
    err: RouteCredentialError,

    fn rule(self: *FailingRuleForTest) RouteCredential {
        return .{ .context = self, .prepare_fn = prepare };
    }

    fn prepare(
        raw: *anyopaque,
        _: Allocator,
        _: oauth_transport.Provider,
        _: model_provider.ProviderId,
        _: CredentialInUse,
    ) RouteCredentialError!?credentials.Credential {
        const self: *FailingRuleForTest = @ptrCast(@alignCast(raw));
        return self.err;
    }
};

/// A libfx host's rule for a child's route, in the shape of ACP's
/// `server.prepareChildCredentialForRoute`: the host marker on a route the
/// host manages, the child's copy when it is ready for the route, and the
/// host's Gateway key on Gateway.
const HostRouteRuleForTest = struct {
    gateway_key: ?[]const u8,
    /// The transport the parent's tool context holds, which the rule must not get raw.
    raw_transport: *anyopaque,
    calls: usize = 0,
    raw_transport_seen: bool = false,

    fn rule(self: *HostRouteRuleForTest) RouteCredential {
        return .{ .context = self, .prepare_fn = prepare };
    }

    fn prepare(
        raw: *anyopaque,
        alloc: Allocator,
        transport: oauth_transport.Provider,
        provider: model_provider.ProviderId,
        copy: CredentialInUse,
    ) RouteCredentialError!?credentials.Credential {
        const self: *HostRouteRuleForTest = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (transport.context == self.raw_transport) self.raw_transport_seen = true;
        if (model_provider.hostManagesRoute(provider, true)) return .{ .token = &.{}, .source = .host_managed };
        if (model_provider.authorizesCredential(provider, copy.source) and copy.token.len > 0) return null;
        const key = self.gateway_key orelse return error.ProviderCredentialUnavailable;
        return .{ .token = try alloc.dupe(u8, key), .source = .ai_gateway_api_key };
    }
};

/// Runs one child turn as `case` says, with a stored Grok and Codex login in
/// HOME that `prepareCredential` would read.
fn runRoutedChildForTest(case: RoutedChildCase) !RoutedChildForTest {
    const provider = case.provider;
    const model = case.model;
    const profile_paths = @import("../shared/profile_paths.zig");
    const stored_login_testing = @import("../auth/stored_login_testing.zig");
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    const login = "{\"version\":1,\"access_token\":\"stored-access\",\"refresh_token\":\"saved-refresh\",\"expires_at_ms\":4102444800000,\"account_id\":\"acct_fixture\"}";
    for ([_][]const u8{ profile_paths.grok_auth_file_name, profile_paths.chatgpt_auth_file_name }) |file_name| {
        var path_buf: [128]u8 = undefined;
        try home.tmp.dir.writeFile(io_mod.getIo(), .{
            .sub_path = try std.mem.print(&path_buf, ".fx/{s}", .{file_name}),
            .data = login,
            .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
        });
    }
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = RoutedChildForTest.resolve }, .{});
    defer host.deinit();
    const session_adapter = @import("../session/session_adapter.zig");
    const child = try session_adapter.Session.openChild(alloc, &parent.store, parent.parent.id(), "routed-child", parent.home, parent.seed(""));
    defer child.close();
    var turn = try execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    turn.active_work_id = "routed-work";
    var child_registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer child_registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "routed-work"),
        .message = try alloc.dupe(u8, "hello"),
        .permission_mode = .yolo,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try child_registry.appendPersistent(alloc, "routed-child", "worker", "", work);
    try parent.stateStore().save(alloc, child_registry);
    var resolver = @import("authority.zig").Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = RoutedChildForTest.resolve },
    };
    turn.live_authority = &resolver;
    turn.child_id = "routed-child";
    turn.child_name = case.child_name;
    var admission = try domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = model,
        .effort = .auto,
        .permission_mode = .yolo,
        .provider = provider,
    });
    defer admission.deinit(alloc);
    var observed: RoutedChildForTest = .{ .capture_alloc = if (case.capture_instructions) alloc else null };
    errdefer observed.deinitCaptured();
    const fake_stream: @import("../gateway/provider_set.zig").Bundle = .{
        .agent_stream = .{ .context = &observed, .stream_fn = RoutedChildForTest.stream },
    };
    const parent_key: []const u8 = if (case.parent_holds_host_marker) "" else "gateway-key";
    const parent_source: types.CredentialSource = if (case.parent_holds_host_marker) .host_managed else .ai_gateway_api_key;
    var host_rule: HostRouteRuleForTest = .{
        .gateway_key = case.host_gateway_key,
        .raw_transport = &observed,
    };
    var cancel = std.atomic.Value(bool).init(false);
    var parent_cancel = std.atomic.Value(bool).init(false);
    const registry = context_contract.Registry{ .default_provider = context_contract.empty_provider };
    const config = Config{
        .host = host,
        .tool_context = .{
            .workspace_root = "/tmp/workspace",
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 65536,
            .api_key = parent_key,
            .model = "parent-model",
            .provider = if (case.parent_holds_host_marker) .grok else .gateway,
            .credential_source = parent_source,
            .gateway_retry_count = 1,
            .gateway_chat_url = "",
            .agent_step_limit = 8,
            .permission_mode = .yolo,
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = turn.workerRuntime(),
            .session = turn.sessionRuntime(),
            .output_chunk_ctx = undefined,
            .on_output_chunk = RoutedChildForTest.output,
            .cancel_flag = &parent_cancel,
            .oauth_transport = .{ .context = &observed, .execute_fn = RoutedChildForTest.execute },
            .secret_store = .{
                .context = &observed,
                .backend_label = "counting store",
                .presence_fn = RoutedChildForTest.storePresence,
                .load_fn = RoutedChildForTest.storeLoad,
                .store_fn = RoutedChildForTest.storeWrite,
                .store_interactive_fn = RoutedChildForTest.storeInteractive,
            },
        },
        .provider_set = .{
            .gateway = fake_stream,
            .codex = fake_stream,
            .grok = fake_stream,
            .google = fake_stream,
            .definitions = &RoutedChildForTest.definitions,
            .configured_fn = RoutedChildForTest.configuredBundle,
            .configured_context = &observed,
        },
        .system_prompt = case.system_prompt,
        .model_prompt_overlay = case.model_prompt_overlay,
        .context_registry = registry,
        .context_enabled = false,
        .route_credential = case.rule orelse if (case.host_rule) host_rule.rule() else null,
        .credential_refresh_after_ms = case.credential_refresh_after_ms,
        .recovery_retry_budget_ms = null,
    };
    const message: domain.QueuedMessage = .{
        .id = @constCast("routed-message"),
        .source_id = @constCast("parent"),
        .content = @constCast("hello"),
        .system_prompt_overlay = @constCast(case.overlay),
        .created_at_ms = 0,
    };
    const outcome = run(config, &turn, message, admission, &cancel) catch |err| switch (err) {
        error.ProviderFailed, error.Cancelled => {
            observed.run_error = err;
            observed.failure = turn.failureDiagnostic();
            return observed;
        },
        else => return err,
    };
    try std.testing.expectEqual(execution.RunOutcome.completed, outcome);
    observed.rule_calls = host_rule.calls;
    observed.rule_saw_raw_transport = host_rule.raw_transport_seen;
    return observed;
}

test "a child on a route the host manages sends the host-managed credential and reads no login" {
    for ([_]struct { provider: model_provider.ProviderId, model: []const u8 }{
        .{ .provider = .grok, .model = "grok-4.5" },
        .{ .provider = .codex, .model = "gpt-5.4-mini" },
        .{ .provider = .google, .model = "gemini-3-pro" },
        .{ .provider = model_provider.parse("local-llama").?, .model = "llama" },
    }) |case| {
        const observed = try runRoutedChildForTest(.{ .provider = case.provider, .model = case.model, .host_rule = true });
        try std.testing.expectEqual(@as(usize, 1), observed.requests);
        try std.testing.expectEqual(types.CredentialSource.host_managed, observed.source.?);
        try std.testing.expectEqualStrings("", observed.secret());
        try std.testing.expectEqual(@as(usize, 0), observed.transport_calls);
        try std.testing.expectEqual(@as(usize, 0), observed.store_calls);
        try std.testing.expectEqual(@as(usize, 1), observed.rule_calls);
    }
}

test "a child's Gateway route in a host-managed host and its Grok route elsewhere keep their own credentials" {
    const gateway = try runRoutedChildForTest(.{ .provider = .gateway, .model = "parent-model", .host_rule = true });
    try std.testing.expectEqual(types.CredentialSource.ai_gateway_api_key, gateway.source.?);
    try std.testing.expectEqualStrings("gateway-key", gateway.secret());
    try std.testing.expectEqual(@as(usize, 0), gateway.transport_calls);

    const grok = try runRoutedChildForTest(.{ .provider = .grok, .model = "grok-4.5" });
    try std.testing.expectEqual(types.CredentialSource.grok_subscription, grok.source.?);
    try std.testing.expectEqualStrings("stored-access", grok.secret());
}

test "a Gateway child under a parent that holds the host marker sends the host's Gateway key" {
    const gateway = try runRoutedChildForTest(.{
        .provider = .gateway,
        .model = "parent-model",
        .parent_holds_host_marker = true,
        .host_rule = true,
    });
    try std.testing.expectEqual(@as(usize, 1), gateway.requests);
    try std.testing.expectEqual(types.CredentialSource.ai_gateway_api_key, gateway.source.?);
    try std.testing.expectEqualStrings("host-gateway-key", gateway.secret());
    try std.testing.expectEqual(@as(usize, 0), gateway.transport_calls);
    try std.testing.expectEqual(@as(usize, 0), gateway.store_calls);
    // The rule's refresh goes through the child's cancel, not the parent's raw transport.
    try std.testing.expect(!gateway.rule_saw_raw_transport);
}

test "a child whose route rule finds no credential fails as a missing credential and sends nothing" {
    const gateway = try runRoutedChildForTest(.{
        .provider = .gateway,
        .model = "parent-model",
        .parent_holds_host_marker = true,
        .host_rule = true,
        .host_gateway_key = null,
    });
    try std.testing.expectEqual(@as(usize, 0), gateway.requests);
    try std.testing.expectEqualStrings("model_credential_missing: parent-model", gateway.failure.?.view());
}

test "a child whose parent's credential is due for a refresh sends a new one, and keeps it before then" {
    var due: RefreshingRuleForTest = .{};
    const refreshed = try runRoutedChildForTest(.{
        .provider = .gateway,
        .model = "parent-model",
        .rule = due.rule(),
        .credential_refresh_after_ms = refresh_long_past_ms,
    });
    try std.testing.expectEqual(@as(usize, 1), due.calls);
    try std.testing.expectEqual(@as(?i64, refresh_long_past_ms), due.seen_refresh_after_ms);
    try std.testing.expectEqual(@as(usize, 1), refreshed.requests);
    try std.testing.expectEqualStrings("refreshed-key", refreshed.secret());

    var not_due: RefreshingRuleForTest = .{};
    const kept = try runRoutedChildForTest(.{
        .provider = .gateway,
        .model = "parent-model",
        .rule = not_due.rule(),
        .credential_refresh_after_ms = refresh_far_future_ms,
    });
    try std.testing.expectEqual(@as(?i64, refresh_far_future_ms), not_due.seen_refresh_after_ms);
    try std.testing.expectEqual(@as(usize, 1), kept.requests);
    try std.testing.expectEqualStrings("gateway-key", kept.secret());
}

test "a cancel during a child's route credential ends the run as a cancel with no failure" {
    var cancelled: FailingRuleForTest = .{ .err = error.Cancelled };
    const observed = try runRoutedChildForTest(.{ .provider = .grok, .model = "grok-4.5", .rule = cancelled.rule() });
    try std.testing.expectEqual(@as(?execution.ServiceError, error.Cancelled), observed.run_error);
    try std.testing.expect(observed.failure == null);
    try std.testing.expectEqual(@as(usize, 0), observed.requests);
}

test "a child whose route credential fails names the error and sends nothing" {
    for ([_]RouteCredentialError{ error.CredentialTemporarilyUnavailable, error.CredentialStorageUnavailable }) |err| {
        var failing: FailingRuleForTest = .{ .err = err };
        const observed = try runRoutedChildForTest(.{ .provider = .grok, .model = "grok-4.5", .rule = failing.rule() });
        try std.testing.expectEqual(@as(?execution.ServiceError, error.ProviderFailed), observed.run_error);
        var expected_buf: [128]u8 = undefined;
        const expected = try std.mem.print(&expected_buf, "model_credential_resolution_failed: {s}", .{@errorName(err)});
        const failure = observed.failure orelse return error.TestExpectedFailureDiagnostic;
        try std.testing.expectEqualStrings(expected, failure.view());
        try std.testing.expectEqual(@as(usize, 0), observed.requests);
    }
}

test "agent_adapter places sibling subagent role and instructions unmarked after BP2" {
    var first = try runRoutedChildForTest(.{
        .provider = .gateway,
        .model = "anthropic/claude-sonnet-4.6",
        .host_rule = true,
        .child_name = "alpha",
        .system_prompt = "shared base prompt",
        .model_prompt_overlay = "shared model overlay",
        .overlay = "be brief",
        .capture_instructions = true,
    });
    defer first.deinitCaptured();
    var second = try runRoutedChildForTest(.{
        .provider = .gateway,
        .model = "anthropic/claude-sonnet-4.6",
        .host_rule = true,
        .child_name = "beta",
        .system_prompt = "shared base prompt",
        .model_prompt_overlay = "shared model overlay",
        .overlay = "be thorough",
        .capture_instructions = true,
    });
    defer second.deinitCaptured();

    const a = first.captured_instructions.items;
    const b = second.captured_instructions.items;
    try std.testing.expect(a.len >= 3);
    try std.testing.expect(b.len >= 3);
    try std.testing.expectEqualStrings("shared base prompt", a[0].content);
    try std.testing.expect(a[0].cache_breakpoint);
    try std.testing.expectEqualStrings("shared model overlay", a[1].content);
    try std.testing.expect(a[1].cache_breakpoint);
    try std.testing.expectEqualStrings(a[0].content, b[0].content);
    try std.testing.expectEqualStrings(a[1].content, b[1].content);
    try std.testing.expect(!a[2].cache_breakpoint);
    try std.testing.expect(!b[2].cache_breakpoint);
    try std.testing.expect(std.mem.find(u8, a[2].content, "You are the subagent \"alpha\", started by \"main\".") != null);
    try std.testing.expect(std.mem.find(u8, a[2].content, "<subagent_instructions>\nbe brief\n</subagent_instructions>") != null);
    try std.testing.expect(std.mem.find(u8, b[2].content, "You are the subagent \"beta\", started by \"main\".") != null);
    try std.testing.expect(std.mem.find(u8, b[2].content, "<subagent_instructions>\nbe thorough\n</subagent_instructions>") != null);
}

test "noteCallActivity records live call start time on the awake clock" {
    const authority = @import("authority.zig");
    const builtin_tools = @import("../../builtins/tools.zig");
    const live_metrics = @import("live_metrics.zig");
    const managed_execution = @import("../execution/managed_execution.zig");
    const session_adapter = @import("../session/session_adapter.zig");
    const Hooks = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(alloc, &.{"read_file"}, &.{}, .{}, &.{});
        }
        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}
    };
    const NowClock = struct {
        previous: ?std.Io,
        var vtable: std.Io.VTable = undefined;
        var base: std.Io = undefined;
        var real_ms: std.atomic.Value(i64) = .init(0);
        var awake_ms: std.atomic.Value(i64) = .init(0);

        fn install() @This() {
            base = io_mod.getIo();
            vtable = base.vtable.*;
            vtable.now = now;
            real_ms.store(1_700_000_000_000, .seq_cst);
            awake_ms.store(0, .seq_cst);
            return .{ .previous = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &vtable }) };
        }

        fn deinit(self: *@This()) void {
            io_mod.restoreIoForTest(self.previous);
        }

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            return switch (clock) {
                .awake => .fromNanoseconds(@as(i96, awake_ms.load(.seq_cst)) * std.time.ns_per_ms),
                .real => .fromNanoseconds(@as(i96, real_ms.load(.seq_cst)) * std.time.ns_per_ms),
                else => base.vtable.now(userdata, clock),
            };
        }
    };

    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Hooks.resolve }, .{});
    defer host.deinit();
    const child = try session_adapter.Session.openChild(alloc, &parent.store, parent.parent.id(), "clock-child", parent.home, parent.seed(""));
    defer child.close();
    var turn = try execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    var metrics: live_metrics.LiveMetrics = .{};
    turn.live_metrics = &metrics;
    var admission = try domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "parent-model",
        .effort = .auto,
        .permission_mode = .yolo,
    });
    defer admission.deinit(alloc);
    var managed = managed_execution.Runtime.init(alloc);
    defer managed.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const registry = context_contract.Registry{ .default_provider = context_contract.empty_provider };
    var context: Context = .{
        .config = .{
            .host = host,
            .tool_context = .{
                .workspace_root = parent.home,
                .ignored_list_entries = &.{},
                .max_list_entries = 100,
                .max_read_file_lines = 400,
                .max_read_file_line_len = 2000,
                .max_command_output_bytes = 65536,
                .api_key = "",
                .model = "parent-model",
                .provider = .gateway,
                .credential_source = .host_managed,
                .gateway_retry_count = 1,
                .gateway_chat_url = "",
                .agent_step_limit = 8,
                .permission_mode = .yolo,
                .permission_grants = &.{},
                .permission_rules = .{},
                .worker = turn.workerRuntime(),
                .session = turn.sessionRuntime(),
                .tool_registry = builtin_tools.registry,
                .managed_executions = &managed,
                .output_chunk_ctx = undefined,
                .on_output_chunk = Hooks.output,
                .cancel_flag = &cancel,
            },
            .provider_set = .{ .gateway = .{}, .codex = .{}, .grok = .{}, .google = .{} },
            .system_prompt = "",
            .context_registry = registry,
            .context_enabled = false,
            .recovery_retry_budget_ms = null,
        },
        .turn = &turn,
        .admission = admission,
        .cancel = &cancel,
        .subagent_id = 1,
    };

    var clock = NowClock.install();
    defer clock.deinit();
    noteCallActivity(&context, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .step_id = 1, .call_id = "tc-1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{}",
    } });
    NowClock.real_ms.store(1_700_000_060_000, .seq_cst);
    NowClock.awake_ms.store(5_000, .seq_cst);
    const current = (metrics.currentStatus() orelse return error.TestExpectedEqual).call orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(i64, 0), current.started_ms);
    try std.testing.expectEqual(@as(u64, 5_000), current.runningMs(io_mod.awakeMilliTimestamp()));

    try pushLiveEvent(@ptrCast(&context), .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 2, .phase = .thinking } });
    const activity = metrics.currentStatus().?.activity.?;
    try std.testing.expectEqual(@as(u32, 1), activity.step_count);
    try std.testing.expectEqual(@as(?types.TurnPhase, .thinking), activity.phase);
    try std.testing.expectEqual(@as(i64, 5_000), activity.phase_started_ms);
}

const CancelMarkTest = struct {
    const agent_stream = @import("../agent/stream_provider.zig");
    const session_adapter = @import("../session/session_adapter.zig");

    fn message() domain.QueuedMessage {
        return .{
            .id = @constCast("cancel-message"),
            .source_id = @constCast("parent"),
            .content = @constCast("hello"),
            .created_at_ms = 0,
        };
    }

    fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
        return authority_mod.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
    }

    fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}

    fn unexpectedStream(_: ?*anyopaque, _: Allocator, _: agent_stream.ModelRequest) anyerror!agent_stream.Result {
        return error.TestUnexpectedResult;
    }

    fn config(
        host: *tool_host.Runtime,
        turn: *execution.TurnContext,
        workspace: []const u8,
        parent_cancel: *std.atomic.Value(bool),
        stream: agent_stream.Provider,
    ) Config {
        const registry = context_contract.Registry{ .default_provider = context_contract.empty_provider };
        return .{
            .host = host,
            .tool_context = .{
                .workspace_root = workspace,
                .ignored_list_entries = &.{},
                .max_list_entries = 100,
                .max_read_file_lines = 400,
                .max_read_file_line_len = 2000,
                .max_command_output_bytes = 65536,
                .api_key = "",
                .model = "parent-model",
                .provider = .gateway,
                .credential_source = .host_managed,
                .gateway_retry_count = 1,
                .gateway_chat_url = "",
                .agent_step_limit = 8,
                .permission_mode = .yolo,
                .permission_grants = &.{},
                .permission_rules = .{},
                .worker = turn.workerRuntime(),
                .session = turn.sessionRuntime(),
                .output_chunk_ctx = undefined,
                .on_output_chunk = output,
                .cancel_flag = parent_cancel,
            },
            .provider_set = .{
                .gateway = .{ .agent_stream = stream },
                .codex = .{},
                .grok = .{},
                .google = .{},
            },
            .system_prompt = "",
            .context_registry = registry,
            .context_enabled = false,
            .recovery_retry_budget_ms = null,
        };
    }

    fn readLog(alloc: Allocator, parent: *const child_state.TestParent, child: *const session_adapter.Session) ![]u8 {
        const path = try std.Io.Dir.path.join(alloc, &.{ ".fx", "sessions", "v2", child.id(), "log.jsonl" });
        defer alloc.free(path);
        return parent.tmp.dir.readFileAlloc(io_mod.getIo(), path, alloc, .limited(1 << 24));
    }
};

test "plain subagent run owns its open log turn and writes turn_cancelling on mid-turn cancel (D108)" {
    const cancel_marker = @import("../session/cancel_marker.zig");
    const session_adapter = @import("../session/session_adapter.zig");
    const agent_stream = @import("../agent/stream_provider.zig");
    const Model = struct {
        child: *session_adapter.Session,
        marks: *session_adapter.TurnMarks,
        cancel: *std.atomic.Value(bool),
        called: bool = false,
        saw_open: bool = false,
        saw_owner: u64 = 0,
        saw_final: bool = false,

        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream.ModelRequest) anyerror!agent_stream.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.called = true;
            self.saw_open = self.child.turn_open;
            self.saw_owner = self.child.open_owner;
            if (self.saw_open and self.saw_owner == 3) {
                self.marks.request(3);
                const deadline = io_mod.awakeMilliTimestamp() + 10_000;
                while (!self.marks.isFinal(3) and io_mod.awakeMilliTimestamp() < deadline) {
                    std.Thread.yield() catch {};
                }
                self.saw_final = self.marks.isFinal(3);
            }
            self.cancel.store(true, .seq_cst);
            return error.Cancelled;
        }
    };

    const alloc = std.testing.allocator;
    cancel_marker.resetForTest();
    defer cancel_marker.resetForTest();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = CancelMarkTest.resolve }, .{});
    defer host.deinit();
    const child = try session_adapter.Session.openChild(alloc, &parent.store, parent.parent.id(), "mid-cancel-child", parent.home, parent.seed(""));
    defer child.close();
    var turn = try execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    var work_marks: session_adapter.TurnMarks = .{};
    turn.active_work_id = "mid-cancel-work";
    turn.turn_marks = &work_marks;
    turn.host_turn = 3;
    var admission = try domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "parent-model",
        .effort = .auto,
        .permission_mode = .yolo,
        .provider = .gateway,
    });
    defer admission.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    var parent_cancel = std.atomic.Value(bool).init(false);
    var model: Model = .{ .child = child, .marks = &work_marks, .cancel = &cancel };
    const cfg = CancelMarkTest.config(host, &turn, parent.home, &parent_cancel, .{ .context = &model, .stream_fn = Model.stream });
    const outcome = run(cfg, &turn, CancelMarkTest.message(), admission, &cancel) catch |err| switch (err) {
        error.Cancelled => execution.RunOutcome.paused,
        else => return err,
    };
    try std.testing.expectEqual(execution.RunOutcome.paused, outcome);
    try std.testing.expect(model.called);
    try std.testing.expect(model.saw_open);
    try std.testing.expectEqual(@as(u64, 3), model.saw_owner);
    try std.testing.expect(model.saw_final);
    const log = try CancelMarkTest.readLog(alloc, &parent, child);
    defer alloc.free(log);
    const cancelling_at = std.mem.find(u8, log, "\"kind\":\"turn_cancelling\"") orelse return error.TestExpectedEqual;
    const interrupted_at = std.mem.find(u8, log, "\"kind\":\"turn_interrupted\"") orelse return error.TestExpectedEqual;
    try std.testing.expect(cancelling_at < interrupted_at);
}

test "plain subagent run embeds turn_cancelling when stopped before beginTurn (D108)" {
    const cancel_marker = @import("../session/cancel_marker.zig");
    const session_adapter = @import("../session/session_adapter.zig");
    const alloc = std.testing.allocator;
    cancel_marker.resetForTest();
    defer cancel_marker.resetForTest();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = CancelMarkTest.resolve }, .{});
    defer host.deinit();
    const child = try session_adapter.Session.openChild(alloc, &parent.store, parent.parent.id(), "pre-cancel-child", parent.home, parent.seed(""));
    defer child.close();
    var turn = try execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    var work_marks: session_adapter.TurnMarks = .{};
    turn.active_work_id = "pre-cancel-work";
    turn.turn_marks = &work_marks;
    turn.host_turn = 3;
    var admission = try domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "parent-model",
        .effort = .auto,
        .permission_mode = .yolo,
        .provider = .gateway,
    });
    defer admission.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(true);
    var parent_cancel = std.atomic.Value(bool).init(false);
    work_marks.request(3);
    const cfg = CancelMarkTest.config(host, &turn, parent.home, &parent_cancel, .{ .context = null, .stream_fn = CancelMarkTest.unexpectedStream });
    const outcome = run(cfg, &turn, CancelMarkTest.message(), admission, &cancel) catch |err| switch (err) {
        error.Cancelled => execution.RunOutcome.paused,
        else => return err,
    };
    try std.testing.expectEqual(execution.RunOutcome.paused, outcome);
    try std.testing.expect(work_marks.isFinal(3));
    const log = try CancelMarkTest.readLog(alloc, &parent, child);
    defer alloc.free(log);
    try std.testing.expect(std.mem.find(u8, log, "\"kind\":\"turn_cancelling\"") != null);
}

test "plain subagent run releases cancel marker watch when beginTurn fails" {
    const cancel_marker = @import("../session/cancel_marker.zig");
    const session_adapter = @import("../session/session_adapter.zig");
    const alloc = std.testing.allocator;
    cancel_marker.resetForTest();
    defer cancel_marker.resetForTest();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = CancelMarkTest.resolve }, .{});
    defer host.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{});
    const child = try session_adapter.Session.openChild(failing.allocator(), &parent.store, parent.parent.id(), "fail-open-child", parent.home, parent.seed(""));
    var child_open = true;
    defer if (child_open) {
        failing.fail_index = std.math.maxInt(usize);
        child.close();
    };
    var turn = try execution.TurnContext.init(alloc, child, 0);
    var turn_open = true;
    defer if (turn_open) turn.deinit();
    var work_marks: session_adapter.TurnMarks = .{};
    turn.active_work_id = "fail-open-work";
    turn.turn_marks = &work_marks;
    turn.host_turn = 3;
    var admission = try domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = "parent-model",
        .effort = .auto,
        .permission_mode = .yolo,
        .provider = .gateway,
    });
    defer admission.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    var parent_cancel = std.atomic.Value(bool).init(false);
    const cfg = CancelMarkTest.config(host, &turn, parent.home, &parent_cancel, .{ .context = null, .stream_fn = CancelMarkTest.unexpectedStream });
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, run(cfg, &turn, CancelMarkTest.message(), admission, &cancel));
    try std.testing.expect(child.watches_cancel);
    try std.testing.expect(!child.turn_open);
    try std.testing.expectEqual(@as(u64, 0), child.open_owner);
    failing.fail_index = std.math.maxInt(usize);
    turn_open = false;
    turn.deinit();
    child_open = false;
    child.close();
    session_adapter.stopCancelMarker();
    try std.testing.expect(!cancel_marker.runningForTest());
    try std.testing.expectEqual(@as(u32, 0), cancel_marker.markersRunningForTest());
}

test "recovery_retry_budget_ms is required on both Configs and exhausted stays off agent_adapter" {
    inline for (.{ Config, agent_runtime.Config }) |T| {
        const info = @typeInfo(T).@"struct";
        comptime var found = false;
        inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
            if (comptime std.mem.eql(u8, name, "recovery_retry_budget_ms")) {
                found = true;
                try std.testing.expect(Field == ?u64);
                try std.testing.expect(attrs.default_value_ptr == null);
            }
        }
        try std.testing.expect(found);
    }
    try std.testing.expect(!@hasField(Config, "recovery_retry_budget_exhausted"));
}

test "agent_adapter forwards recovery_retry_budget_ms on transient 503 and dropped streams" {
    const Mode = enum { http_503, dropped, retry_then_ok };
    const Stub = struct {
        mode: Mode,
        calls: usize = 0,
        fn stream(raw: ?*anyopaque, _: Allocator, request: CancelMarkTest.agent_stream.ModelRequest) anyerror!CancelMarkTest.agent_stream.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            if (!request.delivery.beginDelivery()) return error.Cancelled;
            self.calls += 1;
            return switch (self.mode) {
                .http_503 => .{ .failed = .{ .kind = .unavailable, .http_status = .service_unavailable, .retry_after_seconds = 1 } },
                .dropped => {
                    request.attempt_evidence.network_failure = .{ .cause = .transport_interrupted, .delivery = .possibly_sent };
                    return error.ReadFailed;
                },
                .retry_then_ok => if (self.calls == 1)
                    .{ .failed = .{ .kind = .unavailable, .http_status = .service_unavailable, .retry_after_seconds = 1 } }
                else
                    .{ .completed = .{ .completion = .{ .content = "ok", .finish_reason = .stop } } },
            };
        }
    };
    const cases = [_]struct { mode: Mode, budget_ms: ?u64, fail: bool, calls: usize }{
        .{ .mode = .http_503, .budget_ms = 100, .fail = true, .calls = 1 },
        .{ .mode = .dropped, .budget_ms = 100, .fail = true, .calls = 1 },
        .{ .mode = .retry_then_ok, .budget_ms = null, .fail = false, .calls = 2 },
        .{ .mode = .retry_then_ok, .budget_ms = 300_000, .fail = false, .calls = 2 },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = CancelMarkTest.resolve }, .{});
        defer host.deinit();
        const child = try CancelMarkTest.session_adapter.Session.openChild(alloc, &parent.store, parent.parent.id(), "budget-child", parent.home, parent.seed(""));
        defer child.close();
        var turn = try execution.TurnContext.init(alloc, child, 0);
        defer turn.deinit();
        turn.active_work_id = "budget-work";
        var admission = try domain.captureAdmission(alloc, .{
            .parent_id = parent.parent.id(),
            .source_id = parent.parent.id(),
            .model = "parent-model",
            .effort = .auto,
            .permission_mode = .yolo,
            .provider = .gateway,
        });
        defer admission.deinit(alloc);
        var cancel = std.atomic.Value(bool).init(false);
        var parent_cancel = std.atomic.Value(bool).init(false);
        var stub: Stub = .{ .mode = case.mode };
        var cfg = CancelMarkTest.config(host, &turn, parent.home, &parent_cancel, .{ .context = &stub, .stream_fn = Stub.stream });
        cfg.recovery_retry_budget_ms = case.budget_ms;
        const result = run(cfg, &turn, CancelMarkTest.message(), admission, &cancel);
        if (case.fail) {
            try std.testing.expectError(error.ProviderFailed, result);
            try std.testing.expect(turn.failure_diagnostic != null);
        } else {
            try std.testing.expectEqual(execution.RunOutcome.completed, try result);
        }
        try std.testing.expectEqual(case.calls, stub.calls);
    }
}

test "agent adapter defaults and forwards omit reasoning summary" {
    const info = @typeInfo(Config).@"struct";
    comptime var found = false;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        if (comptime std.mem.eql(u8, name, "omit_reasoning_summary")) {
            found = true;
            try std.testing.expect(Field == bool);
            try std.testing.expect(attrs.default_value_ptr != null);
            const default_ptr: *const bool = @ptrCast(@alignCast(attrs.default_value_ptr.?));
            try std.testing.expect(!default_ptr.*);
        }
    }
    try std.testing.expect(found);

    const Stub = struct {
        observed: ?bool = null,
        fn stream(raw: ?*anyopaque, _: Allocator, request: CancelMarkTest.agent_stream.ModelRequest) anyerror!CancelMarkTest.agent_stream.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            if (!request.delivery.beginDelivery()) return error.Cancelled;
            self.observed = request.provider_options.omit_reasoning_summary;
            return .{ .completed = .{ .completion = .{ .content = "ok", .finish_reason = .stop } } };
        }
    };

    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |omit| {
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = CancelMarkTest.resolve }, .{});
        defer host.deinit();
        const child = try CancelMarkTest.session_adapter.Session.openChild(alloc, &parent.store, parent.parent.id(), "summary-child", parent.home, parent.seed(""));
        defer child.close();
        var turn = try execution.TurnContext.init(alloc, child, 0);
        defer turn.deinit();
        turn.active_work_id = "summary-work";
        var admission = try domain.captureAdmission(alloc, .{
            .parent_id = parent.parent.id(),
            .source_id = parent.parent.id(),
            .model = "openai/gpt-5.5",
            .effort = .auto,
            .permission_mode = .yolo,
            .provider = .gateway,
        });
        defer admission.deinit(alloc);
        var cancel = std.atomic.Value(bool).init(false);
        var parent_cancel = std.atomic.Value(bool).init(false);
        var stub: Stub = .{};
        var cfg = CancelMarkTest.config(host, &turn, parent.home, &parent_cancel, .{ .context = &stub, .stream_fn = Stub.stream });
        try std.testing.expect(!cfg.omit_reasoning_summary);
        cfg.omit_reasoning_summary = omit;
        try std.testing.expectEqual(execution.RunOutcome.completed, try run(cfg, &turn, CancelMarkTest.message(), admission, &cancel));
        try std.testing.expectEqual(@as(?bool, omit), stub.observed);
    }
}

const DetachedCancelTest = struct {
    const builtin = @import("builtin");
    const managed_execution = @import("../execution/managed_execution.zig");
    const Mode = enum { none, steer, handoff, worker_cancel, direct_cancel, both_cancel };

    parent: child_state.TestParent = undefined,
    host: *tool_host.Runtime = undefined,
    child: *CancelMarkTest.session_adapter.Session = undefined,
    turn: execution.TurnContext = undefined,
    admission: domain.AdmissionSnapshot = undefined,
    cancel: std.atomic.Value(bool) = .init(false),
    parent_cancel: std.atomic.Value(bool) = .init(false),
    context: Context = undefined,

    fn init(self: *DetachedCancelTest, alloc: Allocator) !void {
        self.* = .{};
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.host = try tool_host.Runtime.create(alloc, &self.parent.children, .{ .resolve_fn = CancelMarkTest.resolve }, .{});
        errdefer self.host.deinit();
        self.child = try self.parent.openChild("detached-cancel-child", &.{});
        errdefer self.child.close();
        self.turn = try execution.TurnContext.init(alloc, self.child, 0);
        errdefer self.turn.deinit();
        self.admission = try domain.captureAdmission(alloc, .{ .parent_id = self.parent.parent.id(), .source_id = self.parent.parent.id(), .model = "parent-model", .effort = .auto });
        var cfg = CancelMarkTest.config(self.host, &self.turn, self.parent.home, &self.parent_cancel, .{ .context = null, .stream_fn = CancelMarkTest.unexpectedStream });
        cfg.tool_context.lifecycle_scope.kind = .ask;
        cfg.tool_context.session_allocator = alloc;
        self.context = .{ .config = cfg, .turn = &self.turn, .admission = self.admission, .cancel = &self.cancel, .subagent_id = 1 };
    }

    fn deinit(self: *DetachedCancelTest, alloc: Allocator) void {
        self.admission.deinit(alloc);
        self.turn.deinit();
        self.child.close();
        self.host.deinit();
        self.parent.deinit();
    }

    fn applyMode(self: *DetachedCancelTest, active: u64, mode: Mode) void {
        const w = self.turn.workerRuntime();
        w.active_turn_id = active;
        w.worker_cancel_requested.store(mode == .steer or mode == .handoff, .seq_cst);
        w.turn_cancel_requested.store(false, .seq_cst);
        w.steering_cancel_turn_id = if (mode == .steer) active else null;
        w.handed_off_turn_id = if (mode == .handoff) active else 0;
        self.cancel.store(mode == .direct_cancel or mode == .both_cancel, .seq_cst);
        if (mode == .worker_cancel or mode == .both_cancel) w.requestCancel();
    }

    fn startSleep(rt: *managed_execution.Runtime, alloc: Allocator, id: []const u8) !void {
        const cmd = "exec sleep 30";
        const auth: command_admission.CommandExecutionAuthority = .{ .shell_allowed = .{ .fingerprint = .init(.{ .command = cmd, .resolved_cwd = "/tmp", .target_os = builtin.target.os.tag, .environment = .legacy }), .source = .yolo } };
        var prep = try rt.startCaptured(alloc, .{ .execution_id = id, .command = cmd, .cwd = "/tmp", .environment = .legacy, .authority = auth, .max_output_bytes = 256, .timeout_ms = 30_000, .command_artifact_dir = null, .yield_time_ms = 0 });
        defer prep.deinit(alloc);
        try rt.commitDelivery(prep.snapshot.execution_id, prep.reservation_id);
    }

    fn waitNotRunning(rt: *managed_execution.Runtime, id: []const u8) bool {
        const deadline = io_mod.awakeMilliTimestamp() + 10_000;
        while ((rt.stateFor(id) orelse .lost) == .running and io_mod.awakeMilliTimestamp() < deadline) std.Thread.yield() catch {};
        return (rt.stateFor(id) orelse .lost) != .running;
    }

    fn waitTrace(trace: *const debug_trace.TestTraceFile, alloc: Allocator, needle: []const u8) ![]const u8 {
        const deadline = io_mod.awakeMilliTimestamp() + 10_000;
        while (true) {
            const text: []const u8 = switch (io_mod.readRegularFile(alloc, trace.path, 64 * 1024)) {
                .bytes => |b| b,
                .missing => try alloc.dupe(u8, ""),
                .unreadable, .too_large => return error.TestUnexpectedResult,
            };
            if (std.mem.find(u8, text, needle) != null or io_mod.awakeMilliTimestamp() >= deadline) return text;
            alloc.free(text);
            std.Thread.yield() catch {};
        }
    }
};

test "subagent runtimeDeps wires explicit cancel and stops only the cancelled turn's timeout-yielded commands" {
    const alloc = std.testing.allocator;
    var f: DetachedCancelTest = undefined;
    try f.init(alloc);
    defer f.deinit(alloc);
    const deps = runtimeDeps(&f.context, null);
    const explicit_fn = deps.turn_ends_by_explicit_cancel orelse return error.TestExpectedExplicitCancelCallback;
    const stop_fn = deps.stop_steering_detached_commands orelse return error.TestExpectedStopDetachedCallback;

    const Case = struct { turn_id: u64, mode: DetachedCancelTest.Mode, want: bool };
    for ([_]Case{
        .{ .turn_id = 0, .mode = .both_cancel, .want = false },
        .{ .turn_id = 21, .mode = .none, .want = false },
        .{ .turn_id = 21, .mode = .steer, .want = false },
        .{ .turn_id = 21, .mode = .handoff, .want = false },
        .{ .turn_id = 99, .mode = .worker_cancel, .want = false },
        .{ .turn_id = 21, .mode = .worker_cancel, .want = true },
        .{ .turn_id = 21, .mode = .direct_cancel, .want = true },
        .{ .turn_id = 99, .mode = .direct_cancel, .want = true },
    }) |c| {
        f.applyMode(21, c.mode);
        try std.testing.expectEqual(c.want, explicit_fn(deps.ctx, c.turn_id));
    }

    try stop_fn(deps.ctx, 21);
    if (comptime DetachedCancelTest.builtin.target.os.tag == .wasi or DetachedCancelTest.builtin.target.os.tag == .windows) return;
    var trace = try debug_trace.TestTraceFile.start(alloc, "detached-stop.log", "shell");
    defer trace.deinit(alloc);
    var rt = DetachedCancelTest.managed_execution.Runtime.init(alloc);
    defer rt.deinit();
    defer rt.terminateForProcessExit();
    f.context.config.tool_context.managed_executions = &rt;
    try DetachedCancelTest.startSleep(&rt, alloc, "child-timed");
    try DetachedCancelTest.startSleep(&rt, alloc, "child-bg");
    try DetachedCancelTest.startSleep(&rt, alloc, "parent-timed");
    rt.markTimeoutYielded("child-timed", 21);
    rt.markTimeoutYielded("parent-timed", 10);

    try stop_fn(deps.ctx, 21);
    try std.testing.expect(DetachedCancelTest.waitNotRunning(&rt, "child-timed"));
    try std.testing.expectEqual(DetachedCancelTest.managed_execution.SnapshotState.running, rt.stateFor("child-bg").?);
    try std.testing.expectEqual(DetachedCancelTest.managed_execution.SnapshotState.running, rt.stateFor("parent-timed").?);
    const done = "steering-detached command stops done turn_id=21 count=1";
    const text = try DetachedCancelTest.waitTrace(&trace, alloc, done);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, done) != null);
    try std.testing.expect(std.mem.find(u8, text, "stopping steering-detached command session_id=child-timed turn_id=21 reason=turn_cancelled") != null);
    try std.testing.expect(std.mem.find(u8, text, "dropped=background_command_stop") == null);
}

test "subagent runtimeDeps explicit cancel and detached command isolation fuzz" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0x5eed_c4a1_0001_0002;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const edges = [_]u64{ 0, 1, 2, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
    const modes = std.meta.tags(DetachedCancelTest.Mode);
    var f: DetachedCancelTest = undefined;
    try f.init(alloc);
    defer f.deinit(alloc);
    const deps = runtimeDeps(&f.context, null);
    const explicit_fn = deps.turn_ends_by_explicit_cancel orelse return error.TestExpectedExplicitCancelCallback;
    const stop_fn = deps.stop_steering_detached_commands orelse return error.TestExpectedStopDetachedCallback;

    for (0..256) |trial| {
        const turn_id = if (rand.boolean()) edges[rand.uintLessThan(usize, edges.len)] else rand.int(u64);
        const active = if (rand.boolean()) edges[rand.uintLessThan(usize, edges.len)] else rand.int(u64);
        const mode = modes[rand.uintLessThan(usize, modes.len)];
        f.context.config.tool_context.lifecycle_scope.kind = if (rand.boolean()) .ask else .acp;
        f.applyMode(active, mode);
        const want = turn_id != 0 and (mode == .direct_cancel or mode == .both_cancel or (turn_id == active and mode == .worker_cancel));
        const got = explicit_fn(deps.ctx, turn_id);
        const subagent = f.context.toolContext().lifecycle_scope.kind == .subagent;
        if (got != want or !subagent) {
            std.debug.print("seed=0x{x} trial={d} turn={d} active={d} mode={t} want={} got={} subagent={}\n", .{ seed, trial, turn_id, active, mode, want, got, subagent });
            return error.TestUnexpectedResult;
        }
        var rt = DetachedCancelTest.managed_execution.Runtime.init(alloc);
        defer rt.deinit();
        var want_mask: u4 = 0;
        var names: [4][8]u8 = undefined;
        for (0..4) |i| {
            const id = try std.mem.print(&names[i], "tty-{d}", .{i});
            const running = rand.boolean();
            const owner = switch (rand.uintLessThan(u8, 3)) {
                0 => turn_id,
                1 => active,
                else => rand.int(u64),
            };
            const mark_to = rand.boolean();
            const mark_st = rand.boolean();
            var prep = try rt.registerTty(alloc, .{ .execution_id = id, .command = "true", .state = if (running) .running else .{ .completed = .{ .exit_code = 0 } }, .max_output_bytes = 64, .published_running = true });
            defer prep.deinit(alloc);
            try rt.commitDelivery(prep.snapshot.execution_id, prep.reservation_id);
            if (mark_to) rt.markTimeoutYielded(id, owner);
            if (mark_st) rt.markSteeringDetached(id, owner);
            if (running and owner == turn_id and (mark_st or (subagent and mark_to))) want_mask |= @as(u4, 1) << @intCast(i);
        }
        if (want and rand.boolean()) {
            const taken = try rt.takeDetached(alloc, turn_id, subagent);
            defer {
                for (taken) |id| alloc.free(id);
                alloc.free(taken);
            }
            var got_mask: u4 = 0;
            for (taken) |id| got_mask |= @as(u4, 1) << @intCast(id[4] - '0');
            if (got_mask != want_mask) {
                std.debug.print("seed=0x{x} trial={d} turn={d} want_mask={b} got_mask={b}\n", .{ seed, trial, turn_id, want_mask, got_mask });
                return error.TestUnexpectedResult;
            }
            const again = try rt.takeDetached(alloc, turn_id, subagent);
            defer {
                for (again) |id| alloc.free(id);
                alloc.free(again);
            }
            try std.testing.expectEqual(@as(usize, 0), again.len);
        }
    }

    if (comptime DetachedCancelTest.builtin.target.os.tag == .wasi or DetachedCancelTest.builtin.target.os.tag == .windows) return;
    for (0..20) |trial| {
        const child_turn: u64 = 100 + trial;
        const mode: DetachedCancelTest.Mode = if (trial == 0) .worker_cancel else modes[rand.uintLessThan(usize, modes.len)];
        f.context.config.tool_context.lifecycle_scope.kind = if (rand.boolean()) .ask else .acp;
        f.applyMode(child_turn, mode);
        var rt = DetachedCancelTest.managed_execution.Runtime.init(alloc);
        defer rt.deinit();
        defer rt.terminateForProcessExit();
        f.context.config.tool_context.managed_executions = &rt;
        defer f.context.config.tool_context.managed_executions = null;
        var expect_stop = [_]bool{ false, false, false };
        var ids: [3][8]u8 = undefined;
        const do_stop = explicit_fn(deps.ctx, child_turn);
        for (0..3) |i| {
            const id = try std.mem.print(&ids[i], "live-{d}", .{i});
            try DetachedCancelTest.startSleep(&rt, alloc, id);
            if (i == 0 or (i == 1 and rand.boolean())) {
                rt.markTimeoutYielded(id, child_turn);
                expect_stop[i] = do_stop;
            } else if (i == 2) rt.markTimeoutYielded(id, 200 + trial);
        }
        if (do_stop) try stop_fn(deps.ctx, child_turn);
        for (0..3) |i| {
            const ok = if (expect_stop[i]) DetachedCancelTest.waitNotRunning(&rt, ids[i][0..6]) else rt.stateFor(ids[i][0..6]).? == .running;
            if (!ok) {
                std.debug.print("seed=0x{x} live_trial={d} slot={d} expect_stop={} mode={t}\n", .{ seed, trial, i, expect_stop[i], mode });
                return error.TestUnexpectedResult;
            }
        }
    }
}

const McpCallLiveAuthTest = struct {
    const session_permission_state = @import("../permissions/session_permission_state.zig");
    const child_id = "child-live-auth";

    const Host = struct {
        mode: ?types.PermissionMode = .yolo,
        integrations: []const []const u8 = &.{},
        rules: types.PermissionRuleSet = .{},
        grants: []const types.PermissionGrant = &.{},
        permission_state: session_permission_state.State = .{},
        mcp_view: ?mcp_access.View = null,
        fail_unavailable: bool = false,
        resolve_calls: usize = 0,
        mutex_held_during_resolve: bool = false,
        credential_mutex: ?*std.Io.Mutex = null,
        flip_ended: ?*std.atomic.Value(bool) = null,
        flip_ctx_cancel: ?*std.atomic.Value(bool) = null,
        flip_open_cancel: ?*std.atomic.Value(bool) = null,

        fn resolve(raw: ?*anyopaque, alloc: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.resolve_calls += 1;
            if (self.credential_mutex) |mutex| {
                if (mutex.tryLock()) mutex.unlock(io_mod.getIo()) else self.mutex_held_during_resolve = true;
            }
            if (self.flip_ended) |flag| flag.store(true, .seq_cst);
            if (self.flip_ctx_cancel) |flag| flag.store(true, .seq_cst);
            if (self.flip_open_cancel) |flag| flag.store(true, .release);
            if (self.fail_unavailable) return error.HostAuthorityUnavailable;
            return authority_mod.HostAuthority.captureWithPermissionStateAndMcpView(
                alloc,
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

    base: DetachedCancelTest = undefined,
    host_state: Host = .{},
    resolver: authority_mod.Resolver = undefined,
    admitted_view: mcp_access.View = undefined,
    live_view: mcp_access.View = undefined,
    saved_admitted_view: ?mcp_access.View = null,

    fn makeView(alloc: Allocator, gen: u64, owner: []const u8, parent: []const u8, server_names: []const []const u8) !mcp_access.View {
        const servers = try alloc.alloc(mcp_access.ServerIdentity, server_names.len);
        var count: usize = 0;
        errdefer {
            for (servers[0..count]) |*s| s.deinit(alloc);
            alloc.free(servers);
        }
        for (server_names, 0..) |name, i| {
            servers[i] = .{ .name = try alloc.dupe(u8, name) };
            count += 1;
        }
        const owned_owner = try alloc.dupe(u8, owner);
        errdefer alloc.free(owned_owner);
        const owned_parent = try alloc.dupe(u8, parent);
        errdefer alloc.free(owned_parent);
        return .{
            .runtime_generation = gen,
            .owner_id = owned_owner,
            .parent_id = owned_parent,
            .servers = servers,
            .tools = try alloc.alloc(mcp_access.ToolIdentity, 0),
        };
    }

    fn init(self: *McpCallLiveAuthTest, alloc: Allocator) !void {
        self.* = .{};
        try self.base.init(alloc);
        errdefer self.base.deinit(alloc);

        var registry = try child_state.Registry.init(alloc, self.base.parent.parent.id());
        defer registry.deinit(alloc);
        var work = child_state.ActiveWork{
            .id = try alloc.dupe(u8, "work-1"),
            .message = try alloc.dupe(u8, "run"),
            .permission_mode = .yolo,
            .created_at_ms = 1,
        };
        defer work.deinit(alloc);
        try registry.appendOneOff(alloc, child_id, work);
        try self.base.parent.stateStore().save(alloc, registry);

        self.admitted_view = try makeView(alloc, 1, child_id, self.base.parent.parent.id(), &.{"admitted"});
        errdefer self.admitted_view.deinit(alloc);
        self.live_view = try makeView(alloc, 2, child_id, self.base.parent.parent.id(), &.{ "admitted", "extra" });
        errdefer self.live_view.deinit(alloc);

        self.base.admission.deinit(alloc);
        self.base.admission = try domain.captureAdmission(alloc, .{
            .parent_id = self.base.parent.parent.id(),
            .source_id = self.base.parent.parent.id(),
            .model = "parent-model",
            .effort = .auto,
            .permission_mode = .yolo,
            .mcp_view = self.admitted_view,
        });
        self.base.context.admission = self.base.admission;
        self.base.context.config.tool_context.api_key = "initial-key";
        self.base.context.config.tool_context.gateway_team = "team-a";
        self.base.context.config.tool_context.account_id = "acct-1";

        self.host_state = .{
            .mode = .yolo,
            .mcp_view = self.live_view,
            .credential_mutex = &self.base.context.credential_mutex,
        };
        self.resolver = .{
            .children = &self.base.parent.children,
            .root_id = self.base.parent.parent.id(),
            .host = .{
                .context = &self.host_state,
                .resolve_fn = Host.resolve,
                .parent_permission_mode_fn = Host.parentMode,
            },
        };
        self.base.turn.child_id = child_id;
        self.base.turn.live_authority = &self.resolver;
    }

    fn setAdmittedViewPresent(self: *McpCallLiveAuthTest, present: bool) void {
        if (present) {
            if (self.base.context.admission.mcp_view == null) {
                self.base.context.admission.mcp_view = self.saved_admitted_view;
                self.saved_admitted_view = null;
            }
        } else {
            if (self.base.context.admission.mcp_view) |view| {
                self.saved_admitted_view = view;
                self.base.context.admission.mcp_view = null;
            }
        }
    }

    fn deinit(self: *McpCallLiveAuthTest, alloc: Allocator) void {
        self.setAdmittedViewPresent(true);
        self.base.admission = self.base.context.admission;
        self.live_view.deinit(alloc);
        self.admitted_view.deinit(alloc);
        self.base.deinit(alloc);
    }

    fn build(self: *McpCallLiveAuthTest, arena: Allocator, cancel: ?*std.atomic.Value(bool)) anyerror!tool_runtime.Context {
        var ctx: tool_runtime.Context = undefined;
        try buildMcpCallContext(&self.base.context, arena, cancel, &ctx);
        return ctx;
    }

    fn makeDenyState(alloc: Allocator, canonical: []const u8) !session_permission_state.State {
        const key = try session_permission_state.RuleKey.init(.command, canonical);
        var applied = try session_permission_state.apply(alloc, .{}, .{ .set = .{
            .key = key,
            .display_identity = canonical,
            .decision = .deny,
            .expected_generation = null,
        } });
        return applied.takeApplied() orelse error.TestUnexpectedResult;
    }
};

test "openMcpCall resolves live authority, updates fields, drops null mcp_view, and fails closed" {
    const alloc = std.testing.allocator;
    var f: McpCallLiveAuthTest = undefined;
    try f.init(alloc);
    defer f.deinit(alloc);

    var live_state = try McpCallLiveAuthTest.makeDenyState(alloc, "rm -rf /tmp/test");
    defer live_state.deinit(alloc);
    var live_rules = [_]types.PermissionRule{.{
        .permission = @constCast("run_command"),
        .pattern = @constCast("echo denied"),
        .action = .deny,
    }};
    var live_grants = [_]types.PermissionGrant{.{
        .tool_name = @constCast("mcp_fixture_echo"),
        .target_path = @constCast("fixture"),
        .shell_epoch = 7,
    }};
    const live_integrations = [_][]const u8{"mcp_fixture_echo"};
    f.host_state.rules = .{ .rules = &live_rules };
    f.host_state.grants = &live_grants;
    f.host_state.permission_state = live_state;
    f.host_state.integrations = &live_integrations;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);

    // Mid-turn downgrade from .yolo to .ask applies live fields and keeps the admitted MCP view without holding credential_mutex.
    f.host_state.mode = .ask;
    const ask_ctx = try f.build(arena_state.allocator(), null);
    try std.testing.expect(!f.host_state.mutex_held_during_resolve);
    try std.testing.expectEqual(types.PermissionMode.ask, ask_ctx.permission_mode);
    try std.testing.expectEqual(@as(usize, 1), ask_ctx.permission_rules.rules.len);
    try std.testing.expectEqualStrings("echo denied", ask_ctx.permission_rules.rules[0].pattern);
    try std.testing.expectEqual(@as(usize, 1), ask_ctx.permission_grants.len);
    try std.testing.expectEqual(@as(usize, 1), ask_ctx.session_grants.len);
    try std.testing.expectEqualStrings("mcp_fixture_echo", ask_ctx.session_grants[0].tool_name);
    try std.testing.expectEqual(@as(usize, 1), ask_ctx.advertised_dynamic_tool_names.len);
    try std.testing.expectEqualStrings("mcp_fixture_echo", ask_ctx.advertised_dynamic_tool_names[0]);
    const override = ask_ctx.permission_state_override orelse return error.TestExpectedPermissionState;
    try std.testing.expect(override != &f.base.context.admission.permission_state);
    try std.testing.expectEqual(@as(usize, 1), override.rules.items.len);
    try std.testing.expectEqualStrings("rm -rf /tmp/test", override.rules.items[0].key.canonical);
    try std.testing.expect(ask_ctx.mcp_access == .scoped);
    try std.testing.expectEqual(@as(*const mcp_access.View, &f.base.context.admission.mcp_view.?), ask_ctx.mcp_access.scoped.captured);
    try std.testing.expect(ask_ctx.permission_prompter != null);
    try std.testing.expect(ask_ctx.mcp_call_agent == null);
    try std.testing.expect(ask_ctx.cancel_flag == null);
    try std.testing.expectEqualStrings("initial-key", ask_ctx.api_key);
    try std.testing.expectEqualStrings("team-a", ask_ctx.gateway_team.?);
    try std.testing.expectEqualStrings("acct-1", ask_ctx.account_id.?);

    // openMcpCall with null opening.cancel succeeds without crashing.
    _ = try openMcpCall(@ptrCast(&f.base.context), arena_state.allocator(), .{ .agent_id = 1, .cancel = null });

    // Downgrade to .auto also applies, and null snap.mcp_view disables mcp_access.
    _ = arena_state.reset(.retain_capacity);
    f.host_state.mode = .auto;
    f.host_state.mcp_view = null;
    const auto_ctx = try f.build(arena_state.allocator(), null);
    try std.testing.expectEqual(types.PermissionMode.auto, auto_ctx.permission_mode);
    try std.testing.expect(auto_ctx.mcp_access == .disabled);

    // When admission had no MCP view, a non-null live view does not widen access.
    _ = arena_state.reset(.retain_capacity);
    f.setAdmittedViewPresent(false);
    f.host_state.mcp_view = f.live_view;
    const no_admitted_ctx = try f.build(arena_state.allocator(), null);
    try std.testing.expect(no_admitted_ctx.mcp_access == .disabled);
    f.setAdmittedViewPresent(true);

    // Null live_authority fails closed with error.HostAuthorityUnavailable.
    f.base.turn.live_authority = null;
    try std.testing.expectError(error.HostAuthorityUnavailable, f.build(arena_state.allocator(), null));
    try std.testing.expectError(error.HostAuthorityUnavailable, openMcpCall(@ptrCast(&f.base.context), arena_state.allocator(), .{ .agent_id = 1 }));
    f.base.turn.live_authority = &f.resolver;

    // Missing or null child_id maps error.ChildNotAttached to error.AgentEnded.
    f.base.turn.child_id = null;
    try std.testing.expectError(error.AgentEnded, f.build(arena_state.allocator(), null));
    f.base.turn.child_id = "missing-child";
    try std.testing.expectError(error.AgentEnded, openMcpCall(@ptrCast(&f.base.context), arena_state.allocator(), .{ .agent_id = 1 }));
    f.base.turn.child_id = McpCallLiveAuthTest.child_id;

    // Pre-resolve ended, context.cancel, and opening.cancel return error.AgentEnded without resolving.
    var open_cancel = std.atomic.Value(bool).init(false);
    const calls_before = f.host_state.resolve_calls;
    f.base.context.mcp_call.ended.store(true, .seq_cst);
    try std.testing.expectError(error.AgentEnded, openMcpCall(@ptrCast(&f.base.context), arena_state.allocator(), .{ .agent_id = 1, .cancel = &open_cancel }));
    f.base.context.mcp_call.ended.store(false, .seq_cst);
    f.base.cancel.store(true, .seq_cst);
    try std.testing.expectError(error.AgentEnded, openMcpCall(@ptrCast(&f.base.context), arena_state.allocator(), .{ .agent_id = 1, .cancel = &open_cancel }));
    f.base.cancel.store(false, .seq_cst);
    open_cancel.store(true, .release);
    try std.testing.expectError(error.AgentEnded, openMcpCall(@ptrCast(&f.base.context), arena_state.allocator(), .{ .agent_id = 1, .cancel = &open_cancel }));
    open_cancel.store(false, .release);
    try std.testing.expectEqual(calls_before, f.host_state.resolve_calls);

    // Mid-resolve ended, context.cancel, and opening.cancel also return error.AgentEnded.
    f.host_state.flip_ended = &f.base.context.mcp_call.ended;
    try std.testing.expectError(error.AgentEnded, f.build(arena_state.allocator(), &open_cancel));
    f.host_state.flip_ended = null;
    f.base.context.mcp_call.ended.store(false, .seq_cst);

    f.host_state.flip_ctx_cancel = &f.base.cancel;
    try std.testing.expectError(error.AgentEnded, f.build(arena_state.allocator(), &open_cancel));
    f.host_state.flip_ctx_cancel = null;
    f.base.cancel.store(false, .seq_cst);

    f.host_state.flip_open_cancel = &open_cancel;
    try std.testing.expectError(error.AgentEnded, f.build(arena_state.allocator(), &open_cancel));
    f.host_state.flip_open_cancel = null;
    open_cancel.store(false, .release);
    try std.testing.expectEqual(calls_before + 3, f.host_state.resolve_calls);

    // Host resolver errors propagate directly.
    f.host_state.fail_unavailable = true;
    try std.testing.expectError(error.HostAuthorityUnavailable, f.build(arena_state.allocator(), null));
}

test "openMcpCall live authority randomized transitions fuzz" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0x2026_1229;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const modes = [_]types.PermissionMode{ .yolo, .auto, .ask };

    var f: McpCallLiveAuthTest = undefined;
    try f.init(alloc);
    defer f.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);

    for (0..256) |trial| {
        _ = arena_state.reset(.retain_capacity);
        const mode = modes[rand.uintLessThan(usize, modes.len)];
        const live_has_view = rand.boolean();
        const admitted_has_view = rand.boolean();
        const resolver_kind = rand.uintLessThan(u8, 6);
        const stop_kind = rand.uintLessThan(u8, 7);
        const use_null_cancel = stop_kind != 3 and stop_kind != 6 and rand.boolean();

        var open_cancel = std.atomic.Value(bool).init(stop_kind == 3);
        const cancel_ptr: ?*std.atomic.Value(bool) = if (use_null_cancel) null else &open_cancel;
        f.base.context.mcp_call.ended.store(stop_kind == 1, .seq_cst);
        f.base.cancel.store(stop_kind == 2, .seq_cst);
        f.host_state.mode = mode;
        f.host_state.mcp_view = if (live_has_view) f.live_view else null;
        f.host_state.fail_unavailable = resolver_kind == 4;
        f.host_state.mutex_held_during_resolve = false;
        f.host_state.flip_ended = if (stop_kind == 4) &f.base.context.mcp_call.ended else null;
        f.host_state.flip_ctx_cancel = if (stop_kind == 5) &f.base.cancel else null;
        f.host_state.flip_open_cancel = if (stop_kind == 6) &open_cancel else null;
        f.setAdmittedViewPresent(admitted_has_view);
        f.base.turn.live_authority = if (resolver_kind == 1) null else &f.resolver;
        f.base.turn.child_id = switch (resolver_kind) {
            2 => null,
            3 => "missing-child",
            else => McpCallLiveAuthTest.child_id,
        };

        const stopped_before = stop_kind == 1 or stop_kind == 2 or stop_kind == 3;
        const stopped_mid = stop_kind == 4 or stop_kind == 5 or stop_kind == 6;
        const calls_before = f.host_state.resolve_calls;
        const result = f.build(arena_state.allocator(), cancel_ptr);
        try std.testing.expect(!f.host_state.mutex_held_during_resolve);

        if (stopped_before) {
            try std.testing.expectError(error.AgentEnded, result);
            try std.testing.expectEqual(calls_before, f.host_state.resolve_calls);
        } else if (resolver_kind == 1) {
            try std.testing.expectError(error.HostAuthorityUnavailable, result);
        } else if (resolver_kind == 2 or resolver_kind == 3) {
            try std.testing.expectError(error.AgentEnded, result);
        } else if (resolver_kind == 4) {
            try std.testing.expectError(error.HostAuthorityUnavailable, result);
        } else if (stopped_mid) {
            try std.testing.expectError(error.AgentEnded, result);
        } else {
            const ctx = try result;
            if (ctx.permission_mode != mode or (mode != .yolo and ctx.permission_mode == .yolo)) {
                std.debug.print("seed=0x{x} trial={d} want_mode={t} got_mode={t}\n", .{ seed, trial, mode, ctx.permission_mode });
                return error.TestUnexpectedResult;
            }
            if (live_has_view and admitted_has_view) {
                try std.testing.expect(ctx.mcp_access == .scoped);
                try std.testing.expectEqual(@as(*const mcp_access.View, &f.base.context.admission.mcp_view.?), ctx.mcp_access.scoped.captured);
            } else {
                try std.testing.expect(ctx.mcp_access == .disabled);
            }
        }
    }
}
