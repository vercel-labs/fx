const std = @import("std");
const image_snapshots = @import("../../builtins/image_snapshots.zig");
const skill_contract = @import("../../libfx/skills/skills.zig").skill_contract;
const skill_invocation = @import("../../libfx/skills/skills.zig").skill_invocation;
const agent_runtime = @import("../../libfx/agent/agent.zig").agent_runtime;
const runtime_lifecycle = @import("../../libfx/agent/agent.zig").runtime_lifecycle;
const worker_runtime = @import("../../libfx/agent/agent.zig").worker_runtime;
const auth_runtime = @import("../../core/auth/auth_runtime.zig");
const credentials = @import("../../core/auth/credentials.zig");
const secret = @import("../../core/auth/secret.zig");
const model_provider = @import("../../libfx/model/model.zig").model_provider;
const model_capabilities = @import("../../libfx/model/model.zig").model_capabilities;
const provider_set = @import("../../core/gateway/provider_set.zig");
const auto_classifier = @import("../permissions/auto_classifier.zig");
const permission_targets = @import("../permissions/permission_targets.zig");
const command_admission = @import("../../libfx/permissions/permissions.zig").command_admission;
const command_output_content = @import("../../libfx/tools/tools.zig").command_output_content;
const file_mutation = @import("../tools/file_mutation.zig");
const tool_admission = @import("../tools/tool_admission.zig");
const tool_presentation = @import("../../libfx/tools/tools.zig").tool_presentation;
const tool_result_errors = @import("../../libfx/tools/tools.zig").tool_result_errors;
const model_tool_schema = @import("../../libfx/tools/tools.zig").model_tool_schema;
const tool_runtime = @import("../tools/tool_runtime.zig");
const toolbox = @import("../../libfx/tools/tools.zig").toolbox;
const tool_mcp_runtime = @import("../../libfx/tools/tools.zig").tool_mcp_runtime;
const mcp_access = @import("../../libfx/mcp/mcp.zig").access_policy;
const context_contract = @import("../../libfx/lib.zig").workspace.context_contract;
const hooks = @import("../../libfx/hooks/hooks.zig");
const execution_memory = @import("../../libfx/agent/agent.zig").execution_memory;
const gateway_error_format = @import("shared").gateway_error_format;
const debug_trace = @import("shared").debug_trace;
const mem_utils = @import("shared").mem_utils;
const types = @import("shared").types;
const route_recovery_status = @import("../../libfx/lib.zig").route_recovery_status;
const io_mod = @import("shared").io;
const domain = @import("../../libfx/subagent/subagent.zig").domain;
const execution = @import("../../libfx/subagent/subagent.zig").execution;
const managed_execution = @import("../../core/execution/managed_execution.zig");
const profiles = @import("../profiles/profile_loader.zig");
const authority_mod = @import("../../libfx/subagent/subagent.zig").authority;
const tool_dispatch = @import("../../libfx/tools/tools.zig").tool_dispatch;
const tool_host = @import("tool_host.zig");
const child_state = @import("../../libfx/subagent/subagent.zig").child_state;
const turn_capture = @import("../../core/workspace/turn_capture.zig");
const ChildCapture = @import("child_capture.zig").ChildCapture;
const session_adapter = @import("../../libfx/session/session.zig").session_adapter;
const libfx = @import("../../libfx/lib.zig");

const Allocator = std.mem.Allocator;

// A parent disable caps resumed children too; durable child opt-ins cannot bypass it.
fn childUltrafastMode(parent_requested: bool, child_preference: bool) bool {
    return parent_requested and child_preference;
}

test "Ultrafast parent disable caps durable child opt-ins" {
    try std.testing.expect(childUltrafastMode(true, true));
    try std.testing.expect(!childUltrafastMode(false, true));
    try std.testing.expect(!childUltrafastMode(true, false));
    try std.testing.expect(!childUltrafastMode(false, false));
}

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
    /// Whether only hooks a person trusted may run here. Always true in production; the default is the safe value.
    hooks_trust_required: bool = true,
    /// The root session's permission mode as its host reads it now, which the child's hooks and its
    /// action check follow. Null when the host has none, so the child uses only what its authority gives.
    root_permission_mode: ?RootPermissionMode = null,
};

/// Reads the root session's live permission mode: `snapshot(context)`, once per action.
pub const RootPermissionMode = struct {
    context: *anyopaque,
    snapshot: *const fn (*anyopaque) types.PermissionMode,
};

const Context = struct {
    config: Config,
    turn: *execution.TurnContext,
    admission: domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
    subagent_id: u64,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    turn_outcome: ?types.TurnPresentationOutcome = null,
    refreshed_credential: ?credentials.Credential = null,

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
        // the calls its commands make.
        result.nested_tool_lifecycle = null;
        result.web_search_progress_ctx = null;
        result.on_web_search_progress = null;
        result.web_fetch_progress_ctx = null;
        result.on_web_fetch_progress = null;
        result.model_capability_resolver = childModelCapabilityResolver(
            result.model_capability_resolver,
        );
        result.lifecycle_view = self.config.lifecycle_view;
        result.lifecycle_scope = .{
            .kind = .subagent,
            .workspace_root = result.workspace_root,
            .session_id = self.turn.child_id,
            .subagent_id = self.subagent_id,
        };
        return result;
    }
};

pub fn run(
    config: Config,
    turn: *execution.TurnContext,
    message: domain.QueuedMessage,
    admission: domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    var arena_state = std.heap.ArenaAllocator.init(turn.alloc);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    var routed_credential: ?credentials.Credential = null;
    defer if (routed_credential) |*credential| credential.deinit(turn.alloc);
    var routed_config = config;
    const provider = config.provider_set.select(admission.provider);
    routed_config.tool_context.agent_stream_provider = provider.agent_stream_or_unavailable();
    routed_config.tool_context.permission_reviewer_provider = provider.permission_reviewer;
    routed_config.tool_context.auto_classifier = auto_classifier.Classifier.disabled();
    if (admission.provider == .configured or !model_provider.authorizesCredential(
        admission.provider,
        config.tool_context.credential_source,
    )) {
        routed_credential = auth_runtime.prepareCredential(
            turn.alloc,
            config.tool_context.oauth_transport,
            config.tool_context.secret_store,
            admission.provider,
            config.tool_context.credential_source,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            turn.setFailureDiagnostic("model_credential_resolution_failed", @errorName(err));
            return error.ProviderFailed;
        };
        const credential = if (routed_credential) |*value| value else {
            turn.setFailureDiagnostic("model_credential_missing", admission.model);
            return error.ProviderFailed;
        };
        routed_config.tool_context.api_key = credential.token;
        routed_config.tool_context.gateway_team = credential.gatewayTeam();
        routed_config.tool_context.credential_source = credential.source;
        routed_config.tool_context.account_id = credential.accountId();
    }
    const ultrafast_mode = childUltrafastMode(config.tool_context.ultrafast_mode, admission.ultrafast_mode);
    routed_config.tool_context.model = admission.model;
    routed_config.tool_context.provider = admission.provider;
    routed_config.tool_context.ultrafast_mode = ultrafast_mode;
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
    var context = Context{
        .config = routed_config,
        .turn = turn,
        .admission = admission,
        .cancel = cancel,
        .subagent_id = trace_context.subagent_id,
    };
    defer if (context.refreshed_credential) |*credential| credential.deinit(turn.alloc);
    try ChildCapture.attach(turn, config.workspace_capture, cancel);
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
        .prompt = try arena.dupe(u8, message.content),
        .images = &.{},
        .model = try arena.dupe(u8, admission.model),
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
        .unversioned_history_count = turn.sessionRuntime().unversionedHistoryEnd(),
        .root_user_intent_context = if (message.root_user_intent_context.len > 0)
            try arena.dupe(u8, message.root_user_intent_context)
        else
            &.{},
        .grants = try types.dupePermissionGrantSlice(arena, admission.grants),
        .agent_settings = .{
            .max_tool_result_bytes = config.tool_context.max_tool_result_bytes,
            .auto_compact_percent = config.tool_context.auto_compact_percent,
            .first_call_tool_choice = config.tool_context.first_call_tool_choice,
            .fast_mode = config.tool_context.fast_mode,
            .ultrafast_mode = ultrafast_mode,
            .effort = admission.effort,
            .provider_order = if (admission.provider == .gateway) config.tool_context.provider_order else &.{},
            .provider_strict = admission.provider == .gateway and config.tool_context.provider_strict,
        },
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
    // This engine never gives a child subagents of its own, so main
    // started every child it runs.
    const child_system_prompt = try childSystemPrompt(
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
    const deps = runtimeDeps(&context);
    // After the turn's end, which stops these commands when the parent
    // stopped the turn, and before its work's end reaches the host.
    defer keepSteeredTurn(config, turn.child_id, trace_context.turn_id);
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
            .trust_required = config.hooks_trust_required,
        },
        .{
            .system_prompt = child_system_prompt,
            .model_prompt_overlay = config.model_prompt_overlay,
            .skill_catalog = config.skill_catalog,
            .toolbox_behind = child_behind,
            .toolbox_mcp_servers = try viewServerNames(
                arena_for_toolbox,
                if (admission.mcp_view) |*view| view else null,
            ),
            .gateway_retry_count = config.tool_context.gateway_retry_count,
            .gateway_chat_url = config.tool_context.gateway_chat_url,
            .advertised_tool_names = child_tool_names,
            .advertised_functions = child_functions,
            .provider_capabilities = config.provider_set.select(admission.provider).capabilities,
            .custom_tool_guidance = config.custom_tool_guidance,
            .agent_step_limit = config.tool_context.agent_step_limit,
            .max_tool_result_bytes = config.tool_context.max_tool_result_bytes,
            .auto_compact_percent = config.tool_context.auto_compact_percent,
            .cancel_flag = cancel,
            .fast_mode = config.tool_context.fast_mode,
            .ultrafast_mode = ultrafast_mode,
            .effort = admission.effort,
            .provider_order = if (admission.provider == .gateway) config.tool_context.provider_order else &.{},
            .provider_strict = admission.provider == .gateway and config.tool_context.provider_strict,
            .first_call_tool_choice = config.tool_context.first_call_tool_choice,
            .workspace_root = config.tool_context.workspace_root,
            .access_scope = config.tool_context.access_scope,
            .origin = .subagent,
            .root_user_intent_context = prompt.root_user_intent_context,
            .root_user_messages = message.root_user_messages,
            .root_user_evidence_complete = message.root_user_evidence_complete,
            .session_child_capability = turn.childCapability() catch null,
            .subagent_id = trace_context.subagent_id,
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
        debug_trace.eventf("subagent", "child_execution_failed", trace_context, "child_id={s} err={s}", .{ turn.child_id orelse "unknown", @errorName(err) });
        return mapped;
    };
    return finalRunOutcome(context.turn_outcome);
}

/// Leaves child `child_id`'s turn `turn_id` with its host when that turn
/// ended with a command that steering moved to the background still running,
/// so the child's close stops it, as the terminal app's close does
/// (`tool_host.Runtime.keepSteeredTurn`).
fn keepSteeredTurn(config: Config, child_id: ?[]const u8, turn_id: u64) void {
    const id = child_id orelse return;
    const registry = config.tool_context.managed_executions orelse return;
    config.host.keepSteeredTurn(id, turn_id, .{ .context = registry, .marked_fn = steeringMarked }) catch |err| {
        debug_trace.logf("subagent", "steered turn not kept child_id={s} turn_id={d} err={s} dropped=close_command_stop", .{ id, turn_id, @errorName(err) });
    };
}

fn steeringMarked(raw: *anyopaque, turn_id: u64) bool {
    const registry: *managed_execution.Runtime = @ptrCast(@alignCast(raw));
    return registry.hasSteeringDetached(turn_id);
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

/// A child's system prompt: `base`, or its profile's prompt in its place or
/// added to it, then what it is and who started it, whatever its profile,
/// then the run's `<subagent_instructions>` overlay.
pub fn childSystemPrompt(
    alloc: Allocator,
    profile: ?*const profiles.Profile,
    base: []const u8,
    role: Role,
    overlay: []const u8,
) Allocator.Error![]const u8 {
    const base_prompt = if (profile) |value| try profiles.systemPrompt(alloc, value, base) else base;
    const with_role = try alloc.print(
        "{s}\n\n<subagent_role>\nYou are the subagent \"{s}\", started by \"{s}\". When work it gives you " ++
            "ends, your output reaches it on its own as your report. To message it sooner, for example when the " ++
            "user asks you to tell {s} something, call the subagent tool with action \"message\" and agent " ++
            "\"parent\", if you have that tool. Your questions go to {s}, never the user: ask_user_question sends " ++
            "them to it, and its answer comes back as a message.\n</subagent_role>",
        .{ base_prompt, role.name, role.parent, role.parent, role.parent },
    );
    if (overlay.len == 0) return with_role;
    return alloc.print(
        "{s}\n\n<subagent_instructions>\n{s}\n</subagent_instructions>",
        .{ with_role, overlay },
    );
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

fn snapshotRootPermissionMode(raw: *anyopaque) types.PermissionMode {
    const context: *Context = @ptrCast(@alignCast(raw));
    const root = context.config.root_permission_mode.?;
    return root.snapshot(root.context);
}

fn runtimeDeps(context: *Context) agent_runtime.AgentRuntimeDeps {
    return libfx.socket.build(childSocketCore(context), childSocketConfig(context), childSocketOptions(context));
}

fn childSocketCore(context: *Context) libfx.socket.Core {
    const captures_workspace = ChildCapture.capturesWorkspace(context.turn);
    return .{
        .ctx = context,
        .finalize_turn = finalizeTurn,
        .take_steering_boundary = takeChildSteeringBoundary,
        .append_runtime_context = appendRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call = validateToolCall,
        .validate_tool_call_texts = validateToolCallTexts,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .resolve_unselected_mcp_tool = resolveUnselectedMcpTool,
        .check_tool_availability = checkToolAvailability,
        .request_tool_permission = requestToolPermission,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermission,
        .permission_target_for_call = permissionTargetForCall,
        .resolve_call_targets = permission_targets.resolveCallTargets,
        .describe_target_failure = tool_admission.describeTargetFailure,
        .load_profile = profiles.loadForSocket,
        .snapshots = image_snapshots.host,
        .prepare_file_mutation = tool_admission.prepareFileMutation,
        .execute_tool_call = executeToolCall,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .propagate_history_turn = propagateHistoryTurn,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .emit_event = emitLiveEvent,
        .refresh_gateway_credential = refreshGatewayCredential,
        .format_tool_execution_error = formatToolExecutionError,
        .propagate_grant = discardGrant,
        .start_workspace_capture = if (captures_workspace) startWorkspaceCapture else null,
        .reach_workspace = if (captures_workspace) reachWorkspace else null,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
    };
}

fn childSocketConfig(context: *Context) libfx.socket.SocketConfig {
    return .{
        .agent_stream_provider = context.config.tool_context.agent_stream_provider,
        .tool_registry = context.config.tool_context.tool_registry,
        .context_registry = context.config.context_registry,
        .context_enabled = context.config.context_enabled,
        .observer = context.config.tool_context.observer,
    };
}

fn childSocketOptions(context: *Context) libfx.socket.HostOptions {
    const parent_resolver = context.config.tool_context.model_capability_resolver;
    return .{
        .store = .{ .child_log = recordUsage },
        .catalog_failure = if (parent_resolver != null and parent_resolver.?.catalog_failure_fn != null) childModelCatalogFailure else null,
        .live_root_mode = if (context.config.root_permission_mode != null) snapshotRootPermissionMode else null,
        .route_recovery_status = saveRouteRecoveryStatus,
        .child = .{
            .live_tool_authority = context.turn.liveToolAuthorityProvider(),
            .tool_activity_recorder = context.turn.toolActivityRecorder(),
        },
        // A parent's stop ends the commands that its message moved to the
        // background, as the terminal app's stop does.
        .steering = .{
            .turn_ends_by_explicit_cancel = turnEndsByExplicitCancel,
            .stop_steering_detached_commands = stopSteeringDetachedCommands,
        },
        .terminals = releaseAgentTerminalLease,
        .presentation = .{
            // A child has no terminal: its text reaches its parent and its log
            // as written, as a turn of fx acp does.
            .render_assistant_text = false,
            .resolve_tool_action_display_target = resolveToolActionDisplayTarget,
            .resolve_command_placement = resolveCommandPlacement,
            .describe_tool_action = describeToolAction,
            .describe_tool_action_completed = describeToolAction,
            .describe_tool_action_denied = describeToolActionDenied,
            .report_usage = reportUsage,
        },
    };
}

/// The parent's catalog failure, read through the capability resolver the
/// child shares with it, so the child's image route names the same cause.
fn childModelCatalogFailure(raw: *anyopaque) ?model_capabilities.CatalogFailureCategory {
    const context: *Context = @ptrCast(@alignCast(raw));
    const resolver = context.config.tool_context.model_capability_resolver orelse return null;
    const failure = resolver.catalog_failure_fn orelse return null;
    return failure(resolver.ctx);
}

fn startWorkspaceCapture(raw: *anyopaque, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
    const context: *Context = @ptrCast(@alignCast(raw));
    ChildCapture.startWorkspaceCapture(context.turn, fresh, step);
}

fn reachWorkspace(raw: *anyopaque, dir: []const u8, tool_name: []const u8) void {
    const context: *Context = @ptrCast(@alignCast(raw));
    ChildCapture.reachWorkspace(context.turn, dir, tool_name);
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
    const catalog = @import("../../core/gateway/model_catalog.zig");
    const authority = @import("../../libfx/subagent/subagent.zig").authority;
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
    };
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const root = parent.home;
    const host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Fixture.resolve }, .{}, profiles.loadForSocket);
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
                .max_read_file_bytes = 65536,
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
                .context_registry = registry,
                .output_chunk_ctx = &fixture,
                .on_output_chunk = Fixture.output,
                .cancel_flag = &parent_cancel,
            },
            .provider_set = .{ .gateway = .{ .model_catalog = .{ .context = &fixture, .fetch_fn = Fixture.fetch } }, .codex = .{}, .grok = .{}, .google = .{} },
            .system_prompt = "",
            .context_registry = registry,
            .context_enabled = false,
        },
        .turn = &turn,
        .admission = admission,
        .cancel = &cancel,
        .subagent_id = 1,
    };
    const deps = runtimeDeps(&context);
    // A child's tool context never starts remote setup (spec U2).
    try std.testing.expect(!context.toolContext().remote_setup_allowed);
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
}

/// A subagent's socket as `runtimeDeps` built it by hand before the shared
/// builder, with the fixes since: the parent's catalog failure (X96),
/// assistant text left unrendered (X97), and the stop of commands that
/// steering moved to the background (X98).
fn handBuiltChildSocket(context: *Context) agent_runtime.AgentRuntimeDeps {
    return .{
        .ctx = context,
        .render_assistant_text = false,
        .observer = context.config.tool_context.observer,
        .agent_stream_provider = context.config.tool_context.agent_stream_provider,
        .tool_registry = context.config.tool_context.tool_registry,
        .context_registry = context.config.context_registry,
        .context_enabled = context.config.context_enabled,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
        .finalize_turn = finalizeTurn,
        .take_steering_boundary = takeChildSteeringBoundary,
        .release_agent_terminal_lease = releaseAgentTerminalLease,
        .turn_ends_by_explicit_cancel = turnEndsByExplicitCancel,
        .stop_steering_detached_commands = stopSteeringDetachedCommands,
        .live_tool_authority = context.turn.liveToolAuthorityProvider(),
        .tool_activity_recorder = context.turn.toolActivityRecorder(),
        .snapshot_root_permission_mode = if (context.config.root_permission_mode != null) snapshotRootPermissionMode else null,
        .append_runtime_context = appendRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call = validateToolCall,
        .validate_tool_call_texts = validateToolCallTexts,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .check_tool_availability = checkToolAvailability,
        .resolve_unselected_mcp_tool = resolveUnselectedMcpTool,
        .request_tool_permission = requestToolPermission,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermission,
        .resolve_tool_action_display_target = resolveToolActionDisplayTarget,
        .resolve_command_placement = resolveCommandPlacement,
        .describe_tool_action = describeToolAction,
        .describe_tool_action_completed = describeToolAction,
        .describe_tool_action_denied = describeToolActionDenied,
        .permission_target_for_call = permissionTargetForCall,
        .resolve_call_targets = permission_targets.resolveCallTargets,
        .describe_target_failure = tool_admission.describeTargetFailure,
        .load_profile = profiles.loadForSocket,
        .snapshots = image_snapshots.host,
        .prepare_file_mutation = tool_admission.prepareFileMutation,
        .execute_tool_call = executeToolCall,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .propagate_history_turn = propagateHistoryTurn,
        .start_workspace_capture = if (ChildCapture.capturesWorkspace(context.turn)) startWorkspaceCapture else null,
        .reach_workspace = if (ChildCapture.capturesWorkspace(context.turn)) reachWorkspace else null,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .propagate_grant = discardGrant,
        .emit_event = emitLiveEvent,
        .save_route_recovery_status = saveRouteRecoveryStatus,
        .refresh_gateway_credential = refreshGatewayCredential,
        .format_tool_execution_error = formatToolExecutionError,
        .report_usage = reportUsage,
        .record_usage = recordUsage,
        .model_catalog_failure = if (context.config.tool_context.model_capability_resolver) |resolver|
            if (resolver.catalog_failure_fn != null) childModelCatalogFailure else null
        else
            null,
    };
}

/// Fails when a subagent's socket, or the shared builder's from its parts,
/// differs from the hand-built one.
fn expectChildSocketIsBuilders(context: *Context) !void {
    try libfx.socket.expectSameSocket(handBuiltChildSocket(context), runtimeDeps(context));
    // fx's own binary hands the engine every snapshot function (R-L18g-6).
    try std.testing.expect(runtimeDeps(context).snapshots.filled());
    try libfx.socket.expectSameSocket(
        handBuiltChildSocket(context),
        libfx.socket.build(childSocketCore(context), childSocketConfig(context), childSocketOptions(context)),
    );
}

/// A child turn's context over a test parent's child session, for tests of
/// the child's socket. Init it in place: the context points into it.
const TestChildTurn = struct {
    parent: child_state.TestParent,
    host: *tool_host.Runtime,
    child: *session_adapter.Session,
    turn: execution.TurnContext,
    admission: domain.AdmissionSnapshot,
    output_context: u8 = 0,
    cancel: std.atomic.Value(bool) = .init(false),
    parent_cancel: std.atomic.Value(bool) = .init(false),
    context: Context,

    const Fixture = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            return authority_mod.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
        }
        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}
    };

    fn init(self: *TestChildTurn, alloc: Allocator) !void {
        self.* = undefined;
        self.output_context = 0;
        self.cancel = .init(false);
        self.parent_cancel = .init(false);
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.host = try tool_host.Runtime.create(alloc, &self.parent.children, .{ .resolve_fn = Fixture.resolve }, .{}, profiles.loadForSocket);
        errdefer self.host.deinit();
        self.child = try self.parent.openChild("socket-child", &.{});
        errdefer self.child.close();
        self.turn = try execution.TurnContext.init(alloc, self.child, 0);
        errdefer self.turn.deinit();
        self.admission = try domain.captureAdmission(alloc, .{ .parent_id = self.parent.parent.id(), .source_id = self.parent.parent.id(), .model = "parent-model", .effort = .auto });
        const registry = context_contract.Registry{ .default_provider = context_contract.empty_provider };
        self.context = .{
            .config = .{
                .host = self.host,
                .tool_context = .{
                    .workspace_root = self.parent.home,
                    .ignored_list_entries = &.{},
                    .max_list_entries = 100,
                    .max_read_file_bytes = 65536,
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
                    .worker = self.turn.workerRuntime(),
                    .session = self.turn.sessionRuntime(),
                    .context_registry = registry,
                    .output_chunk_ctx = &self.output_context,
                    .on_output_chunk = Fixture.output,
                    .cancel_flag = &self.parent_cancel,
                },
                .provider_set = .{ .gateway = .{}, .codex = .{}, .grok = .{}, .google = .{} },
                .system_prompt = "",
                .context_registry = registry,
                .context_enabled = true,
            },
            .turn = &self.turn,
            .admission = self.admission,
            .cancel = &self.cancel,
            .subagent_id = 1,
        };
    }

    fn deinit(self: *TestChildTurn, alloc: Allocator) void {
        self.admission.deinit(alloc);
        self.turn.deinit();
        self.child.close();
        self.host.deinit();
        self.parent.deinit();
    }
};

test "a subagent's socket is the shared builder's, field for field, for a turn that captures its workspace and one that does not" {
    const alloc = std.testing.allocator;
    var fixture: TestChildTurn = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    const root = fixture.parent.home;
    const turn = &fixture.turn;
    const context = &fixture.context;

    // A turn that does not capture the workspace.
    try std.testing.expect(!ChildCapture.capturesWorkspace(turn));
    try expectChildSocketIsBuilders(context);
    const without_capture = runtimeDeps(context);
    // A child's turn reports its tool calls to its parent and saves only its
    // usage in its own log: its turns reach the parent.
    try std.testing.expect(without_capture.live_tool_authority != null);
    try std.testing.expect(without_capture.tool_activity_recorder != null);
    try std.testing.expect(without_capture.record_usage != null);
    try std.testing.expect(without_capture.append_turn_piece == null);
    try std.testing.expect(!without_capture.session_log_turns);
    // A child renders no terminal text: nobody reads it.
    try std.testing.expect(!without_capture.render_assistant_text);
    // The comparison sees the child's parts.
    var other = without_capture;
    other.tool_activity_recorder = null;
    try std.testing.expectError(error.SocketsDiffer, libfx.socket.expectSameSocket(without_capture, other));
    other = without_capture;
    other.record_usage = null;
    try std.testing.expectError(error.SocketsDiffer, libfx.socket.expectSameSocket(without_capture, other));

    // A turn that captures the workspace.
    if (comptime turn_capture.supported) {
        try ChildCapture.attach(turn, .{ .home = root, .path = root }, null);
        // A null target never allocates, so it cannot fail.
        defer ChildCapture.attach(turn, null, null) catch unreachable;
        try std.testing.expect(ChildCapture.capturesWorkspace(turn));
        try expectChildSocketIsBuilders(context);
        try std.testing.expectError(error.SocketsDiffer, libfx.socket.expectSameSocket(without_capture, runtimeDeps(context)));
    }
}

test "a subagent's image route reads the catalog failure its parent's capability resolver reads" {
    const alloc = std.testing.allocator;
    var fixture: TestChildTurn = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    const ParentResolver = struct {
        fn resolve(_: *anyopaque, _: Allocator, _: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
            return .{};
        }
        fn catalogDown(_: *anyopaque) ?model_capabilities.CatalogFailureCategory {
            return .transport;
        }
    };
    var parent_context: u8 = 0;
    // The parent's catalog cannot connect, and its resolver says so.
    fixture.context.config.tool_context.model_capability_resolver = .{
        .ctx = &parent_context,
        .resolve_fn = ParentResolver.resolve,
        .catalog_failure_fn = ParentResolver.catalogDown,
    };
    const deps = runtimeDeps(&fixture.context);
    // The image route reads this before it decides, and again for the cause
    // of an image it cannot send (`orchestrator.zig` streamTurn), as it does
    // for the root.
    const failure = deps.model_catalog_failure orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?model_capabilities.CatalogFailureCategory, .transport), failure(deps.ctx));

    // A parent whose resolver cannot tell leaves the child unable to tell, so
    // its capability drops stay quiet (`deps.zig` model_catalog_failure).
    fixture.context.config.tool_context.model_capability_resolver.?.catalog_failure_fn = null;
    try std.testing.expect(runtimeDeps(&fixture.context).model_catalog_failure == null);
    fixture.context.config.tool_context.model_capability_resolver = null;
    try std.testing.expect(runtimeDeps(&fixture.context).model_catalog_failure == null);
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

fn releaseAgentTerminalLease(raw: *anyopaque, session_id: []const u8) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.release_agent_terminal_lease(context.toolContext(), session_id);
}

fn turnEndsByExplicitCancel(raw: *anyopaque, turn_id: u64) bool {
    const context: *Context = @ptrCast(@alignCast(raw));
    return context.turn.workerRuntime().turnEndsByExplicitCancel(turn_id);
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
    if (mode == .if_needed and auth_runtime.requestPathCredentialVerifiedRecently(source)) {
        debug_trace.logf("auth", "credential refresh skipped source={t} reason=verified_recently", .{source});
        return null;
    }
    var refreshed = (try auth_runtime.refreshCredentialForAccount(
        context.config.tool_context.oauth_transport,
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
        return error.CredentialAuthorityChanged;
    }

    const worker_token = try alloc.dupe(u8, refreshed.token);
    errdefer secret.zeroAndFree(alloc, worker_token);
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

fn finalizeTurn(
    raw: *anyopaque,
    turn_id: u64,
    outcome: types.TurnPresentationOutcome,
    disposition: ?types.ProviderCompletionDisposition,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn_outcome = outcome;
    // The parent hears why, such as a reply cut off at the output limit, in
    // place of `agent_turn_failed`; a failure set earlier stays first.
    if (context.turn.failureDiagnostic() == null) {
        if (types.turnFailureFor(.{ .turn_id = turn_id, .outcome = outcome, .disposition = disposition })) |failure| {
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
        .permission_mode = context.admission.permission_mode,
        .model = model,
    }, arena, messages);
}

fn appendStaticContext(raw: *anyopaque, arena: Allocator, messages: *std.ArrayList(types.ChatMessage)) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.config.context_registry.appendDefaultStatic(.{
        .project_context = context.config.project_context,
    }, arena, messages);
    // The toolbox menu lists the child's MCP servers (its config's
    // toolbox_mcp_servers), so there is no MCP block here.
}

/// The names of the MCP servers in the child's captured view, for its
/// toolbox menu. `alloc` owns the slice and each name.
fn viewServerNames(alloc: Allocator, maybe_view: ?*const mcp_access.View) ![]const []const u8 {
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

fn validateToolCall(raw: *anyopaque, arena: Allocator, call: types.ToolCall) !agent_runtime.ToolCallValidationResult {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.validateToolCall(context.toolContext(), arena, call);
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
        .call = call,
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

fn describeToolActionDenied(raw: *anyopaque, arena: Allocator, call: types.ToolCall, file_path: ?[]const u8, label: []const u8, dynamic_names: []const []const u8) ![]const u8 {
    const action = try describeToolAction(raw, arena, call, file_path, dynamic_names);
    return arena.print("{s}: {s}", .{ label, action });
}

fn permissionTargetForCall(raw: *anyopaque, arena: Allocator, call: types.ToolCall, dynamic_names: []const []const u8) !tool_admission.PermissionTarget {
    const context: *Context = @ptrCast(@alignCast(raw));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(context.toolContext(), dynamic_names);
    return tool_admission.permissionTargetAnswer(try tool_admission.permissionTargetForLiveAuthority(
        tool_ctx.admissionInput(),
        arena,
        call,
    ));
}

fn executeToolCall(raw: *anyopaque, request: agent_runtime.ToolExecutionRequest) !agent_runtime.ToolExecutionResult {
    const context: *Context = @ptrCast(@alignCast(raw));
    var tool_ctx = context.toolContext();
    tool_ctx.root_user_intent_context = request.root_user_intent_context;
    tool_ctx.root_user_messages = request.root_user_messages;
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

fn reportUsage(raw: *anyopaque, usage: types.Usage) void {
    const context: *Context = @ptrCast(@alignCast(raw));
    if (usage.input_tokens) |value| context.input_tokens = value;
    if (usage.output_tokens) |value| context.output_tokens = value;
    if (context.turn.live_metrics) |metrics| {
        metrics.input_tokens.store(context.input_tokens, .monotonic);
    }
}

/// Saves each reply's usage in the child's own log, as the root saves its
/// own (D92). The parent's total leaves the child's out.
fn recordUsage(raw: *anyopaque, usage: types.Usage) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    // The reply was billed whether or not it is saved, so the run's result
    // counts it first (`usage_ledger.zig`).
    if (context.turn.child_id) |child_id| context.config.host.noteChildUsage(child_id, usage);
    // A hosted run has no session here; its own agent saves its usage.
    const child = context.turn.child orelse return;
    try child.recordUsage(usage);
}

/// Saves a recovery status in the child's own log, as the root saves its
/// own (`model_recovery`).
fn saveRouteRecoveryStatus(raw: *anyopaque, status: route_recovery_status.RouteRecoveryStatus) !void {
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
fn pushLiveText(raw: *anyopaque, emission: agent_runtime.TextEmission) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    switch (emission) {
        .assistant_started => {},
        .assistant_source => {},
        .assistant_rendered => |text| context.turn.appendLiveText(text),
        .assistant_restarted => |text| context.turn.appendLiveText(text),
        .operational, .turn_failure, .saved_reply => |text| context.turn.appendLiveText(text),
        .staged_source, .staged_dropped => {},
    }
}
fn pushLiveNotice(raw: *anyopaque, text: []const u8) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.appendLiveText(text);
}

fn pushLiveToolLifecycle(
    raw: *anyopaque,
    event: types.ToolLifecycleEvent,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    noteCallActivity(context, event);
    context.turn.appendLiveEvent(.{ .tool_lifecycle = event });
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
            };
            const target = resolveToolActionDisplayTarget(context, arena.allocator(), call) catch null;
            const label = describeToolAction(context, arena.allocator(), call, target, &.{}) catch started.tool_name;
            metrics.callStarted(started.id.call_id, label, io_mod.milliTimestamp());
        },
        .terminal => |terminal| {
            if (context.turn.live_metrics) |metrics| metrics.callEnded(terminal.id.call_id);
            const memory = terminal.result_memory orelse return;
            const crossing = memory.quiet_crossing orelse return;
            const child_id = context.turn.child_id orelse return;
            context.config.host.noteChildQuiet(child_id, context.turn.child_name orelse child_id, crossing);
        },
        .provisional, .progress, .turn_finished => {},
    }
}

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

/// A subagent turn's one sink for its loop's events, each lent for the call.
/// The turn's live view copies what it keeps.
fn emitLiveEvent(raw: *anyopaque, event: agent_runtime.TurnEvent) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    switch (event) {
        .worker => |worker| {
            // The turn's own worker sees its running tool, so a parent's
            // message makes a running shell command yield, as in the
            // terminal app (`WorkerRuntime.noteToolBoundary`).
            switch (worker) {
                .tool_lifecycle, .turn_phase_update => try context.turn.workerRuntime().noteToolBoundary(std.heap.c_allocator, worker),
                else => {},
            }
            switch (worker) {
                .tool_lifecycle => |lifecycle| try pushLiveToolLifecycle(raw, lifecycle),
                else => context.turn.appendLiveEvent(worker),
            }
        },
        .text => |emission| try pushLiveText(raw, emission),
        // A subagent's live view shows neither reasoning nor notices meant
        // once per session.
        .reasoning_delta, .session_notice => {},
        .notice, .turn_failure_notice => |notice| if (notice.plain) |text| try pushLiveNotice(raw, text),
        .hook_notice => |notice| try pushLiveNotice(raw, notice.text),
        .context_notice => |text| try pushLiveNotice(raw, text),
        .http_error => |failure| try captureHttpError(raw, failure.status, failure.detail, failure.credential_source),
    }
}

fn pushLiveOutputChunk(
    raw: *anyopaque,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
) anyerror!void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.appendLiveEvent(.{ .command_output = .{
        .lifecycle_id = lifecycle_id,
        .stream = stream,
        .text = @constCast(text),
    } });
}

test "a child's system prompt names it and who started it, then wraps the run's overlay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const role: Role = .{ .name = "reviewer", .parent = "main" };
    const expected_role = "<subagent_role>\nYou are the subagent \"reviewer\", started by \"main\". When work it " ++
        "gives you ends, your output reaches it on its own as your report. To message it sooner, for example when " ++
        "the user asks you to tell main something, call the subagent tool with action \"message\" and agent " ++
        "\"parent\", if you have that tool. Your questions go to main, never the user: ask_user_question sends " ++
        "them to it, and its answer comes back as a message.\n</subagent_role>";
    try std.testing.expectEqualStrings(
        "base prompt\n\n" ++ expected_role,
        try childSystemPrompt(arena.allocator(), null, "base prompt", role, ""),
    );
    try std.testing.expectEqualStrings(
        "base prompt\n\n" ++ expected_role ++ "\n\n<subagent_instructions>\nbe brief\n</subagent_instructions>",
        try childSystemPrompt(arena.allocator(), null, "base prompt", role, "be brief"),
    );
}

test "a profile that replaces the system prompt still leaves a child its role" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const profile: profiles.Profile = .{ .name = "review", .description = "", .source = .home, .prompt = "Review only.", .prompt_mode = .replace };
    const prompt = try childSystemPrompt(arena.allocator(), &profile, "base prompt", .{ .name = "helper", .parent = "lead" }, "");
    try std.testing.expect(std.mem.startsWith(u8, prompt, "Review only.\n\n<subagent_role>\n"));
    try std.testing.expect(std.mem.find(u8, prompt, "You are the subagent \"helper\", started by \"lead\".") != null);
    try std.testing.expect(std.mem.find(u8, prompt, "base prompt") == null);
}
