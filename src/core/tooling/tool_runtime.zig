const std = @import("std");
const toolbox = @import("toolbox.zig");

const mcp_tool_words = @import("../mcp/tool_words.zig");
const observation = @import("../agent/runtime/observation.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const skill_invocation = @import("../skills/skill_invocation.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const builtin_skills = @import("../../builtins/skills.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const builtin_tools_built = build_options.builtin_tools;
const agent_stream_provider = @import("../agent/stream_provider.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const host_mod = @import("../hosts/host.zig");
const command_contract = @import("../execution/command_contract.zig");
const command_environment = @import("../execution/command_environment.zig");
const child_env = @import("../child_env/child_env.zig");
const session_layout = @import("../session/session_layout.zig");
const self_exe = @import("../shared/self_exe.zig");
const shared_theme = @import("../shared/theme.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const bash_session = @import("../bash_session/bash_session.zig");
const monitor = @import("../monitor/monitor.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const tool_contracts = @import("../agent/runtime/tool_contracts.zig");
const runtime_lifecycle = @import("../agent/runtime/lifecycle.zig");
const runtime_user_hooks = @import("../agent/runtime/user_hooks.zig");
const result_commit = @import("result_commit.zig");
const vision_executor = @import("../agent/runtime/vision_executor.zig");
const image_provider = @import("../agent/runtime/image_provider.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const diff_mod = @import("../output/diff.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const hooks = @import("../hooks/hooks.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const permissions = @import("../permissions/permissions.zig");
const glob_pattern = @import("../workspace/glob_pattern.zig");
const permission_prompter = @import("../permissions/permission_prompter.zig");
const permission_request = @import("../permissions/permission_request.zig");
const command_admission = @import("../permissions/command_admission.zig");
const sandbox_policy = @import("../runner/runner.zig");
const pathing = @import("../workspace/pathing.zig");
const execution_router = @import("../execution/router.zig");
const subagent_model_contract = @import("../subagent/model_contract.zig");
const subagent_refusal = @import("../subagent/refusal.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const end_test_controls = @import("../subagent/end_test_controls.zig");
const subagent_tool_provider = @import("../subagent/tool_provider.zig");
const session_runtime = @import("../session/session.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const session_child_store = @import("../session/session_child_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_reader = @import("../shared/url_reader.zig");
const error_words = @import("../shared/error_words.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const experiments = @import("../config/experiments.zig");
const mcp_access_policy = @import("../mcp/access_policy.zig");
const tool_admission = @import("tool_admission.zig");
const tool_args = @import("tool_args.zig");
const command_result_mapping = @import("command_result_mapping.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_specs = @import("tool_specs.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const tool_result_limits = @import("tool_result_limits.zig");
const file_mutation_execution = @import("file_mutation_execution.zig");
const tool_mcp_registry = @import("tool_mcp_registry.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const mcp_call_capability = @import("../tool_bridge/tool_bridge.zig").capability;
const tool_bridge = @import("../tool_bridge/tool_bridge.zig");
const image_data = @import("../images/image_data.zig");
const read_file_impl = @import("../../tools/filesystem/read_file.zig");
const ask_user_question_tool = @import("../../tools/agent/ask_user_question.zig");
const bash_tool_requests = @import("bash_tool_requests.zig");
const file_mutation = @import("file_mutation.zig");
const model_tool_schema = @import("model_tool_schema.zig");
const auto_classifier_context = @import("../permissions/auto_classifier_context.zig");
const capability_retrieval = @import("capability_retrieval.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const lexical_relevance = @import("../shared/lexical_relevance.zig");
const mcp_tool_lookup = @import("../mcp/tool_lookup.zig");
const tool_presentation = @import("tool_presentation.zig");
const agent_tool_presentation = @import("../agent/runtime/tool_presentation.zig");
const shell_impl = @import("../../tools/shell/shell.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const web_fetch_impl = @import("../../tools/web/fetch.zig");
const web_search_impl = @import("../../tools/web/search.zig");
const shell_resolver = @import("../terminal/shell_resolver.zig");
const web_fetch_runtime = @import("web_fetch_runtime.zig");
const web_search_contract = @import("web_search_contract.zig");
const web_fetch_artifacts = @import("../session/web_fetch_artifacts.zig");
const types = @import("../shared/types.zig");
const model_provider = @import("../config/model_provider.zig");
const provider_set = @import("../gateway/provider_set.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const context_contract = @import("../workspace/context_contract.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};
const test_bash_tools = if (builtin.is_test)
    @import("../../builtins/bash_tools.zig")
else
    struct {};
const test_builtin_gateway = if (builtin.is_test)
    @import("../../builtins/gateway.zig")
else
    struct {};
const test_subagent_authority = if (builtin.is_test)
    @import("../subagent/authority.zig")
else
    struct {};
const test_subagent_child_state = if (builtin.is_test)
    @import("../subagent/child_state.zig")
else
    struct {};
const test_subagent_domain = if (builtin.is_test)
    @import("../subagent/domain.zig")
else
    struct {};
const test_subagent_execution = if (builtin.is_test)
    @import("../subagent/execution.zig")
else
    struct {};
const test_browser_workspace_tools = if (builtin.is_test)
    @import("../../builtins/browser_workspace_tools.zig")
else
    struct {};
const js_host_workspace = @import("../hosts/js_host_workspace.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const ChatMessage = types.ChatMessage;

const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolPermissionDecision = types.ToolPermissionDecision;
const ToolExecutionResult = tool_contracts.ToolExecutionResult;
const SessionRuntime = session_runtime.SessionRuntime;
const WorkerRuntime = worker_runtime.WorkerRuntime;

const helpers = struct {
    const requiredStringArg = tool_args.requiredStringArg;
    const parseToolArgsObject = tool_args.parseToolArgsObject;
};

const parseToolArgsObject = helpers.parseToolArgsObject;
const context_limits = @import("../config/context_limits.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const host_capabilities = @import("../hosts/host.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_managed_observer = @import("../terminal/managed_observer.zig");

test {
    _ = tool_admission;
    _ = command_result_mapping;
    _ = @import("../session/command_replay_store.zig");
    _ = @import("../session/result_store.zig");
    _ = file_mutation_execution;
    _ = file_mutation;
    _ = tool_presentation;
}

/// Shows tool rows: a host's push of tool lifecycle events, and where it
/// keeps the row of a call made through `fx mcp call`, so a resume shows it
/// again. Null keeps none.
/// Publishes a bridged file change as the agent's own file calls publish
/// theirs: the diff row and the undo entry. Set by the surface that keeps the
/// session's transcript; the others leave it null and log that the change was
/// not recorded. `publish` copies what it keeps.
pub const NestedFilePublisher = struct {
    context: *anyopaque,
    publish_fn: *const fn (context: *anyopaque, handoff: file_mutation.CommittedFileHandoff) tool_contracts.SecondaryPublicationReport,
    /// The transcript's diff marker colors, so a bridged row's counts look like an agent's own row's.
    added_marker: []const u8 = "",
    removed_marker: []const u8 = "",

    pub fn publish(self: NestedFilePublisher, handoff: file_mutation.CommittedFileHandoff) tool_contracts.SecondaryPublicationReport {
        return self.publish_fn(self.context, handoff);
    }
};

pub const ToolLifecyclePublisher = struct {
    context: *anyopaque,
    push_fn: *const fn (*anyopaque, types.ToolLifecycleEvent) anyerror!void,
    save_bridge_call_fn: ?*const fn (*anyopaque, types.BridgeCallRecord) anyerror!void = null,

    pub fn push(self: ToolLifecyclePublisher, event: types.ToolLifecycleEvent) anyerror!void {
        return self.push_fn(self.context, event);
    }

    pub fn saveBridgeCall(self: ToolLifecyclePublisher, record: types.BridgeCallRecord) anyerror!void {
        const save = self.save_bridge_call_fn orelse return;
        return save(self.context, record);
    }
};

pub const Context = struct {
    observer: ?*observation.Observer = null,
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_bytes: usize,
    max_read_file_lines: usize,
    max_read_file_line_len: usize,
    max_command_output_bytes: usize,
    /// The turn's settings. A tool call puts its job's here
    /// (`ToolExecutionRequest.agent_settings`); until then they are the
    /// host's settings for the turn, which its job copies. The tools read
    /// from them the result limit, the effort and speed a new subagent starts
    /// from, the permission reviewer's model (`review_model`; empty keeps the
    /// reviewer provider's compiled default), and the borrowed AI Gateway
    /// routing, whatever the provider: each request decides on its own
    /// provider (`AgentTurnSettings.gatewayRouting`), a subagent's on the
    /// child's. The safety review, the vision tool, and fx's own web search
    /// worker send what `GatewayRouting.apply` gives a side request
    /// (`gatewayRouting`), which is the list only when `provider_strict` is
    /// set. The search backends (Exa, Parallel, Perplexity) are search
    /// engines, not model providers, so the list does not cover them.
    agent_settings: worker_runtime.AgentTurnSettings = .{},
    api_key: []const u8,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    gateway_team: ?[]const u8 = null,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    provider: model_provider.ProviderId = .gateway,
    provider_capabilities: provider_set.Bundle.Capabilities = .{
        .fx_search = true,
        .vision_fallback = true,
    },
    oauth_transport: oauth_transport.Provider = oauth_transport.unavailable_provider,
    secret_store: host_mod.SecretStore = host_mod.unavailable_secret_store,
    model: []const u8,
    permission_review_turn: ?permission_auto_classifier.ReviewTurnContext = null,
    root_user_intent_context: []const u8 = "",
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    current_turn_messages: []const ChatMessage = &.{},
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    gateway_models_path: []const u8 = "/v1/models",
    agent_step_limit: usize,
    tool_registry: tool_dispatch.Registry = .{},
    /// The registry a bridged call's permission contract comes from when the
    /// session's `tool_registry` lacks the tool. Hosts set it to the built-in
    /// registry. Null means such a call is refused, so a missed tool fails closed.
    nested_tool_registry: ?tool_dispatch.Registry = null,
    host_tool_provider: ?tool_dispatch.HostToolProvider = null,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    subagent_caller_id: ?[]const u8 = null,
    /// The user turn this context serves: the turn id a surface creates at its
    /// user-turn boundary. Zero when a surface has none, and the decline mark then
    /// uses the worker's active turn (spec U4).
    user_turn_id: u64 = 0,
    permission_mode: PermissionMode,
    permission_grants: []const PermissionGrant,
    session_grants: []const PermissionGrant = &.{},
    permission_rules: types.PermissionRuleSet,
    permission_state_override: ?*const session_permission_state.State = null,
    worker: *WorkerRuntime,
    /// Sole prompt capability admission consults. When null, admission never
    /// prompts: it resolves by rule, automatic review, or fail-closed denial
    /// (e.g. ACP hosts prompt over JSON-RPC by setting this).
    permission_prompter: ?permission_prompter.Prompter = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    session: *SessionRuntime,
    session_allocator: Allocator = std.heap.c_allocator,
    skills_dir: []const u8 = "",
    skill_locations: ?*const skill_contract.Locations = null,
    context_limits: context_limits.Values = .{},
    context_registry: context_contract.Registry,
    context_enabled: bool = true,
    output_chunk_lifecycle_id: ?types.ToolLifecycleId = null,
    /// The row group of the call `output_chunk_lifecycle_id` names.
    output_chunk_presentation_group_id: ?types.ToolPresentationGroupId = null,
    output_chunk_ctx: *anyopaque,
    on_output_chunk: command_contract.CommandOutputCallback,
    command_artifact_dir: ?[]const u8 = null,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    terminal_client: ?*terminal_client_runtime.Runtime = null,
    managed_executions: ?*managed_execution.Runtime = null,
    bash_session: ?*bash_session.Session = null,
    monitors: ?*monitor.Registry = null,
    bash_results_folder: ?tool_dispatch.BashResultsFolder = null,
    command_timeout_ms: ?usize = null,
    command_timeout_started_ms: ?i64 = null,
    command_replay_capture: ?*command_replay_store.Capture = null,
    command_replay_unavailable: bool = false,
    tracker: ?*change_tracker.ChangeTracker = null,
    mcp_ctx: ?*anyopaque = null,
    mcp_has_tool: ?tool_mcp_runtime.HasToolFn = null,
    mcp_tool_name: ?tool_mcp_runtime.ToolNameFn = null,
    mcp_permission: ?tool_mcp_runtime.PermissionFn = null,
    mcp_access_changed: ?tool_mcp_runtime.AccessChangedFn = null,
    mcp_validate_tool: ?tool_mcp_runtime.ValidateToolFn = null,
    mcp_call_tool: ?tool_mcp_runtime.CallToolFn = null,
    mcp_search_tools: ?tool_mcp_runtime.SearchToolsFn = null,
    mcp_tool_schema: ?tool_mcp_runtime.ToolSchemaFn = null,
    mcp_snapshot_tool: ?tool_mcp_runtime.SnapshotToolFn = null,
    expected_mcp_runtime_generation: ?u64 = null,
    expected_mcp_binding: ?types.McpToolBinding = null,
    mcp_review_schema_json: ?[]const u8 = null,
    mcp_access: tool_mcp_runtime.Access = .unrestricted,
    mcp_input_responder: ?tool_mcp_runtime.InputResponder = null,
    /// What this agent lends a command's `fx mcp call` for the command's
    /// life, or null where commands get no bridge (`AgentBridge`).
    mcp_call_agent: ?mcp_call_capability.AgentCapability = null,
    mcp_progress_ctx: ?*anyopaque = null,
    on_mcp_progress: ?*const fn (*anyopaque, types.ToolLifecycleId, []const u8) void = null,
    tool_progress_ctx: ?*anyopaque = null,
    on_tool_progress: ?*const fn (*anyopaque, types.ToolLifecycleId, []const u8) void = null,
    /// Where a tool call shows rows for tool calls it makes itself: the MCP
    /// calls of an `fx mcp call` its command runs. Null shows none.
    nested_tool_lifecycle: ?ToolLifecyclePublisher = null,
    /// Publishes a bridged file change's diff row and undo entry; null where the surface keeps neither.
    nested_file_publisher: ?NestedFilePublisher = null,
    subagent_status_renderer: ?types.SubagentStatusRenderer = null,
    advertised_dynamic_tool_names: []const []const u8 = &.{},
    /// The built-in tools this agent offers through toolbox.
    toolbox_behind: []const []const u8 = &.{},
    /// The MCP servers the toolbox menu lists.
    toolbox_mcp_servers: []const []const u8 = &.{},
    permission_reviewer_provider: ?permission_auto_classifier.Provider = null,
    auto_classifier: permission_auto_classifier.Classifier =
        permission_auto_classifier.Classifier.disabled(),
    web_fetch_runtime: ?*web_fetch_runtime.Runtime = null,
    web_fetch_artifact_store: ?*web_fetch_artifacts.Store = null,
    web_fetch_artifact_error: ?anyerror = null,
    web_search_runtime_ready: bool = false,
    web_search_backend: ?tool_dispatch.WebSearchBackend = null,
    web_search_progress_ctx: ?*anyopaque = null,
    on_web_search_progress: ?tool_dispatch.WebSearchProgressFn = null,
    web_fetch_progress_ctx: ?*anyopaque = null,
    on_web_fetch_progress: ?tool_dispatch.WebFetchProgressFn = null,
    workspace_executor: ?js_host_workspace.Executor = null,
    host_sandbox_default: tool_admission.HostSandboxDefault = .none,
    /// The sandbox policy for shell commands. Null when sandbox execution is off.
    sandbox_policy: ?*const sandbox_policy.Policy = null,
    model_capability_resolver: ?model_capabilities.Resolver = null,
    model_override_resolver: ?subagent_tool_host.ModelOverrideResolver = null,
    /// False when running outside an interactive TUI (e.g. ACP). Tools
    /// that require a live user (like `ask_user_question`) short-circuit
    /// in that case.
    interactive: bool = true,
    /// False for a sub-agent's tool context, so its calls never start remote
    /// setup (spec U2). Main conversations keep the default.
    remote_setup_allowed: bool = true,
    /// A subagent's context: its questions go to its parent as its own
    /// message, never to the user (`tests/tla/subagent/QuestionRoute.tla`).
    questions_go_to_parent: bool = false,
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
    lifecycle_scope: hooks.Scope = .{
        .kind = .interactive,
        .workspace_root = "",
    },
    user_hooks: ?*runtime_lifecycle.UserHooksRuntime = null,
    hook_trust_required: bool = true,
    hook_notice_ctx: ?*anyopaque = null,
    push_hook_notice: ?*const fn (ctx: *anyopaque, tone: runtime_user_hooks.HookNoticeTone, text: []const u8) anyerror!void = null,
    /// Whether the session's profile allows the `skill` tool when `toolbox` is registered.
    profile_allows_skill: bool = true,
    profile_allows_edit_file: bool = true,
    profile_allows_write_file: bool = true,
    profile_allows_web_fetch: bool = true,
    profile_allows_web_search: bool = true,
    profile_allows_read_file: bool = true,
    profile_allows_ask_user_question: bool = true,
    profile_allows_shell: bool = true,
    /// What the programs that the tools start get (`child_env`), set for a
    /// subagent: the chat at the top of its tree and its names below it.
    /// Null for an agent whose own session is the chat (`programIdentity`).
    /// Borrowed for the turn.
    program_identity: ?child_env.Identity = null,
    /// The agent whose turn runs the tools, for the trace headers of the
    /// model requests a tool sends, such as Vision's. Borrowed for the turn.
    agent_trace: ?agent_stream_provider.AgentTrace = null,

    /// The identity of the programs the tools start: `program_identity`, or
    /// else the agent's own session, which is then the chat. Every agent's
    /// programs also get the outer fx's chat (`session_layout.outerChat`)
    /// and this fx's own path (`self_exe.programPath`), and the light or dark
    /// mode of the background the person sees when fx knows it: the theme's
    /// while it gives the terminal its background, else the terminal's
    /// (`shared_theme.backgroundLight`).
    pub fn programIdentity(self: Context) child_env.Identity {
        var identity = self.program_identity orelse child_env.Identity{ .session_id = self.lifecycle_scope.session_id };
        identity.parent_session_id = session_layout.outerChat(null);
        identity.executable = self_exe.programPath();
        identity.terminal_light = shared_theme.backgroundLight();
        return identity;
    }

    /// Projects only the borrowed capabilities consumed by admission.
    pub fn admissionInput(self: Context) tool_admission.Input {
        const observer = self.observer orelse if (self.permission_review_turn) |review| review.observer else null;
        var input: tool_admission.Input = .{
            .workspace_root = self.workspace_root,
            .bash_start_folder = if (self.bash_session) |session| session.startFolder() else null,
            .access_scope = self.access_scope,
            .permission_review_turn = self.permission_review_turn,
            .permission_grants = self.permission_grants,
            .permission_rules = self.permission_rules,
            .session_permission_state = self.permission_state_override,
            .session_permission_state_provider = .{
                .context = @ptrCast(self.session),
                .snapshot_fn = snapshotSessionPermissionState,
            },
            .tool_registry = self.tool_registry,
            .worker = self.worker,
            .mcp_review_schema_json = self.mcp_review_schema_json,
            .permission_prompter = self.permission_prompter,
            .advertised_dynamic_tool_names = self.advertised_dynamic_tool_names,
            .mcp_runtime = mcpRuntimeCapabilities(self),
            .context_limits = self.context_limits,
            .auto_classifier = self.admissionAutoClassifier(),
            .terminal_review_context = if (builtin_tools_built) self.terminalReviewContext() else null,
            .review_result_store = .{
                .capability = self.session_child_capability,
                .result_dir = self.tool_result_dir,
            },
            .host_sandbox_default = self.host_sandbox_default,
            .sandbox_policy = self.sandbox_policy,
        };
        if (self.permission_state_override != null) {
            input.session_permission_state_provider = null;
        }
        if (input.permission_prompter) |*prompter| {
            prompter.observer = observer orelse prompter.observer;
            prompter.cancel_flag = self.cancel_flag orelse prompter.cancel_flag;
        }
        if (input.permission_review_turn) |*review| review.observer = observer;
        return input;
    }

    fn terminalReviewContext(self: Context) ?terminal_managed_observer.Context {
        return .{
            .alloc = self.session_allocator,
            .lifecycle_allocator = self.session_allocator,
            .terminal_client = self.terminal_client orelse return null,
            .managed_runtime = self.managed_executions orelse return null,
            .owner = self.session_child_capability orelse return null,
            .durable_session_id = self.lifecycle_scope.session_id orelse return null,
            .workspace_root = self.workspace_root,
            .transport_role = switch (self.lifecycle_scope.kind) {
                .interactive, .subagent => .interactive,
                .ask => .headless,
                .acp => .acp,
            },
            .max_output_bytes = self.max_command_output_bytes,
            .cancel_flag = runtimeCancelFlag(self),
        };
    }

    pub fn admissionInputWithLiveAuthority(
        self: Context,
        authority: ?tool_contracts.LiveToolAuthority,
    ) tool_admission.Input {
        var input = self.admissionInput();
        if (authority) |live| {
            input.permission_grants = live.grants;
            input.permission_rules = live.rules;
            input.session_permission_state = live.permission_state;
            if (live.permission_state != null) {
                input.session_permission_state_provider = null;
            }
            input.advertised_dynamic_tool_names = live.integrations;
        }
        return input;
    }

    fn admissionAutoClassifier(self: Context) permission_auto_classifier.Classifier {
        if (self.auto_classifier.enabled()) return self.auto_classifier;
        const reviewer = self.permission_reviewer_provider orelse
            return permission_auto_classifier.Classifier.disabled();
        return permission_auto_classifier.Classifier.withProvider(self.provider, reviewer, .{
            .credential = self.api_key,
            .credential_source = self.credential_source,
            .account_id = self.account_id,
            .tenant = self.gateway_team,
            .endpoint = self.gateway_chat_url,
            .reviewer_model = self.agent_settings.review_model,
            .gateway_routing = self.gatewayRouting(),
            .cancel_flag = self.cancel_flag,
        });
    }

    /// The session's AI Gateway routing, for the requests this context makes.
    pub fn gatewayRouting(self: *const Context) model_capabilities.GatewayRouting {
        return self.agent_settings.gatewayRouting(self.provider);
    }
};

fn snapshotSessionPermissionState(
    raw_session: *anyopaque,
    alloc: Allocator,
) !session_permission_state.State {
    const session: *SessionRuntime = @ptrCast(@alignCast(raw_session));
    return session.snapshotPermissionState(alloc);
}

fn registeredToolSpec(ctx: Context, name: []const u8) ?*const tool_specs.ToolSpec {
    return ctx.tool_registry.lookup(name);
}

fn providerDisablesTool(capabilities: provider_set.Bundle.Capabilities, name: []const u8) bool {
    return std.mem.eql(u8, name, "vision") and
        !capabilities.vision_fallback;
}

pub fn validateToolCallTexts(ctx: Context, arena: Allocator, call: ToolCall) !tool_contracts.ToolCallValidationTexts {
    if (providerDisablesTool(ctx.provider_capabilities, call.name)) {
        return .{ .result = .{ .failure = try arena.dupe(u8, "Unsupported tool: vision") } };
    }
    const spec = registeredToolSpec(ctx, call.name) orelse {
        return .{ .result = switch (try tool_mcp_runtime.validateAdvertisedDynamicTool(.{
            .is_registered_tool = false,
            .advertised_dynamic_tool_names = ctx.advertised_dynamic_tool_names,
            .runtime = mcpRuntimeCapabilities(ctx),
        }, arena, call.name, call.arguments_json)) {
            .valid => |generation| .{ .valid = .{ .mcp_runtime_generation = generation } },
            .invalid => |reason| .{ .failure = reason },
            .not_available => .not_registered,
        } };
    };
    switch (spec.executor_kind) {
        // An MCP tool's server checks its arguments when it runs.
        .mcp_tool => return .{ .result = .{ .valid = .{} } },
        // File mutation arguments are decoded once by shared permission preflight.
        .write_file, .edit_file => return .{ .result = .{ .valid = .{} } },
        else => {},
    }

    var display_output: ?[]u8 = null;
    var dispatch_ctx = typedDispatchContext(ctx, arena);
    dispatch_ctx.captured_command_host = spec.captured_command_host;
    dispatch_ctx.display_output_sink = &display_output;
    return switch (try tool_dispatch.validateRegisteredToolCall(dispatch_ctx, ctx.tool_registry, call)) {
        .not_registered => .{ .result = .not_registered },
        .valid => .{ .result = .{ .valid = .{} } },
        .failure => |reason| .{ .result = .{ .failure = reason }, .display_output = display_output },
    };
}

pub fn checkToolAvailability(ctx: Context, arena: Allocator, call: ToolCall) !?[]const u8 {
    if (providerDisablesTool(ctx.provider_capabilities, call.name)) {
        return try arena.dupe(u8, "Unsupported tool: vision");
    }
    return tool_dispatch.localToolAvailabilityFailureForCall(
        typedDispatchContext(ctx, arena),
        ctx.tool_registry,
        call,
    );
}

pub fn executeToolCallAuthorized(
    ctx: Context,
    request: tool_contracts.ToolExecutionRequest,
) !ToolExecutionResult {
    var replay_continuation_transferred = request.command_replay_capture == null;
    defer if (!replay_continuation_transferred) {
        request.command_replay_capture.?.abort(request.result_allocator);
    };
    var execution_ctx = ctx;
    execution_ctx.observer = request.observer orelse ctx.observer;
    execution_ctx.toolbox_behind = request.toolbox_behind;
    execution_ctx.toolbox_mcp_servers = request.toolbox_mcp_servers;
    execution_ctx.skill_locations = request.skill_locations orelse ctx.skill_locations;
    if (request.permission_mode) |permission_mode| {
        execution_ctx.permission_mode = permission_mode;
    }
    if (request.live_authority) |authority| {
        if (!containsName(authority.tools, request.call.name) and
            !containsName(authority.integrations, request.call.name))
        {
            return tool_contracts.failToolExecutionResult(
                error.LiveToolAuthorityUnavailable,
            );
        }
        execution_ctx.permission_mode = authority.permission_mode;
        execution_ctx.permission_grants = authority.grants;
        execution_ctx.session_grants = authority.grants;
        execution_ctx.permission_rules = authority.rules;
        execution_ctx.advertised_dynamic_tool_names = authority.integrations;
    } else {
        execution_ctx.session_grants = request.session_grants;
        execution_ctx.advertised_dynamic_tool_names =
            request.advertised_dynamic_tool_names;
    }
    execution_ctx.agent_settings = request.agent_settings;
    execution_ctx.expected_mcp_runtime_generation = request.expected_mcp_runtime_generation;
    execution_ctx.expected_mcp_binding = request.expected_mcp_binding;
    execution_ctx.current_turn_messages = request.current_turn_messages;
    execution_ctx.output_chunk_lifecycle_id = request.lifecycle_id;
    execution_ctx.output_chunk_presentation_group_id = request.presentation_group_id;
    execution_ctx.command_timeout_started_ms = request.command_timeout_started_ms;
    execution_ctx.command_replay_capture = request.command_replay_capture;
    execution_ctx.command_replay_unavailable = request.command_replay_unavailable;

    const started_at_ms = io_mod.milliTimestamp();
    const call_dir = workspace_access.AccessScope.primaryDirectoryOf(
        execution_ctx.access_scope,
        execution_ctx.workspace_root,
    );
    const uses_file_mutation_contract = if (registeredToolSpec(
        execution_ctx,
        request.call.name,
    )) |spec|
        spec.take_file_mutation_input_fn != null
    else
        false;
    const result = (if (comptime builtin.target.os.tag == .wasi)
        executeWorkspaceToolCallInner(
            execution_ctx,
            request.result_allocator,
            request.call,
            request.authority,
            request.classification_complete,
        )
    else if (builtin_tools_built and uses_file_mutation_contract)
        file_mutation_execution.execute(.{
            .call_allocator = request.call_allocator,
            .result_allocator = request.result_allocator,
            .call = request.call,
            .authorization = switch (request.authority) {
                .file_mutation => |value| value,
                else => null,
            },
            .maybe_cancel_flag = execution_ctx.cancel_flag,
            .lifecycle_id = request.lifecycle_id,
        })
    else
        executeToolCallInner(
            execution_ctx,
            request.result_allocator,
            request.call,
            request.authority,
            request.classification_complete,
            request.authorized_image_catalog,
        )) catch |err| {
        diagnostics.recordToolCallResult(.{
            .name = request.call.name,
            .arguments_json = request.call.arguments_json,
            .model_output = "",
            .outcome = classifyToolExecutionError(err),
            .started_at_ms = started_at_ms,
            .subagent_id = execution_ctx.lifecycle_scope.subagent_id orelse 0,
            .call_id = request.call.id,
            .dir = call_dir,
            // The tool returned no result, so nothing shows that a command
            // ran: a run cancelled or out of time before it started ends here,
            // as does a shell that could not start.
            .reads_startup_files = false,
        });
        return if (err == error.CancelledBeforeExecution) error.Cancelled else err;
    };
    const outcome = classifyReturnedToolCallOutcome(result);
    diagnostics.recordToolCallResult(.{
        .name = request.call.name,
        .arguments_json = request.call.arguments_json,
        .model_output = result.model_output,
        .outcome = outcome,
        .started_at_ms = started_at_ms,
        .subagent_id = execution_ctx.lifecycle_scope.subagent_id orelse 0,
        .call_id = request.call.id,
        .dir = call_dir,
        // Only a command that ran leaves a command result, which makes the call
        // `command_failed`; a call refused before its command started, and one
        // that succeeded, are not resolved again.
        .reads_startup_files = builtin_tools_built and outcome == .command_failed and
            callReadsStartupFiles(execution_ctx, tool_dispatch.presentation_scratch_allocator, request.call),
    });
    if (request.command_replay_capture) |continued| {
        replay_continuation_transferred = result.command_replay_capture == continued;
    }
    return result;
}

/// Whether `call` is a run whose command reads the startup files the shell
/// snapshot holds: one that admission's `runCommandContext` resolves to the
/// `user` environment, as its routine-command rule does, in the login shell
/// the snapshot captures. `interact` and `stop` calls, a `clean` profile, a
/// clean start, a tty run in another shell, and a call that does not resolve
/// read none of them. Its scratch goes back to `scratch_alloc` when it
/// returns, so the caller passes one that frees, not the turn's arena.
fn callReadsStartupFiles(ctx: Context, scratch_alloc: Allocator, call: ToolCall) bool {
    var arena_state = std.heap.ArenaAllocator.init(scratch_alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const command = tool_admission.runCommandContext(ctx.admissionInput(), arena, call) catch return false;
    const shell = switch (command.environment) {
        .user => |path| path,
        else => return false,
    };
    var login_shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
    const login = switch (shell_resolver.environment(arena, configured, null) catch return false) {
        .user => |path| path,
        else => return false,
    };
    return sameShellPath(arena, shell, login);
}

/// Whether two shell paths name one file, as `/bin/bash` and `/usr/bin/bash`
/// do where `/bin` links to `/usr/bin`. A path that does not resolve matches
/// only itself.
fn sameShellPath(arena: Allocator, a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    const real_a = io_mod.realpathAlloc(arena, a) catch return false;
    const real_b = io_mod.realpathAlloc(arena, b) catch return false;
    return std.mem.eql(u8, real_a, real_b);
}

fn classifyToolExecutionError(err: anyerror) diagnostics.ToolCallOutcome {
    return switch (err) {
        error.CancelledBeforeExecution => .rejected,
        error.Cancelled => .tool_failed,
        else => .runtime_failed,
    };
}

fn classifyReturnedToolCallOutcome(
    result: ToolExecutionResult,
) diagnostics.ToolCallOutcome {
    if (result.status == .success) return .succeeded;
    if (result.command_result_json != null) return .command_failed;
    // Only an explicit denial records a rejection. An authorized execution
    // that failed — with or without a declared kind — is a tool failure, so
    // a producer that forgets to declare a kind cannot silently masquerade
    // as a rejection in diagnostics.
    return switch (result.failure_kind) {
        .denied => .rejected,
        .none, .preflight, .apply => .tool_failed,
    };
}

test "returned tool results retain diagnostic outcome identity" {
    const success = ToolExecutionResult{ .model_output = "ok" };
    const rejection = ToolExecutionResult{
        .model_output = "rejected",
        .status = .failure,
        .failure_kind = .denied,
    };
    const command_failure = ToolExecutionResult{
        .model_output = "exit 7",
        .status = .failure,
        .command_result_json = "{\"exit_code\":7}",
    };
    const tool_failure = ToolExecutionResult{ .model_output = "missing", .status = .failure };

    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.succeeded,
        classifyReturnedToolCallOutcome(success),
    );
    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.rejected,
        classifyReturnedToolCallOutcome(rejection),
    );
    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.command_failed,
        classifyReturnedToolCallOutcome(command_failure),
    );
    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.tool_failed,
        classifyReturnedToolCallOutcome(tool_failure),
    );
    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.rejected,
        classifyToolExecutionError(error.CancelledBeforeExecution),
    );
    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.tool_failed,
        classifyToolExecutionError(error.Cancelled),
    );
    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.runtime_failed,
        classifyToolExecutionError(error.Unexpected),
    );
}

test "executed file mutation failures classify as tool failures, not rejections" {
    const preflight_failure = ToolExecutionResult{
        .model_output = "edit_file failed: old_string not found in file",
        .status = .failure,
        .failure_kind = .preflight,
    };
    const apply_failure = ToolExecutionResult{
        .model_output = "file mutation rejected because the file changed after preview; make a new tool call for a fresh preview",
        .status = .failure,
        .failure_kind = .apply,
    };
    const denied_failure = ToolExecutionResult{
        .model_output = "file mutation execution requires prepared approval",
        .status = .failure,
        .failure_kind = .denied,
    };
    const undeclared_failure = ToolExecutionResult{
        .model_output = "some producer forgot its kind",
        .status = .failure,
    };

    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.tool_failed,
        classifyReturnedToolCallOutcome(preflight_failure),
    );
    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.tool_failed,
        classifyReturnedToolCallOutcome(apply_failure),
    );
    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.rejected,
        classifyReturnedToolCallOutcome(denied_failure),
    );
    // A producer that does not declare a kind is still a tool failure; only
    // explicit denials record rejections.
    try std.testing.expectEqual(
        diagnostics.ToolCallOutcome.tool_failed,
        classifyReturnedToolCallOutcome(undeclared_failure),
    );
}

pub fn executeHostToolCallAuthorized(
    ctx: Context,
    request: tool_contracts.ToolExecutionRequest,
) !ToolExecutionResult {
    const spec = ctx.tool_registry.lookup(request.call.name) orelse
        return error.InvalidToolArguments;
    if (spec.executor_kind != .host) return error.InvalidToolArguments;

    var execution_ctx = ctx;
    execution_ctx.observer = request.observer orelse ctx.observer;
    if (request.permission_mode) |permission_mode| {
        execution_ctx.permission_mode = permission_mode;
    }
    execution_ctx.agent_settings = request.agent_settings;
    var dispatch_ctx = typedDispatchContextForCall(
        execution_ctx,
        request.result_allocator,
        request.call,
    );
    dispatch_ctx.execution_authority = request.authority;
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(
        dispatch_ctx,
        execution_ctx.tool_registry,
        request.call,
    );
    return toolExecutionResultFromDispatch(dispatched, .{});
}

fn containsName(values: []const []const u8, needle: []const u8) bool {
    for (values) |value| {
        if (std.mem.eql(u8, value, needle)) return true;
    }
    return false;
}

pub fn executeToolCall(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
) !ToolExecutionResult {
    return executeToolCallAuthorized(ctx, .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = call,
        .authority = .ordinary,
        .current_turn_messages = ctx.current_turn_messages,
        .session_grants = ctx.session_grants,
        .advertised_dynamic_tool_names = ctx.advertised_dynamic_tool_names,
        .agent_settings = ctx.agent_settings,
    });
}

const ToolDispatchPrelude = union(enum) {
    completed: ToolExecutionResult,
    registered_static,
    registered_dynamic: tool_dispatch.Tool,
};

fn executeToolCallInner(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.ToolExecutionAuthority,
    classification_complete: bool,
    authorized_image_catalog: []const types.ImageAttachment,
) !ToolExecutionResult {
    return switch (try resolveToolDispatchPrelude(
        ctx,
        arena,
        call,
        classification_complete,
    )) {
        .completed => |result| return result,
        .registered_static => try executeRegisteredTool(
            ctx,
            arena,
            call,
            authority,
            authorized_image_catalog,
            ctx.tool_registry,
        ),
        .registered_dynamic => |dynamic_tool| blk: {
            const tools = [_]tool_dispatch.Tool{dynamic_tool};
            break :blk try executeRegisteredTool(
                ctx,
                arena,
                call,
                authority,
                authorized_image_catalog,
                .{ .tools = tools[0..] },
            );
        },
    };
}

fn executeWorkspaceToolCallInner(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.ToolExecutionAuthority,
    classification_complete: bool,
) !ToolExecutionResult {
    if (!classification_complete) {
        if (try checkToolAvailability(ctx, arena, call)) |reason| {
            return semanticFailure(reason);
        }
    }
    const spec = registeredToolSpec(ctx, call.name) orelse
        return semanticFailureTexts(try tool_dispatch.unsupportedToolOutputTexts(arena, ctx.tool_registry, call.name));
    if (ctx.tool_registry.tools.len != 1 or
        !std.mem.eql(u8, spec.name, "shell") or
        spec.executor_kind != .run_command or
        spec.runtime_provider != .run_command)
    {
        return semanticFailureTexts(try tool_dispatch.unsupportedToolOutputTexts(arena, ctx.tool_registry, call.name));
    }

    var command_backend = RunCommandBackendState{ .runtime = ctx };
    var dispatch_metadata: DispatchMetadata = .{};
    var dispatch_ctx = typedDispatchContextForCall(ctx, arena, call);
    dispatch_metadata.attach(&dispatch_ctx);
    dispatch_ctx.execution_authority = authority;
    dispatch_ctx.captured_command_host = spec.captured_command_host;
    dispatch_ctx.run_command_backend = .{
        .ctx = &command_backend,
        .execute_fn = executeRunCommandBackend,
    };
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(
        dispatch_ctx,
        ctx.tool_registry,
        call,
    );
    if (command_backend.execution_error) |err| {
        dispatched.deinit(arena);
        return err;
    }
    var execution = command_backend.completion orelse
        toolExecutionResultFromDispatch(dispatched, dispatch_metadata);
    execution.model_output = dispatched.body;
    if (execution.display_output == null) {
        execution.display_output = dispatched.display_output orelse dispatch_metadata.display_output;
    }
    return execution;
}

fn resolveToolDispatchPrelude(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    classification_complete: bool,
) !ToolDispatchPrelude {
    if (!classification_complete) {
        if (try checkToolAvailability(ctx, arena, call)) |reason| {
            return .{ .completed = semanticFailure(reason) };
        }
    }
    if (registeredToolSpec(ctx, call.name) != null) return .registered_static;
    const mcp_runtime = mcpRuntimeCapabilities(ctx);
    return switch (tool_mcp_registry.resolve(
        ctx.advertised_dynamic_tool_names,
        mcp_runtime,
        call.name,
    )) {
        .registered => |tool| .{ .registered_dynamic = tool },
        .not_selected => .{ .completed = semanticFailureTexts(
            try tool_mcp_runtime.notSelectedOutputTexts(arena, call.name, try tool_mcp_runtime.callToolName(mcp_runtime, arena, call)),
        ) },
        .unsupported => .{ .completed = semanticFailureTexts(
            if (call.carried_by == null)
                try tool_dispatch.unsupportedToolOutputTexts(arena, ctx.tool_registry, call.name)
            else
                try tool_mcp_registry.unsupportedOutputTexts(arena, call.name, call.carried_by, call.mcp_tool),
        ) },
    };
}

const McpProgressBridge = struct {
    ctx: Context,
};

fn emitMcpProgress(raw_context: *anyopaque, progress: tool_mcp_runtime.Progress) void {
    const bridge: *McpProgressBridge = @ptrCast(@alignCast(raw_context));
    var clipped_buf: [256]u8 = undefined;
    var generated_buf: [96]u8 = undefined;
    const text = if (progress.message) |message|
        text_utils.clippedLabel(&clipped_buf, message, clipped_buf.len)
    else if (progress.total) |total|
        std.mem.print(
            &generated_buf,
            "MCP progress {d:.2}/{d:.2}",
            .{ progress.progress, total },
        ) catch "MCP progress"
    else
        std.mem.print(
            &generated_buf,
            "MCP progress {d:.2}",
            .{progress.progress},
        ) catch "MCP progress";
    if (bridge.ctx.on_mcp_progress) |publish| {
        if (bridge.ctx.output_chunk_lifecycle_id) |lifecycle_id| {
            publish(
                bridge.ctx.mcp_progress_ctx orelse bridge.ctx.output_chunk_ctx,
                lifecycle_id,
                text,
            );
            return;
        }
    }
    bridge.ctx.on_output_chunk(
        bridge.ctx.output_chunk_ctx,
        bridge.ctx.output_chunk_lifecycle_id,
        .stdout,
        text,
    ) catch |err| {
        debug_trace.logf("mcp", "failed to publish MCP progress err={s}", .{@errorName(err)});
    };
}

fn executeRegisteredTool(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.ToolExecutionAuthority,
    authorized_image_catalog: []const types.ImageAttachment,
    registry: tool_dispatch.Registry,
) !ToolExecutionResult {
    var context_notice_sink = ContextNoticeSinkState{ .allocator = arena };
    var command_backend = RunCommandBackendState{ .runtime = ctx };
    var vision_provider = VisionProviderState{
        .runtime = ctx,
        .authorized_image_catalog = authorized_image_catalog,
    };
    var mcp_progress_bridge = McpProgressBridge{ .ctx = ctx };
    var mcp_execution_error: ?anyerror = null;
    var dispatch_metadata: DispatchMetadata = .{};
    var bridge_usage: BridgeUsage = .{};
    var subagent_provider = SubagentProviderState{
        .runtime = ctx,
        .call = call,
        .completion_sink = &dispatch_metadata.subagent_completion,
        .authorized_image_catalog = authorized_image_catalog,
    };
    var mcp_call_bridge = McpCallBridgeState{ .runtime = ctx };
    var toolbox_run = ToolboxRunState{ .runtime = ctx, .mcp_tool = call.mcp_tool };
    var dispatch_ctx = typedDispatchContextForCall(ctx, arena, call);
    dispatch_metadata.attach(&dispatch_ctx);
    var result_commit_token: ?result_commit.Token = null;
    dispatch_ctx.result_commit_sink = &result_commit_token;
    dispatch_ctx.execution_authority = authority;
    dispatch_ctx.mcp_call_options = .{
        .observer = ctx.observer,
        .call_id = call.id,
        .expected_runtime_generation = ctx.expected_mcp_runtime_generation,
        .expected_binding = ctx.expected_mcp_binding,
        .cancel_flag = dispatch_ctx.cancel_flag,
        .progress = .{
            .context = @ptrCast(&mcp_progress_bridge),
            .callback = emitMcpProgress,
        },
        .input_responder = ctx.mcp_input_responder,
        .access = ctx.mcp_access,
    };
    const has_mcp_tools = ctx.mcp_ctx != null and ctx.mcp_call_tool != null;
    // `fx tool`'s file changes exist only for the bash tool, which exists only with
    // `experimental.bash_tool` on. A bash program gets the bridge for them even
    // without MCP servers; its MCP requests get the MCP unavailable texts.
    const bash_program = if (registry.lookup(call.name)) |tool| tool.captured_command_host == .bash_session else false;
    if (has_mcp_tools or bash_program) {
        mcp_call_bridge.file_ops = bash_program;
        mcp_call_bridge.usage = &bridge_usage;
        if (bash_program) dispatch_ctx.mcp_call_image_factory = bridge_image_factory;
        dispatch_ctx.mcp_call_capability = mcp_call_bridge.capability();
    }
    // A command reaches the bridge when the session has MCP tools, and with
    // the child_cooperation experiment always, so `fx session info` can ask
    // about its session; its `fx mcp call` then finds no MCP tool.
    if (has_mcp_tools or bash_program or experiments.on(.child_cooperation)) {
        dispatch_ctx.mcp_call_agent = ctx.mcp_call_agent;
        dispatch_ctx.mcp_call_root_user_intent_context = ctx.root_user_intent_context;
        dispatch_ctx.mcp_call_row = if (ctx.output_chunk_lifecycle_id) |id|
            .{ .shell_call = id, .group = ctx.output_chunk_presentation_group_id }
        else
            null;
    }
    // A shell call that follows a bash program holds its registration while it runs, so the images
    // the program views during this call stay for this call's result (`attachViewedImages`).
    var followed_program: ?*tool_bridge.bridge.Registration = null;
    defer if (followed_program) |registration| tool_bridge.bridge.unfollow(registration);
    if (comptime tool_bridge.supported) {
        if (bash_program) if (dispatch_ctx.bash_session) |session| if (session.bridgeCommand()) |command| {
            if (dispatch_ctx.mcp_call_agent) |agent| followed_program = tool_bridge.bridge.follow(command, agent.id, dispatch_ctx.mcp_call_row);
        };
    }
    if (builtin_tools_built) dispatch_ctx.toolbox_run = toolbox_run.capability();
    const runtime_provider = if (registry.lookup(call.name)) |tool|
        tool.runtime_provider
    else
        .none;
    if (registry.lookup(call.name)) |tool| {
        dispatch_ctx.captured_command_host = tool.captured_command_host;
    }
    if (builtin_tools_built) switch (runtime_provider) {
        .none => {},
        .run_command => dispatch_ctx.run_command_backend = .{
            .ctx = &command_backend,
            .execute_fn = executeRunCommandBackend,
        },
        .vision => dispatch_ctx.vision_provider = .{
            .ctx = &vision_provider,
            .execute_fn = executeVisionProvider,
        },
        .subagent => dispatch_ctx.subagent_provider = .{
            .context = &subagent_provider,
            .execute_fn = executeSubagentProvider,
        },
    };
    dispatch_ctx.mcp_execution_error_sink = &mcp_execution_error;
    attachContextNoticeSink(&dispatch_ctx, &context_notice_sink);
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(
        dispatch_ctx,
        registry,
        call,
    );
    if (command_backend.execution_error) |err| {
        dispatched.deinit(arena);
        return err;
    }
    if (vision_provider.execution_error) |err| {
        dispatched.deinit(arena);
        return err;
    }
    if (mcp_execution_error) |err| {
        dispatched.deinit(arena);
        if (err == error.McpAdvertisedToolChanged) return refreshChangedMcpTool(ctx, arena, call);
        return err;
    }

    var execution = if (command_backend.completion) |completion|
        completion
    else if (vision_provider.completion) |completion|
        completion
    else
        toolExecutionResultFromDispatch(dispatched, dispatch_metadata);
    if (bridge_usage.read()) |bridged| execution.inner_usage = mcp_call_capability.sumUsage(execution.inner_usage, bridged);
    execution.model_output = dispatched.body;
    if (execution.display_output == null) {
        execution.display_output = dispatched.display_output orelse dispatch_metadata.display_output;
    }
    execution.context_notices = context_notice_sink.notices.items;
    execution.result_commit = result_commit_token;
    if (dispatch_ctx.cancel_flag) |cancel_flag| {
        if (cancel_flag.load(.seq_cst) and
            tool_dispatch.cancelMakesCommandCancelled(registry, call.name))
        {
            execution.cancelled = true;
        }
    }
    // The bash call has returned. The images its program's `fx tool view` requests added since
    // the last shell call are its result's; a program that is still running keeps the rest in its
    // registration for the next shell call.
    if (comptime tool_bridge.supported) {
        if (bash_program) if (dispatch_ctx.bash_session) |session| {
            if (session.bridgeCommand()) |command| try attachViewedImages(arena, &execution, command);
        };
    }
    return execution;
}

/// Whether this build serves bridged bash-tool requests: the file changes (`fx tool
/// edit` and `write`) and the rest of the bash tool's operations (`skill`, `agent`,
/// the web, and `view`/`ask`). Only a bash tool program sends one, so a build without
/// fx's own tools, such as libfx, whose agents run only their host's tools, leaves
/// these handlers out. One gate covers all of them, so no bridged operation has its
/// own, and a host gives its calls the built-in registry only under it.
pub const bridge_file_changes = tool_bridge.supported and builtin_tools_built;

/// A permission check and MCP call over one context: this tool call's own,
/// for `toolbox {run}`, or one an agent built for one `fx mcp call` request
/// (`AgentBridge`) (`src/core/tool_bridge/capability.zig`).
const McpCallBridgeState = struct {
    runtime: Context,
    /// No person can answer this agent's prompts now, but one can in a later
    /// turn, so a check that needs one waits for that turn.
    prompt_later: bool = false,
    /// Whether this bridge serves file changes: only the bash tool's programs.
    file_ops: bool = false,
    /// The bash call's usage total, set for the bash tool's bridge only.
    usage: ?*BridgeUsage = null,
    /// The images the bash call's `fx tool view` requests attach to its result, set for the bash tool's bridge only.
    images: ?mcp_call_capability.ImageSink = null,

    fn capability(self: *McpCallBridgeState) mcp_call_capability.Capability {
        return .{
            .context = @ptrCast(self),
            .authorize_fn = authorizeBridgeCall,
            .authorize_file_fn = if (comptime bridge_file_changes) (if (self.file_ops) authorizeBridgeFile else null) else null,
            .authorize_bash_tool_fn = if (comptime bridge_file_changes) (if (self.file_ops) authorizeBridgeBashTool else null) else null,
            .call_fn = runBridgeCall,
            .lookup_fn = lookupBridge,
        };
    }
};

/// The usage a bash call's bridged searches add to. The bridge serves each request
/// on its own thread while the bash call waits, so each add takes the lock. The
/// bash call reads the total only after its bridge calls have finished.
const BridgeUsage = mcp_call_capability.UsageTotal;

/// The images a bash call's `fx tool view` requests attach to the call's result. The
/// bridge adds them on its own thread while the bash call's thread may allocate from the
/// call's arena, which is not thread-safe, so the images live in page_allocator and every
/// use is under `lock`. The bash call copies them out after `unregister` returns.
const BridgeImages = struct {
    lock: std.Io.Mutex = .init,
    images: image_data.ImageList = .{ .alloc = std.heap.page_allocator },

    fn add(self: *BridgeImages, data: []const u8, mime_type: []const u8) image_data.Error!void {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        try self.images.append(data, mime_type);
    }

    /// Copies the images into `alloc`, the bash call's arena, which outlives this struct.
    fn take(self: *BridgeImages, alloc: Allocator) ![]types.ToolImage {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return types.dupeToolImages(alloc, self.images.items.items);
    }

    fn deinit(self: *BridgeImages) void {
        self.images.deinit();
    }

    /// The sink the bridge gets for this call's requests: each add goes to `self`, under its lock.
    fn imageSink(self: *BridgeImages) mcp_call_capability.ImageSink {
        return .{ .context = self, .add_fn = addThroughSink };
    }

    fn addThroughSink(context: *anyopaque, data: []const u8, mime_type: []const u8) anyerror!void {
        const self: *BridgeImages = @ptrCast(@alignCast(context));
        try self.add(data, mime_type);
    }
};

/// Attaches the images a bash program's `fx tool view` requests added to the shell call's result,
/// once the call has returned. A canceled call takes none: they stay in the program's registration
/// for the next shell call, or are dropped when it ends (R3.8).
fn attachViewedImages(alloc: Allocator, execution: *ToolExecutionResult, command: u64) !void {
    if (execution.cancelled) {
        if (execution.tool_result_memory) |*memory| if (memory.tool_images.len > 0) {
            debug_trace.logf("mcp-call", "dropped {d} viewed images of a canceled bash call", .{memory.tool_images.len});
            types.freeToolImages(alloc, memory.tool_images);
            memory.tool_images = &.{};
        };
        debug_trace.logf("mcp-call", "a canceled bash call leaves its viewed images in its program's registration", .{});
        return;
    }
    // The program's bash call handed its images over as it returned (bash.zig `handOffViewedImages`).
    if (execution.tool_result_memory) |memory| if (memory.tool_images.len > 0) return;
    try attachTakenImages(execution, try tool_bridge.bridge.takeImages(command, alloc));
}

/// Attaches `images` to the result. An empty list attaches nothing.
fn attachTakenImages(execution: *ToolExecutionResult, images: []types.ToolImage) !void {
    if (images.len == 0) return;
    var memory = execution.tool_result_memory orelse types.ToolResultMemory{};
    memory.tool_images = images;
    execution.tool_result_memory = memory;
}

/// Makes the image owner of a bash program when it registers. The owner lives on the heap,
/// since it outlives the bash call that starts the program.
const bridge_image_factory: mcp_call_capability.ImageOwnerFactory = .{
    .context = @ptrCast(&bridge_image_owner_marker),
    .create_fn = createBridgeImageOwner,
};
var bridge_image_owner_marker: u8 = 0;

fn createBridgeImageOwner(_: *anyopaque) anyerror!mcp_call_capability.ImageOwner {
    const store = try std.heap.page_allocator.create(BridgeImages);
    store.* = .{};
    errdefer std.heap.page_allocator.destroy(store);
    return .{
        .context = store,
        .sink = .{ .context = store, .add_fn = BridgeImages.addThroughSink },
        .take_fn = takeOwnedImages,
        .pending_fn = pendingOwnedImages,
        .destroy_fn = destroyOwnedImages,
    };
}

fn takeOwnedImages(context: *anyopaque, alloc: Allocator) anyerror![]types.ToolImage {
    const store: *BridgeImages = @ptrCast(@alignCast(context));
    const io = io_mod.getIo();
    store.lock.lockUncancelable(io);
    defer store.lock.unlock(io);
    const copied = try types.dupeToolImages(alloc, store.images.items.items);
    store.images.deinit();
    store.images = .{ .alloc = std.heap.page_allocator };
    return copied;
}

fn pendingOwnedImages(context: *anyopaque) usize {
    const store: *BridgeImages = @ptrCast(@alignCast(context));
    const io = io_mod.getIo();
    store.lock.lockUncancelable(io);
    defer store.lock.unlock(io);
    return store.images.items.items.len;
}

fn destroyOwnedImages(context: *anyopaque) void {
    const store: *BridgeImages = @ptrCast(@alignCast(context));
    store.deinit();
    std.heap.page_allocator.destroy(store);
}

fn bashToolAvailabilityRefusal(ctx: Context, operation: mcp_call_capability.BashToolRequest) ?[]const u8 {
    return switch (operation) {
        .skill_list, .skill_open => if (ctx.tool_registry.lookup("toolbox") == null or !ctx.profile_allows_skill)
            "The skill tool is not available to this agent."
        else
            null,
        .agent_message, .agent_wait, .agent_status, .agent_stop, .agent_close => if (ctx.tool_registry.lookup("subagent") == null)
            "The subagent tool is not available to this agent."
        else
            null,
        .web_fetch => if (!ctx.profile_allows_web_fetch)
            "The web_fetch tool is not available to this agent."
        else
            null,
        .web_search => if (!ctx.profile_allows_web_search)
            "The web_search tool is not available to this agent."
        else
            null,
        .view => if (!ctx.profile_allows_read_file)
            "The read_file tool is not available to this agent."
        else
            null,
        .ask => if (!ctx.profile_allows_ask_user_question)
            "The ask_user_question tool is not available to this agent."
        else
            null,
        .tty_start, .tty_send, .tty_stop => if (!ctx.profile_allows_shell)
            "The shell tool is not available to this agent."
        else
            null,
    };
}

fn authorizeBridgeBashTool(
    raw: *anyopaque,
    arena: Allocator,
    request_id: []const u8,
    operation: mcp_call_capability.BashToolRequest,
) anyerror!mcp_call_capability.Authorization {
    const state: *McpCallBridgeState = @ptrCast(@alignCast(raw));
    const ctx = state.runtime;
    if (bashToolAvailabilityRefusal(ctx, operation)) |why| return .{ .deny = why };
    const original_call = try bridgeBashToolCall(ctx, arena, request_id, operation);
    // A request this check refuses never reaches a permission prompt, as a direct call does not.
    if (try bridgeRequestRefusal(ctx, arena, operation, original_call)) |text| {
        const refused = try arena.create(BridgeAuthority);
        refused.* = .{ .bash_tool = .{ .ctx = ctx, .operation = operation, .tool_call = original_call, .refusal = text } };
        return .{ .allow = .{ .prepared = refused } };
    }
    var effective_operation = operation;
    var call = original_call;
    const hook_permission: permission_auto_classifier.HookPermission = switch (try runBridgePreToolUse(ctx, arena, original_call)) {
        .deny => |why| return .{ .deny = why },
        .allow => |allowed_hook| blk: {
            if (!std.mem.eql(u8, allowed_hook.updated_call.arguments_json, original_call.arguments_json)) {
                switch (try reconcileUpdatedBridgeBashTool(ctx, arena, request_id, operation, allowed_hook.updated_call)) {
                    .invalid => |why| return .{ .deny = why },
                    .ok => |updated| {
                        effective_operation = updated.operation;
                        call = updated.call;
                    },
                }
            } else {
                call = allowed_hook.updated_call;
            }
            break :blk allowed_hook.permission;
        },
    };
    // A rewritten request meets the same refusals as the original, so the check runs on what will run.
    if (try bridgeRequestRefusal(ctx, arena, effective_operation, call)) |text| {
        const refused = try arena.create(BridgeAuthority);
        refused.* = .{ .bash_tool = .{ .ctx = ctx, .operation = effective_operation, .tool_call = call, .refusal = text } };
        return .{ .allow = .{ .prepared = refused } };
    }
    const allowed = switch (try checkNestedCallWithHookPermission(ctx, arena, call, null, hook_permission)) {
        .allow => |value| value,
        .deny => |why| return .{ .deny = why },
        .needs_person => |why| return if (state.prompt_later) .needs_turn else .{ .deny = why },
        .fail => |why| switch (effective_operation) {
            // Input for a session that has ended: nothing was denied, so it is a tool error, as the
            // shell tool's own interact gives it, with the bash form of the read it names.
            .tty_send => |req| {
                const refused = try arena.create(BridgeAuthority);
                refused.* = .{ .bash_tool = .{ .ctx = ctx, .operation = effective_operation, .tool_call = call, .refusal = try ttySendFailureText(typedDispatchContextForCall(ctx, arena, call), arena, req.session_id, why) } };
                return .{ .allow = .{ .prepared = refused } };
            },
            else => return .{ .deny = why },
        },
    };
    const authority = try arena.create(BridgeAuthority);
    authority.* = .{ .bash_tool = .{
        .ctx = allowed.ctx,
        .operation = effective_operation,
        .tool_call = call,
        .usage = state.usage,
        .images = state.images,
        .execution_authority = allowed.execution_authority,
    } };
    return .{ .allow = .{ .prepared = authority } };
}

const web_search_needs_gateway_text = "web search needs the AI Gateway provider; use web to fetch a page you know.";
const ask_rewrite_not_single_text = "fx tool ask: a hook's rewritten question must be one question with its options.";

const ReconciledBridgeBashTool = union(enum) {
    ok: struct {
        operation: mcp_call_capability.BashToolRequest,
        call: ToolCall,
    },
    invalid: []const u8,
};

fn dupeOptionalStringSlices(arena: Allocator, values: ?[]const []u8) Allocator.Error![]const []const u8 {
    const items = values orelse return &.{};
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *dst| dst.* = try arena.dupe(u8, item);
    return out;
}

fn reconcileUpdatedBridgeBashTool(
    ctx: Context,
    arena: Allocator,
    request_id: []const u8,
    original: mcp_call_capability.BashToolRequest,
    updated_call: ToolCall,
) !ReconciledBridgeBashTool {
    switch (original) {
        .skill_list, .skill_open, .agent_message, .agent_wait, .agent_status, .agent_stop, .agent_close => {
            switch (try bash_tool_requests.parseUpdatedRequest(arena, original, updated_call.arguments_json)) {
                .invalid => |why| return .{ .invalid = why },
                .ok => |updated_op| return .{ .ok = .{
                    .operation = updated_op,
                    .call = try bridgeBashToolCall(ctx, arena, request_id, updated_op),
                } },
            }
        },
        .web_fetch => {
            const dispatch_ctx = typedDispatchContextForCall(ctx, arena, updated_call);
            const decoded = try web_fetch_impl.decode(dispatch_ctx, updated_call.arguments_json);
            var tool_input = switch (decoded) {
                .failure => |reason| return .{ .invalid = reason },
                .input => |value| value,
            };
            defer tool_input.deinit(arena);
            if (try web_fetch_impl.validate(dispatch_ctx, tool_input)) |reason| return .{ .invalid = reason };
            const fetched = tool_input.as(web_fetch_impl.Input).*;
            const updated_op: mcp_call_capability.BashToolRequest = .{ .web_fetch = .{ .url = try arena.dupe(u8, fetched.url) } };
            return .{ .ok = .{
                .operation = updated_op,
                .call = try bridgeBashToolCall(ctx, arena, request_id, updated_op),
            } };
        },
        .view => {
            // A rewritten path goes through the read_file tool's own decode and validation.
            const dispatch_ctx = typedDispatchContextForCall(ctx, arena, updated_call);
            const decoded = try read_file_impl.decode(dispatch_ctx, updated_call.arguments_json);
            var tool_input = switch (decoded) {
                .failure => |reason| return .{ .invalid = reason },
                .input => |value| value,
            };
            defer tool_input.deinit(arena);
            if (try read_file_impl.validate(dispatch_ctx, tool_input)) |reason| return .{ .invalid = reason };
            const read = tool_input.as(read_file_impl.Input).*;
            const updated_op: mcp_call_capability.BashToolRequest = .{ .view = .{ .path = try arena.dupe(u8, read.path) } };
            return .{ .ok = .{
                .operation = updated_op,
                .call = try bridgeBashToolCall(ctx, arena, request_id, updated_op),
            } };
        },
        .ask => {
            // The rewritten arguments must still be one question with its options, as `fx tool ask` sends.
            const single = (try ask_user_question_tool.singleQuestionLabels(arena, updated_call.arguments_json)) orelse
                return .{ .invalid = ask_rewrite_not_single_text };
            const labels = try arena.alloc([]const u8, single.options.len);
            for (single.options, labels) |option, *dst| dst.* = try arena.dupe(u8, option);
            const updated_op: mcp_call_capability.BashToolRequest = .{ .ask = .{
                .question = try arena.dupe(u8, single.question),
                .options = labels,
            } };
            return .{ .ok = .{
                .operation = updated_op,
                .call = try bridgeBashToolCall(ctx, arena, request_id, updated_op),
            } };
        },
        .web_search => {
            if (ctx.web_search_backend == null) return .{ .invalid = web_search_needs_gateway_text };
            const dispatch_ctx = typedDispatchContextForCall(ctx, arena, updated_call);
            const decoded = try web_search_impl.decode(dispatch_ctx, updated_call.arguments_json);
            var tool_input = switch (decoded) {
                .failure => |reason| return .{ .invalid = reason },
                .input => |value| value,
            };
            defer tool_input.deinit(arena);
            if (try web_search_impl.validate(dispatch_ctx, tool_input)) |reason| return .{ .invalid = reason };
            const searched = tool_input.as(web_search_impl.Input).*;
            const updated_op: mcp_call_capability.BashToolRequest = .{ .web_search = .{
                .query = try arena.dupe(u8, searched.query),
                .allowed_domains = try dupeOptionalStringSlices(arena, searched.allowed_domains),
                .blocked_domains = try dupeOptionalStringSlices(arena, searched.blocked_domains),
            } };
            return .{ .ok = .{
                .operation = updated_op,
                .call = try bridgeBashToolCall(ctx, arena, request_id, updated_op),
            } };
        },
        .tty_start, .tty_send, .tty_stop => {
            const dispatch_ctx = typedDispatchContextForCall(ctx, arena, updated_call);
            const decoded = try shell_impl.decode(dispatch_ctx, updated_call.arguments_json);
            var tool_input = switch (decoded) {
                .failure => |reason| return .{ .invalid = reason },
                .input => |value| value,
            };
            defer tool_input.deinit(arena);
            if (try shell_impl.validate(dispatch_ctx, tool_input)) |reason| return .{ .invalid = reason };
            const parsed = shell_impl.bridgedInput(tool_input);
            const updated_op: mcp_call_capability.BashToolRequest = switch (original) {
                .tty_start => blk: {
                    if (parsed.action != .run or !parsed.tty) {
                        return .{ .invalid = "tty start requires a shell run with tty=true." };
                    }
                    const command = parsed.command orelse return .{ .invalid = "tty start requires a command." };
                    break :blk .{ .tty_start = .{
                        .command = try arena.dupe(u8, command),
                        .cwd = try arena.dupe(u8, parsed.cwd orelse ctx.workspace_root),
                    } };
                },
                .tty_send => blk: {
                    if (parsed.action != .interact) {
                        return .{ .invalid = "tty send requires a shell interact action." };
                    }
                    const session_id = parsed.session_id orelse return .{ .invalid = "tty send requires a session_id." };
                    break :blk .{ .tty_send = .{
                        .session_id = try arena.dupe(u8, session_id),
                        .keys = try arena.dupe(u8, parsed.chars orelse ""),
                    } };
                },
                .tty_stop => blk: {
                    if (parsed.action != .stop) {
                        return .{ .invalid = "tty stop requires a shell stop action." };
                    }
                    const session_id = parsed.session_id orelse return .{ .invalid = "tty stop requires a session_id." };
                    break :blk .{ .tty_stop = .{
                        .session_id = try arena.dupe(u8, session_id),
                    } };
                },
                else => unreachable,
            };
            return .{ .ok = .{
                .operation = updated_op,
                .call = try bridgeBashToolCall(ctx, arena, request_id, updated_op),
            } };
        },
    }
}

/// The refusal a bridged request gets before its permission check, as the direct
/// tool gives it: a web request its decode or validation rejects, a search with no
/// backend, and a view whose path the read cannot find ("Path not found", the tool
/// error a direct read_file returns). Null when the request may go on to its check.
/// Safety holds from the permission check stay denials; this only answers what the
/// direct tool answers before any rule or prompt.
fn bridgeRequestRefusal(
    ctx: Context,
    arena: Allocator,
    operation: mcp_call_capability.BashToolRequest,
    call: ToolCall,
) !?[]const u8 {
    const dispatch_ctx = typedDispatchContextForCall(ctx, arena, call);
    switch (operation) {
        .web_fetch => {
            const decoded = try web_fetch_impl.decode(dispatch_ctx, call.arguments_json);
            var tool_input = switch (decoded) {
                .failure => |reason| return reason,
                .input => |value| value,
            };
            defer tool_input.deinit(arena);
            if (try web_fetch_impl.validate(dispatch_ctx, tool_input)) |reason| return reason;
            return null;
        },
        .web_search => {
            if (ctx.web_search_backend == null) return web_search_needs_gateway_text;
            const decoded = try web_search_impl.decode(dispatch_ctx, call.arguments_json);
            var tool_input = switch (decoded) {
                .failure => |reason| return reason,
                .input => |value| value,
            };
            defer tool_input.deinit(arena);
            if (try web_search_impl.validate(dispatch_ctx, tool_input)) |reason| return reason;
            return null;
        },
        .ask => {
            // The same host rule the direct question tool applies: no question context, no question.
            // A subagent's questions go to its parent, which needs no question box here.
            if (!dispatch_ctx.questions_go_to_parent and dispatch_ctx.ask_question_batch == null) return ask_no_question_ui_text;
            const decoded = try ask_user_question_tool.decode(dispatch_ctx, call.arguments_json);
            var tool_input = switch (decoded) {
                .failure => |reason| return reason,
                .input => |value| value,
            };
            defer tool_input.deinit(arena);
            if (try ask_user_question_tool.validate(dispatch_ctx, tool_input)) |reason| return reason;
            return ask_user_question_tool.invalidArgsText(arena, call.arguments_json);
        },
        .tty_start => |req| {
            if (req.command.len > terminal_contracts.max_command_bytes) {
                debug_trace.logf("mcp-call", "tty start refused: command over the limit, dropped bytes={d}", .{req.command.len});
                return try ttyLimitText(arena, "a tty command is", terminal_contracts.max_command_bytes);
            }
            if (ctx.session_child_capability == null or ctx.managed_executions == null) {
                debug_trace.logf("mcp-call", "tty start refused: no saved session, dropped bytes={d}", .{req.command.len});
                return tty_no_saved_session_text;
            }
            return null;
        },
        .tty_send => |req| {
            if (req.keys.len > terminal_contracts.max_write_bytes) {
                debug_trace.logf("mcp-call", "tty send refused: keys over the limit, dropped bytes={d}", .{req.keys.len});
                return try ttyLimitText(arena, "tty keys are", terminal_contracts.max_write_bytes);
            }
            // Only an ID fx already finished, or one that is not this agent's terminal, is refused here. A
            // session whose program ended goes on to the shell tool's interact, which reads its last output.
            if (!shell_impl.ttySessionOpen(dispatch_ctx, req.session_id)) {
                debug_trace.logf("mcp-call", "tty send refused: no unfinished session, dropped bytes={d}", .{req.keys.len});
                return try ttyNotRunningText(arena, req.session_id);
            }
            return null;
        },
        .tty_stop => |req| {
            if (!shell_impl.ttySessionOpen(dispatch_ctx, req.session_id)) return try ttyNotRunningText(arena, req.session_id);
            return null;
        },
        .view => {
            const decoded = try read_file_impl.decode(dispatch_ctx, call.arguments_json);
            var tool_input = switch (decoded) {
                .failure => |reason| return reason,
                .input => |value| value,
            };
            defer tool_input.deinit(arena);
            if (try read_file_impl.validate(dispatch_ctx, tool_input)) |reason| return reason;
            // Direct read_file resolves its target before evaluating rules so an unresolvable path
            // gives "Path not found" (D122). Leave the regular-file check for runBridgeView after
            // permissions so deny rules never leak whether a denied path is a folder or a FIFO.
            const path = tool_input.as(read_file_impl.Input).path;
            const target = pathing.resolveWorkspaceOrExternalPath(arena, ctx.workspace_root, path) catch |err| {
                const failure = (try tool_admission.permissionTargetResolutionFailureMessageTexts(arena, call, err)) orelse return null;
                return failure.model;
            };
            _ = std.Io.Dir.cwd().statFile(io_mod.getIo(), target, .{}) catch |err| {
                const failure = (try tool_admission.permissionTargetResolutionFailureMessageTexts(arena, call, err)) orelse return null;
                return failure.model;
            };
            return null;
        },
        else => return null,
    }
}

fn bridgeBashToolCall(
    ctx: Context,
    arena: Allocator,
    request_id: []const u8,
    operation: mcp_call_capability.BashToolRequest,
) !ToolCall {
    // Only a skill open needs the session's skill locations, so the lookup happens here.
    const skill_target = switch (operation) {
        .skill_open => |req| (try toolbox.skillNamed(arena, ctx.skill_locations, req.name)) orelse req.name,
        else => "",
    };
    return bash_tool_requests.toolCall(arena, request_id, operation, skill_target);
}

const BridgeAuthority = union(enum) {
    file: BridgeFileAuthority,
    bash_tool: struct {
        ctx: Context,
        operation: mcp_call_capability.BashToolRequest,
        tool_call: ToolCall,
        /// Why a web request is refused before its call, as its reply says. Null otherwise.
        refusal: ?[]const u8 = null,
        /// The bash call's usage total, which a bridged search adds to. Null for a refused call.
        usage: ?*BridgeUsage = null,
        /// The bash call's images, which a bridged view adds to. Null for a refused call.
        images: ?mcp_call_capability.ImageSink = null,
        /// The admission's execution authority, which a bridged tty start needs. Null otherwise.
        execution_authority: ?command_admission.ToolExecutionAuthority = null,
    },
};

/// The tool context one `fx mcp call` request of an agent runs in, which the
/// surface that owns the agent built for it from the agent's state at that
/// moment, with its own copy of every value the owner can change or free.
pub const BridgeContext = struct {
    ctx: Context,
    /// No person can answer the agent's prompts now, but one can in a later
    /// turn: an editor between prompt turns, or a subagent between its turns.
    prompt_later: bool = false,
};

/// The permission check and call of one request over `built`, in `arena`, with
/// its row in the opening's group: the group of the shell call that follows
/// its command, and none while no shell call does (`BridgeCallRow.start`),
/// and the user's requests the command started with for automatic review. A
/// surface's `AgentCapability.open` returns it.
pub fn openBridgeRequest(arena: Allocator, built: BridgeContext, opening: mcp_call_capability.Opening) Allocator.Error!mcp_call_capability.Capability {
    const state = try arena.create(McpCallBridgeState);
    state.* = .{ .runtime = built.ctx, .prompt_later = built.prompt_later, .file_ops = opening.file_ops, .usage = opening.usage, .images = opening.images };
    state.runtime.output_chunk_lifecycle_id = if (opening.row) |target| target.shell_call else null;
    state.runtime.output_chunk_presentation_group_id = if (opening.row) |target| target.group else null;
    state.runtime.root_user_intent_context = opening.root_user_intent_context;
    // The agent's end stops the check's review and prompt; a call reads its
    // own cancel (`runBridgeCall`). A review the agent set up holds the
    // turn's cancel, which no request follows.
    if (opening.cancel) |cancel| {
        state.runtime.cancel_flag = cancel;
        state.runtime.auto_classifier.provider_input.cancel_flag = cancel;
    }
    return state.capability();
}

/// Checks a bridge call as the agent's own call of an MCP tool it never
/// selected: the tool must resolve for this agent, and the call then meets
/// the configured and saved rules, the prompt, and automatic review, which
/// sees exactly this call.
fn authorizeBridgeCall(
    raw: *anyopaque,
    arena: Allocator,
    request_id: []const u8,
    tool: []const u8,
    arguments_json: []const u8,
) anyerror!mcp_call_capability.Authorization {
    const state: *McpCallBridgeState = @ptrCast(@alignCast(raw));
    const ctx = state.runtime;
    if (ctx.tool_registry.lookup(tool) != null) {
        return .{ .deny = try arena.print("{f} is a built-in tool; fx mcp call runs MCP tools only.", .{text_utils.terminalSafe(tool)}) };
    }
    const resolved = switch (try resolveBridgeTool(ctx, arena, tool)) {
        .found => |found| found,
        .refused => |why| return .{ .deny = why },
    };
    const call: ToolCall = .{ .id = request_id, .name = tool, .arguments_json = arguments_json };
    return switch (try checkNestedCall(ctx, arena, call, resolved)) {
        .allow => .{ .allow = .{ .binding = resolved.mcp_binding } },
        .deny, .fail => |why| .{ .deny = why },
        .needs_person => |why| if (state.prompt_later) .needs_turn else .{ .deny = why },
    };
}

/// What `fx mcp call` and `fx mcp call help` hear for an MCP tool: the tool, or why the agent may not use it.
const BridgeTool = union(enum) {
    found: tool_mcp_runtime.SelectedTool,
    /// Terminal-safe words for the command's output.
    refused: []const u8,
};

/// Resolves the tool a command names, as `toolbox {open}` does, so the reason a tool that exists can't be used
/// now, such as its server needing a login or being down, reaches the command in the same words. A tool fx has
/// none of for this agent, one outside its view or denied in its mode included, is the same answer on every path.
fn resolveBridgeTool(ctx: Context, arena: Allocator, tool: []const u8) !BridgeTool {
    return switch (try lookupToolboxMcpTool(ctx, arena, tool)) {
        .found => |found| .{ .found = found.tool },
        .rejected => |why| .{ .refused = try arena.print("{f}", .{text_utils.terminalSafe(why)}) },
        // As `toolbox {open}` says it: a subagent whose view the servers changed under hears why, not that the tool is gone.
        .missing => .{ .refused = if (types.isMcpToolName(tool) and mcpAccessChanged(ctx))
            try arena.print("{f}", .{text_utils.terminalSafe((try staleViewRefusalTexts(arena, tool)).model)})
        else
            try noMcpToolText(arena, tool) },
    };
}

/// What a command hears when fx has no MCP tool by that name for this agent; `fx mcp call` and `fx mcp call
/// help` both say it, and the way on is the command's own search, which a command can run.
fn noMcpToolText(arena: Allocator, tool: []const u8) Allocator.Error![]const u8 {
    return arena.print("No MCP tool named {f} is available to this agent. Find tool names with fx mcp call search.", .{text_utils.terminalSafe(tool)});
}

/// What a bridge file change was decided to do, kept from its check to its call
/// step in `Authorization.allow.prepared`. The handler owns it, in the
/// connection arena.
const BridgeFileAuthority = union(enum) {
    /// The change failed before any check. The call step shows its row as failed,
    /// reports `text`, and applies nothing.
    failed: struct { tool: []const u8, path: []const u8, text: []const u8 },
    /// The check allowed the change, which the call step applies as `call`.
    allowed: struct {
        call: ToolCall,
        execution: file_mutation_contract.FileExecutionAuthorization,
        /// The change's blocks, for the failure wording: 1 for a write.
        block_count: usize,
    },
};

fn normalizeBridgeFilePath(arena: Allocator, workspace_root: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (!std.Io.Dir.path.isAbsolute(path)) return path;
    const resolved = try std.Io.Dir.path.resolveAlloc(arena, &.{path});
    const resolved_root = if (std.Io.Dir.path.isAbsolute(workspace_root))
        try std.Io.Dir.path.resolveAlloc(arena, &.{workspace_root})
    else
        workspace_root;
    return pathing.workspaceRelative(resolved_root, resolved);
}

fn normalizeBridgeFileRequest(
    arena: Allocator,
    workspace_root: []const u8,
    file: mcp_call_capability.FileRequest,
) Allocator.Error!mcp_call_capability.FileRequest {
    return switch (file) {
        .edit => |value| .{ .edit = .{
            .path = try normalizeBridgeFilePath(arena, workspace_root, value.path),
            .blocks = value.blocks,
        } },
        .write => |value| .{ .write = .{
            .path = try normalizeBridgeFilePath(arena, workspace_root, value.path),
            .content = value.content,
        } },
    };
}

/// Runs lifecycle and user `PreToolUse` hooks for one bridged tool call.
fn runBridgePreToolUse(ctx: Context, arena: Allocator, call: ToolCall) !runtime_user_hooks.NestedPreToolUseResult {
    return runtime_user_hooks.runNestedPreToolUse(arena, .{
        .lifecycle = .{
            .view = ctx.lifecycle_view,
            .scope = ctx.lifecycle_scope,
            .outcome_allocator = arena,
            .user_hooks = ctx.user_hooks,
            .trust_required = ctx.hook_trust_required,
            .parent_session_id = if (ctx.agent_trace) |trace| trace.parent_session_id else null,
            .program_identity = ctx.program_identity,
        },
        .turn_id = ctx.user_turn_id,
        .cancel_flag = ctx.cancel_flag,
        .permission_mode = ctx.permission_mode,
        .notice_ctx = ctx.hook_notice_ctx,
        .push_hook_notice = ctx.push_hook_notice,
    }, call);
}

/// Checks a bridge file change as the agent's own `edit_file` or `write_file`
/// call: profile tool availability, `PreToolUse` hooks, rules, prompt, and
/// automatic review, which see this exact call (`checkNestedCall` does the same
/// for MCP calls).
fn authorizeBridgeFile(
    raw: *anyopaque,
    arena: Allocator,
    request_id: []const u8,
    file: mcp_call_capability.FileRequest,
) anyerror!mcp_call_capability.Authorization {
    const state: *McpCallBridgeState = @ptrCast(@alignCast(raw));
    const ctx = state.runtime;
    switch (file) {
        .edit => if (!ctx.profile_allows_edit_file) return .{ .deny = "The edit_file tool is not available to this agent." },
        .write => if (!ctx.profile_allows_write_file) return .{ .deny = "The write_file tool is not available to this agent." },
    }
    const normalized_file = try normalizeBridgeFileRequest(arena, ctx.workspace_root, file);
    const original_call = try bridgeFileToolCall(arena, request_id, normalized_file);
    var hook_permission: permission_auto_classifier.HookPermission = .none;
    var call = original_call;
    var effective_file = normalized_file;
    switch (try runBridgePreToolUse(ctx, arena, original_call)) {
        .deny => |why| return .{ .deny = why },
        .allow => |allowed| {
            hook_permission = allowed.permission;
            if (!std.mem.eql(u8, allowed.updated_call.arguments_json, original_call.arguments_json)) {
                effective_file = parseUpdatedBridgeFileRequest(arena, ctx.workspace_root, normalized_file, allowed.updated_call.arguments_json) catch {
                    return .{ .deny = "A PreToolUse hook returned invalid input for this file change." };
                };
                call = try bridgeFileToolCall(arena, request_id, effective_file);
            }
        },
    }
    const block_count: usize = switch (effective_file) {
        .edit => |value| value.blocks.len,
        .write => 1,
    };
    const input = try bridgeFileMutationInput(arena, effective_file);
    var check = ctx;
    var review_turn = try nestedReviewTurn(ctx, arena, call);
    review_turn.hook_permission = hook_permission;
    check.permission_review_turn = review_turn;
    const decided = try tool_admission.requestDecodedFileMutationPermission(
        check.admissionInput(),
        arena,
        call,
        input,
        ctx.permission_mode,
        ctx.session_grants,
    );
    const outcome = switch (decided) {
        .tool_failure => |reason| return failedBridgeFile(arena, call.name, bridgeFilePath(effective_file), reason, block_count),
        .outcome => |value| value,
    };
    if (outcome.tool_failure) |reason| return failedBridgeFile(arena, call.name, bridgeFilePath(effective_file), reason, block_count);
    if (outcome.decision.isDenied() or outcome.execution_authority == null) {
        if (outcome.feedback) |message| return .{ .deny = message };
        const reason = outcome.denial_reason orelse outcome.decision.denialReason() orelse .user_denied;
        return .{ .deny = try tool_result_errors.permissionDenialText(
            arena,
            call.name,
            reason,
            if (outcome.auto_review_result) |result| result.rationale else null,
            outcome.auto_review_failure,
        ) };
    }
    const execution = switch (outcome.execution_authority.?) {
        .file_mutation => |value| value,
        else => return .{ .deny = "fx tool edit and write did not get file authority." },
    };
    const authority = try arena.create(BridgeAuthority);
    authority.* = .{ .file = .{ .allowed = .{ .call = call, .execution = execution, .block_count = block_count } } };
    return .{ .allow = .{ .prepared = authority } };
}

/// The authorization of a change that failed before its check. A multi-block
/// failure says that nothing was applied.
fn failedBridgeFile(arena: Allocator, tool: []const u8, path: []const u8, reason: []const u8, block_count: usize) !mcp_call_capability.Authorization {
    const authority = try arena.create(BridgeAuthority);
    authority.* = .{ .file = .{ .failed = .{
        .tool = tool,
        .path = path,
        .text = try failureWithBlockNote(arena, reason, block_count),
    } } };
    return .{ .allow = .{ .prepared = authority } };
}

fn bridgeFilePath(file: mcp_call_capability.FileRequest) []const u8 {
    return switch (file) {
        .edit => |value| value.path,
        .write => |value| value.path,
    };
}

fn failureWithBlockNote(arena: Allocator, reason: []const u8, block_count: usize) ![]const u8 {
    if (block_count <= 1) return reason;
    return arena.print("{s}\nNo block was applied, so the file is unchanged.", .{reason});
}

/// The one tool call a bridge file change stands for: `edit_file` or
/// `write_file`, with the canonical JSON of the request. The check and the apply
/// both see this call, so a changed request is a different action.
fn bridgeFileToolCall(arena: Allocator, request_id: []const u8, file: mcp_call_capability.FileRequest) !ToolCall {
    var out: std.Io.Writer.Allocating = .init(arena);
    switch (file) {
        .edit => |value| {
            try out.writer.writeAll("{\"path\":");
            try std.json.Stringify.value(value.path, .{}, &out.writer);
            if (value.blocks.len == 1) {
                try out.writer.writeAll(",\"old_string\":");
                try std.json.Stringify.value(value.blocks[0].search, .{}, &out.writer);
                try out.writer.writeAll(",\"new_string\":");
                try std.json.Stringify.value(value.blocks[0].replace, .{}, &out.writer);
                try out.writer.writeByte('}');
            } else {
                try out.writer.writeAll(",\"blocks\":[");
                for (value.blocks, 0..) |block, index| {
                    if (index > 0) try out.writer.writeByte(',');
                    try out.writer.writeAll("{\"search\":");
                    try std.json.Stringify.value(block.search, .{}, &out.writer);
                    try out.writer.writeAll(",\"replace\":");
                    try std.json.Stringify.value(block.replace, .{}, &out.writer);
                    try out.writer.writeByte('}');
                }
                try out.writer.writeAll("]}");
            }
            return .{ .id = request_id, .name = "edit_file", .arguments_json = out.written() };
        },
        .write => |value| {
            try out.writer.writeAll("{\"path\":");
            try std.json.Stringify.value(value.path, .{}, &out.writer);
            try out.writer.writeAll(",\"content\":");
            try std.json.Stringify.value(value.content, .{}, &out.writer);
            try out.writer.writeByte('}');
            return .{ .id = request_id, .name = "write_file", .arguments_json = out.written() };
        },
    }
}

fn parseUpdatedBridgeFileRequest(
    arena: Allocator,
    workspace_root: []const u8,
    original: mcp_call_capability.FileRequest,
    updated_args_json: []const u8,
) !mcp_call_capability.FileRequest {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, updated_args_json, .{});
    if (parsed != .object) return error.InvalidUpdatedFileInput;
    const path_val = parsed.object.get("path") orelse return error.InvalidUpdatedFileInput;
    if (path_val != .string or path_val.string.len == 0) return error.InvalidUpdatedFileInput;
    const normalized_path = try normalizeBridgeFilePath(arena, workspace_root, path_val.string);
    switch (original) {
        .write => {
            const content_val = parsed.object.get("content") orelse return error.InvalidUpdatedFileInput;
            if (content_val != .string) return error.InvalidUpdatedFileInput;
            return .{ .write = .{ .path = normalized_path, .content = content_val.string } };
        },
        .edit => {
            if (parsed.object.get("old_string")) |old_val| {
                const new_val = parsed.object.get("new_string") orelse return error.InvalidUpdatedFileInput;
                if (old_val != .string or new_val != .string) return error.InvalidUpdatedFileInput;
                const blocks = try arena.alloc(tool_bridge.edit_blocks.Edit, 1);
                blocks[0] = .{ .search = old_val.string, .replace = new_val.string };
                return .{ .edit = .{ .path = normalized_path, .blocks = blocks } };
            }
            const blocks_val = parsed.object.get("blocks") orelse return error.InvalidUpdatedFileInput;
            if (blocks_val != .array or blocks_val.array.items.len == 0 or blocks_val.array.items.len > tool_bridge.edit_blocks.max_blocks) {
                return error.InvalidUpdatedFileInput;
            }
            const blocks = try arena.alloc(tool_bridge.edit_blocks.Edit, blocks_val.array.items.len);
            for (blocks_val.array.items, blocks) |item, *dst| {
                if (item != .object) return error.InvalidUpdatedFileInput;
                const search_val = item.object.get("search") orelse return error.InvalidUpdatedFileInput;
                const replace_val = item.object.get("replace") orelse return error.InvalidUpdatedFileInput;
                if (search_val != .string or replace_val != .string) return error.InvalidUpdatedFileInput;
                dst.* = .{ .search = search_val.string, .replace = replace_val.string };
            }
            return .{ .edit = .{ .path = normalized_path, .blocks = blocks } };
        },
    }
}

/// The file change a bridge request names. Its strings are copies in `arena`,
/// so they need not outlive the request's bytes.
fn bridgeFileMutationInput(arena: Allocator, file: mcp_call_capability.FileRequest) !file_mutation_contract.FileMutationInput {
    return switch (file) {
        .edit => |value| blk: {
            const edits = try arena.alloc(file_mutation_contract.Replacement, value.blocks.len);
            for (value.blocks, edits) |block, *replacement| {
                replacement.* = .{
                    .old_string = try arena.dupe(u8, block.search),
                    .new_string = try arena.dupe(u8, block.replace),
                };
            }
            break :blk .{ .edit = .{
                .path = try arena.dupe(u8, value.path),
                .edits = edits,
                .wording = .edit,
            } };
        },
        .write => |value| .{ .write = .{
            .path = try arena.dupe(u8, value.path),
            .content = try arena.dupe(u8, value.content),
        } },
    };
}

/// Applies a bridge file change that its check allowed, through the same
/// execution the agent's own `edit_file` or `write_file` call uses.
fn runBridgeFileCall(
    ctx: Context,
    arena: Allocator,
    request_id: []const u8,
    authority: *BridgeFileAuthority,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    const allowed = switch (authority.*) {
        .failed => |value| return failedBridgeFileRow(ctx, arena, request_id, value.tool, value.path, value.text),
        .allowed => |*value| value,
    };
    if (cancel.load(.acquire)) {
        return .{ .status = .failed, .bytes = "The change was cancelled before it started; nothing was applied." };
    }
    // A check that needed no prompt did not prepare the change, so it is prepared
    // here, and a block that is not found fails now, before anything is applied.
    if (allowed.execution.prepared == null) {
        switch (try file_mutation.prepare(
            arena,
            allowed.call,
            allowed.execution.input,
            allowed.execution.policy_targets,
            allowed.execution.edit_failure_detail,
        )) {
            .semantic_failure => |reason| return failedBridgeFileRow(
                ctx,
                arena,
                request_id,
                allowed.call.name,
                allowed.execution.input.path(),
                try failureWithBlockNote(arena, reason, allowed.block_count),
            ),
            .prepared => |prepared| allowed.execution.prepared = prepared,
        }
    }
    const prepared = allowed.execution.prepared.?;
    const shown = try fileRowFor(ctx, arena, allowed.call.name, prepared.display_path);
    const row = BridgeCallRow.startFile(ctx, arena, request_id, allowed.call.name, shown);
    const failed_texts = try failedRowTexts(arena, shown.path);
    // The result takes its own allocator: execution needs two different ones.
    var result_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer result_arena.deinit();
    const result = file_mutation_execution.execute(.{
        .call_allocator = arena,
        .result_allocator = result_arena.allocator(),
        .call = allowed.call,
        .authorization = allowed.execution,
        .maybe_cancel_flag = cancel,
    }) catch |err| {
        if (row) |value| value.finishFile(.failed, failed_texts);
        return .{
            .status = .failed,
            .bytes = try arena.print("The change failed: {s}", .{@errorName(err)}),
        };
    };
    if (result.status != .success) {
        if (row) |value| value.finishFile(.failed, failed_texts);
        return .{ .status = .tool_error, .bytes = try arena.dupe(u8, result.model_output) };
    }
    if (result.committed_file_handoff) |handoff| publishBridgeFileChange(ctx, shown.path, handoff);
    const noop = file_mutation_contract.preparedMutationIsNoop(prepared);
    const additions = if (noop) 0 else prepared.preview.additions;
    const deletions = if (noop) 0 else prepared.preview.deletions;
    if (row) |value| value.finishFile(.completed, try completedRowTexts(ctx, arena, allowed.call.name, shown.path, additions, deletions));
    if (noop) {
        return .{ .status = .ok, .bytes = try arena.dupe(u8, result.model_output) };
    }
    const verb = if (prepared.kind == .write) "wrote" else "edited";
    return .{ .status = .ok, .bytes = try bridgeChangeReply(
        arena,
        verb,
        prepared.display_path,
        prepared.preview.additions,
        prepared.preview.deletions,
    ) };
}

fn runBridgeBashToolCall(
    ctx: Context,
    arena: Allocator,
    request_id: []const u8,
    operation: mcp_call_capability.BashToolRequest,
    tool_call: ToolCall,
    refusal: ?[]const u8,
    usage: ?*BridgeUsage,
    images: ?mcp_call_capability.ImageSink,
    execution_authority: ?command_admission.ToolExecutionAuthority,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    const info = try bashToolRowInfo(arena, ctx.nested_tool_registry orelse ctx.tool_registry, operation);
    const row = BridgeCallRow.startAction(ctx, arena, request_id, info.tool, tool_call.arguments_json, info.action);
    var web_progress: BridgeWebProgress = undefined;
    const run_ctx = withBridgeWebProgress(ctx, if (row) |value| blk: {
        web_progress = .{ .row = value };
        break :blk &web_progress;
    } else null);
    if (cancel.load(.acquire)) {
        if (row) |value| value.finishAction(arena, .cancelled);
        debug_trace.logf("mcp-call", "request={s} dropped {s} before it started: canceled", .{ request_id, @tagName(operation) });
        return .{ .status = .failed, .bytes = "Cancelled before starting." };
    }
    if (refusal) |text| {
        if (row) |value| value.finishAction(arena, .failed);
        debug_trace.logf("mcp-call", "request={s} refused {s} before its permission check", .{ request_id, @tagName(operation) });
        return .{ .status = .tool_error, .bytes = text };
    }
    const outcome = executeBridgeBashToolOperation(run_ctx, arena, operation, tool_call, usage, images, execution_authority, cancel) catch |err| {
        if (row) |value| value.finishAction(arena, if (err == error.Cancelled or cancel.load(.acquire)) .cancelled else .failed);
        if (err == error.Cancelled) {
            debug_trace.logf("mcp-call", "request={s} dropped {s} while it ran: canceled", .{ request_id, @tagName(operation) });
            return .{ .status = .failed, .bytes = "Cancelled." };
        }
        return err;
    };
    if (row) |value| {
        if (cancel.load(.acquire)) {
            value.finishAction(arena, .cancelled);
        } else if (outcome.status == .busy) {
            value.finishActionBusy(arena);
        } else {
            value.finishAction(arena, switch (outcome.status) {
                .ok => .completed,
                .tool_error, .failed, .busy, .too_large => .failed,
            });
        }
    }
    return outcome;
}

/// `ctx` whose web search and fetch progress goes to `relay`'s row, and nowhere
/// when the request shows no row, such as while no shell call follows its
/// command. The host's own progress callbacks name the call in the turn that
/// runs when the progress comes, but a request can outlive its turn, and one
/// with no row names a call the transcript never opened; either is an unknown
/// lifecycle (`applyProgressLifecycle`).
fn withBridgeWebProgress(ctx: Context, relay: ?*BridgeWebProgress) Context {
    var routed = ctx;
    routed.web_search_progress_ctx = if (relay) |value| @ptrCast(value) else null;
    routed.on_web_search_progress = if (relay != null) BridgeWebProgress.onSearch else null;
    routed.web_fetch_progress_ctx = if (relay) |value| @ptrCast(value) else null;
    routed.on_web_fetch_progress = if (relay != null) BridgeWebProgress.onFetch else null;
    return routed;
}

/// Shows a bridged web request's progress on its own row, by the row's id.
const BridgeWebProgress = struct {
    row: BridgeCallRow,

    /// Holds one progress line: its query or address is clipped to fewer bytes.
    const line_bytes = 1024;

    fn onSearch(raw: *anyopaque, _: []const u8, progress: types.WebSearchProgress) void {
        const self: *BridgeWebProgress = @ptrCast(@alignCast(raw));
        var buffer: [line_bytes]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        self.show(tool_presentation.formatWebSearchProgressPlain(fixed.allocator(), progress));
    }

    fn onFetch(raw: *anyopaque, _: []const u8, progress: types.WebFetchProgress) void {
        const self: *BridgeWebProgress = @ptrCast(@alignCast(raw));
        var buffer: [line_bytes]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        self.show(tool_presentation.formatWebFetchProgressPlain(fixed.allocator(), progress));
    }

    fn show(self: BridgeWebProgress, line: Allocator.Error![]u8) void {
        const text = line catch |err| {
            debug_trace.logf("mcp-call", "request={s} progress not shown err={s}", .{ self.row.id.call_id, @errorName(err) });
            return;
        };
        self.row.publisher.push(.{ .progress = .{ .id = self.row.id, .text = text } }) catch |err| {
            debug_trace.logf("mcp-call", "request={s} progress not shown err={s}", .{ self.row.id.call_id, @errorName(err) });
        };
    }
};

/// A bridged web call's row: the web tool's own running and done labels, from its
/// registered spec, so it reads as a direct call's row does. Its failed label is
/// the one every non-subagent failed call uses, so the transcript writes the verb
/// once, as "Couldn't fetch <target>".
fn toolSpecRowAction(specs: tool_dispatch.Registry, name: []const u8, target: []const u8) !BridgeCallRow.ActionRow {
    const spec = specs.lookup(name);
    return .{
        .activity_kind = .read,
        .running_label = if (spec) |tool| tool.action_label else "",
        .done_label = if (spec) |tool| tool.completed_action_label else "",
        .failed_label = try tool_presentation.subagentFailureLabel(.{ .id = "", .name = name, .arguments_json = "" }, ""),
        .target = target,
    };
}

fn bashToolRowInfo(arena: Allocator, specs: tool_dispatch.Registry, operation: mcp_call_capability.BashToolRequest) !struct {
    tool: []const u8,
    action: BridgeCallRow.ActionRow,
} {
    return switch (operation) {
        .skill_list => .{
            .tool = "skill",
            .action = .{
                .activity_kind = .list,
                .running_label = "Listing skills",
                .done_label = "Listed skills",
                .failed_label = "Failed skill list",
                .target = "",
            },
        },
        .skill_open => |req| .{
            .tool = "skill",
            .action = .{
                .activity_kind = .read,
                .running_label = "Reading skill",
                .done_label = "Read skill",
                .failed_label = "Failed skill",
                .target = try rowPath(arena, req.name),
            },
        },
        .agent_message => |req| .{
            .tool = "subagent",
            .action = .{
                .activity_kind = .subagent,
                .running_label = "Messaging subagent",
                .done_label = "Messaged subagent",
                .failed_label = "Failed subagent",
                .target = try rowPath(arena, req.agent),
            },
        },
        .agent_wait => .{
            .tool = "subagent",
            .action = .{
                .activity_kind = .subagent,
                .running_label = "Waiting for subagents",
                .done_label = "Waited for subagents",
                .failed_label = "Failed subagent wait",
                .target = "",
            },
        },
        .agent_status => |agent| .{
            .tool = "subagent",
            .action = .{
                .activity_kind = .subagent,
                .running_label = "Checking subagent",
                .done_label = "Checked subagent",
                .failed_label = "Failed subagent status",
                .target = if (agent) |name| try rowPath(arena, name) else "",
            },
        },
        .agent_stop => |agent| .{
            .tool = "subagent",
            .action = .{
                .activity_kind = .subagent,
                .running_label = "Stopping subagent",
                .done_label = "Stopped subagent",
                .failed_label = "Failed stopping subagent",
                .target = try rowPath(arena, agent),
            },
        },
        .agent_close => |agent| .{
            .tool = "subagent",
            .action = .{
                .activity_kind = .subagent,
                .running_label = "Closing subagent",
                .done_label = "Closed subagent",
                .failed_label = "Failed closing subagent",
                .target = try rowPath(arena, agent),
            },
        },
        .ask => |req| .{
            .tool = "ask_user_question",
            .action = try toolSpecRowAction(specs, "ask_user_question", try inlineRowTarget(arena, req.question)),
        },
        .view => |req| .{
            .tool = "read_file",
            .action = try toolSpecRowAction(specs, "read_file", try inlineRowTarget(arena, req.path)),
        },
        .tty_start => |req| .{
            .tool = "shell",
            .action = try toolSpecRowAction(specs, "shell", try inlineRowTarget(arena, req.command)),
        },
        .tty_send => |req| .{
            .tool = "shell",
            .action = try toolSpecRowAction(specs, "shell", try inlineRowTarget(arena, req.session_id)),
        },
        .tty_stop => |req| .{
            .tool = "shell",
            .action = try toolSpecRowAction(specs, "shell", try inlineRowTarget(arena, req.session_id)),
        },
        .web_fetch => |req| blk: {
            // Redact credentials and signed query values before building any row or saved summary (RULES.md R1.8, R4.8).
            const display_url = try url_reader.displayAlloc(arena, req.url);
            break :blk .{
                .tool = "web_fetch",
                .action = try toolSpecRowAction(specs, "web_fetch", try inlineRowTarget(arena, display_url)),
            };
        },
        .web_search => |req| .{
            .tool = "web_search",
            .action = try toolSpecRowAction(specs, "web_search", try inlineRowTarget(arena, req.query)),
        },
    };
}

fn executeBridgeBashToolOperation(
    ctx: Context,
    arena: Allocator,
    operation: mcp_call_capability.BashToolRequest,
    tool_call: ToolCall,
    usage: ?*BridgeUsage,
    images: ?mcp_call_capability.ImageSink,
    execution_authority: ?command_admission.ToolExecutionAuthority,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    return switch (operation) {
        .tty_start => if (comptime tool_bridge.supported)
            runBridgeTty(ctx, arena, tool_call, .start, execution_authority, cancel)
        else
            .{ .status = .failed, .bytes = mcp_call_capability.file_tool_unavailable_text },
        .tty_send => if (comptime tool_bridge.supported)
            runBridgeTty(ctx, arena, tool_call, .send, execution_authority, cancel)
        else
            .{ .status = .failed, .bytes = mcp_call_capability.file_tool_unavailable_text },
        .tty_stop => if (comptime tool_bridge.supported)
            runBridgeTty(ctx, arena, tool_call, .stop, execution_authority, cancel)
        else
            .{ .status = .failed, .bytes = mcp_call_capability.file_tool_unavailable_text },
        .skill_list => runBridgeSkillList(ctx, arena),
        .skill_open => |req| runBridgeSkillOpen(ctx, arena, req, cancel),
        .agent_message, .agent_wait, .agent_status, .agent_stop, .agent_close => runBridgeAgentCall(ctx, arena, tool_call, cancel),
        .web_fetch => runBridgeWebFetch(ctx, arena, tool_call, cancel),
        .web_search => runBridgeWebSearch(ctx, arena, tool_call, usage, cancel),
        .ask => if (comptime tool_bridge.supported)
            runBridgeAsk(ctx, arena, tool_call, cancel)
        else
            .{ .status = .failed, .bytes = mcp_call_capability.file_tool_unavailable_text },
        .view => |req| if (comptime tool_bridge.supported)
            runBridgeView(ctx, arena, tool_call, req.path, images, cancel)
        else
            .{ .status = .failed, .bytes = mcp_call_capability.file_tool_unavailable_text },
    };
}

const ask_no_question_ui_text = "this host has no question UI, so fx cannot ask the person here. Ask in your reply instead.";
const question_watch_poll_ns: u64 = 10 * std.time.ns_per_ms;

/// Withdraws the question a bridged ask shows once its request is canceled (AskWait.tla
/// QuestionEndsWhenGone). It polls the request's cancel flag until `done` is set; the
/// handler awaits it on every path, so no watch outlives its question.
const QuestionWatch = struct {
    worker: *WorkerRuntime,
    ticket: WorkerRuntime.QuestionTicket,
    cancel: *std.atomic.Value(bool),
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *QuestionWatch) void {
        while (!self.done.load(.acquire)) {
            if (self.cancel.load(.acquire) and self.worker.cancelQuestionTicket(self.ticket)) {
                debug_trace.logf("mcp-call", "a question shown for a canceled bash call was withdrawn", .{});
                return;
            }
            io_mod.sleep(question_watch_poll_ns);
        }
    }
};

const TicketedQuestion = struct {
    worker: *WorkerRuntime,
    ticket: WorkerRuntime.QuestionTicket,
    /// The bridged call's cancel flag: set when its program ends, so no answer is accepted after that.
    gate: *const std.atomic.Value(bool),

    fn request(
        raw_ctx: ?*anyopaque,
        response_alloc: Allocator,
        entries: []const types.QuestionBatchEntry,
    ) Allocator.Error!?[][]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
        const worker_alloc = std.heap.c_allocator;
        const worker_answers = try self.worker.requestQuestionBatchAnswerBlockingWithTicketGated(worker_alloc, entries, self.ticket, self.gate);
        defer freeQuestionAnswers(worker_alloc, worker_answers);

        const answers = worker_answers orelse return null;
        return try dupeQuestionAnswers(response_alloc, answers);
    }
};

/// Runs a bridged `ask` request as the direct question tool runs it: the question goes to the
/// session's question slot through the worker, and the first answer is the call's output. A
/// canceled or withdrawn question ends the call with error.Cancelled, whose text is "Cancelled.".
fn runBridgeAsk(
    ctx: Context,
    arena: Allocator,
    tool_call: ToolCall,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    const dispatch_ctx = typedDispatchContextForCall(ctx, arena, tool_call);
    // A subagent's questions go to its parent, as its native `ask_user_question` sends them.
    if (dispatch_ctx.questions_go_to_parent) return runBridgeAskThroughParent(ctx, arena, tool_call, cancel);
    const request = dispatch_ctx.ask_question_batch orelse return .{ .status = .tool_error, .bytes = ask_no_question_ui_text };
    const io = io_mod.getIo();
    const use_worker_ticket = request == requestQuestionBatchWithWorker and dispatch_ctx.ask_question_ctx == @as(?*anyopaque, ctx.worker);
    const ticket = if (use_worker_ticket) ctx.worker.nextQuestionTicket() else 0;
    var watch = QuestionWatch{ .worker = ctx.worker, .ticket = ticket, .cancel = cancel };
    var watcher = std.Io.concurrent(io, QuestionWatch.run, .{&watch}) catch |err| blk: {
        debug_trace.logf("mcp-call", "bridged ask runs without a cancel watch err={s}", .{@errorName(err)});
        break :blk null;
    };
    defer if (watcher) |*task| {
        watch.done.store(true, .release);
        task.await(io);
    };
    var ticketed = TicketedQuestion{ .worker = ctx.worker, .ticket = ticket, .gate = cancel };
    const answer = try ask_user_question_tool.requestPlainAnswer(arena, tool_call.arguments_json, .{
        .ctx = if (use_worker_ticket) @ptrCast(&ticketed) else dispatch_ctx.ask_question_ctx,
        .response_alloc = arena,
        .request = if (use_worker_ticket) TicketedQuestion.request else request,
    });
    return switch (answer) {
        .answered => |text| .{ .status = .ok, .bytes = text },
        .cancelled => error.Cancelled,
        .invalid => |text| .{ .status = .tool_error, .bytes = text },
    };
}

const view_not_image_text = "the file is not an image fx can attach. Read text files with cat, sed, or rg.";

/// Runs a bridged `view` request as the read_file tool runs it: the same decode,
/// validation, and call. The image it reads joins the bash call's images. A result
/// with no image is a tool error that names the next step.
fn runBridgeView(
    ctx: Context,
    arena: Allocator,
    tool_call: ToolCall,
    path: []const u8,
    images: ?mcp_call_capability.ImageSink,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    const sink = images orelse return .{ .status = .failed, .bytes = mcp_call_capability.file_tool_unavailable_text };
    var dispatch_ctx = typedDispatchContextForCall(ctx, arena, tool_call);
    dispatch_ctx.cancel_flag = cancel;
    const decoded = try read_file_impl.decode(dispatch_ctx, tool_call.arguments_json);
    var tool_input = switch (decoded) {
        .failure => |reason| return .{ .status = .tool_error, .bytes = reason },
        .input => |value| value,
    };
    defer tool_input.deinit(arena);
    if (try read_file_impl.validate(dispatch_ctx, tool_input)) |reason| return .{ .status = .tool_error, .bytes = reason };
    if (pathing.resolveWorkspaceOrExternalPath(arena, ctx.workspace_root, path)) |target| {
        if (std.Io.Dir.cwd().statFile(io_mod.getIo(), target, .{})) |stat| {
            // A folder or a FIFO is not an image, and a FIFO would block the read; checked here after permissions.
            if (stat.kind != .file) return .{
                .status = .tool_error,
                .bytes = try arena.print("{f} is not a regular file. view takes an image file; list a folder with ls or rg --files.", .{text_utils.terminalSafe(path)}),
            };
        } else |err| {
            if (try tool_admission.permissionTargetResolutionFailureMessageTexts(arena, tool_call, err)) |failure| {
                return .{ .status = .tool_error, .bytes = failure.model };
            }
        }
    } else |err| {
        if (try tool_admission.permissionTargetResolutionFailureMessageTexts(arena, tool_call, err)) |failure| {
            return .{ .status = .tool_error, .bytes = failure.model };
        }
    }
    var result = try read_file_impl.call(dispatch_ctx, tool_input);
    defer result.deinit(dispatch_ctx.allocator);
    const rich = switch (result) {
        .rich => |value| value,
        .failure => |text| return .{ .status = .tool_error, .bytes = try arena.dupe(u8, text) },
        // read_file answers an image it cannot attach, over the byte or pixel limit, as success text.
        // view gives that image its own reason and no read_file markup; anything else is not an image.
        .success => return .{
            .status = .tool_error,
            .bytes = (try imageNotAttachedText(ctx, arena, path)) orelse view_not_image_text,
        },
    };
    if (rich.images.len == 0) return .{ .status = .tool_error, .bytes = try arena.dupe(u8, rich.text) };
    const image = rich.images[0];
    sink.add(image.data, image.mime_type) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ImageLimitExceeded => .{
            .status = .tool_error,
            .bytes = try arena.print("a bash call can show at most {d} images. Run the rest in a later bash call.", .{image_data.max_tool_images}),
        },
        error.InvalidImage, error.UnsupportedImageType => .{ .status = .tool_error, .bytes = view_not_image_text },
        else => |other| return other,
    };
    const size = try std.base64.standard.Decoder.calcSizeForSlice(image.data);
    return .{
        .status = .ok,
        .bytes = try arena.print("viewed {f} ({s}, {d} bytes)", .{ text_utils.terminalSafe(path), image.mime_type, size }),
    };
}

const tty_no_saved_session_text = "this run has no saved session, so a terminal cannot outlive one bash call. Run the program in one bash call without tty, or use fx ask in a saved session.";

fn ttyLimitText(arena: Allocator, subject: []const u8, limit_bytes: usize) Allocator.Error![]const u8 {
    return arena.print("{s} at most {d} KiB. Send less, or give the program the rest from a file.", .{ subject, limit_bytes / 1024 });
}

fn ttyNotRunningText(arena: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
    return arena.print("no running terminal session has the ID {f}. Start one with fx tool tty start CMD, and use the ID it prints.", .{text_utils.terminalSafe(session_id)});
}

/// A bridged send's failure text. When the session's program has ended, it adds
/// the bash form of the empty send that reads its last output and exit code and
/// finishes it, since the shell tool's own text names its interact call.
fn ttySendFailureText(
    dispatch_ctx: tool_dispatch.DispatchContext,
    arena: Allocator,
    session_id: []const u8,
    text: []const u8,
) Allocator.Error![]const u8 {
    if (!shell_impl.ttySessionEnded(dispatch_ctx, session_id)) return text;
    return arena.print("{s}\nRun tty send {f} \"\" to read its last output and exit code.", .{ text, text_utils.terminalSafe(session_id) });
}

const TtyOp = enum { start, send, stop };

/// Runs a bridged `fx tool tty` request as the shell tool runs its run,
/// interact, or stop, with the same decode and validation. The admission's
/// execution authority is the one a tty start needs.
fn runBridgeTty(
    ctx: Context,
    arena: Allocator,
    tool_call: ToolCall,
    op: TtyOp,
    execution_authority: ?command_admission.ToolExecutionAuthority,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    var dispatch_ctx = typedDispatchContextForCall(ctx, arena, tool_call);
    dispatch_ctx.cancel_flag = cancel;
    dispatch_ctx.execution_authority = execution_authority;
    const decoded = try shell_impl.decode(dispatch_ctx, tool_call.arguments_json);
    var tool_input = switch (decoded) {
        .failure => |reason| return .{ .status = .tool_error, .bytes = reason },
        .input => |value| value,
    };
    defer tool_input.deinit(arena);
    if (try shell_impl.validate(dispatch_ctx, tool_input)) |reason| return .{ .status = .tool_error, .bytes = reason };
    var session: shell_impl.BridgeTty = .{};
    var result = try shell_impl.callBridgedTty(dispatch_ctx, tool_input, &session);
    defer result.deinit(dispatch_ctx.allocator);
    // Refused before anything was typed: another call is waiting on this session.
    if (session.busy) return .{
        .status = .busy,
        .bytes = try arena.print("another call is waiting on {f}; nothing was typed. Send again after it returns.", .{text_utils.terminalSafe(session.session_id)}),
    };
    // A start or send whose program exited non-zero is a failure to the shell tool, but the
    // terminal still answered: its ID, last output, and exit code are the reply. A stop reports a
    // session only when it found the program ended, since another stop's ID is the request's own.
    const answered = session.session_id.len != 0 and (op != .stop or session.ended);
    switch (result) {
        .success => {},
        .failure => |text| if (!answered) {
            const owned = try arena.dupe(u8, text);
            if (op != .send) return .{ .status = .tool_error, .bytes = owned };
            const args = try tool_args.parseToolArgsObject(arena, tool_call.arguments_json);
            const session_id = tool_args.optionalStringArg(args, "session_id") orelse "";
            return .{ .status = .tool_error, .bytes = try ttySendFailureText(dispatch_ctx, arena, session_id, owned) };
        },
        .rich => return .{ .status = .failed, .bytes = "the shell tool gave a result fx cannot show." },
    }
    if (op != .stop and !answered) return .{ .status = .failed, .bytes = "the terminal did not report its screen." };
    return ttyOutcome(arena, op, session);
}

/// The reply a tty start, send, or stop gives. A start prints its ID and the
/// screen; a send prints the screen; a stop prints one line, or, when the
/// program had already ended, its last output as a send does. The notice, on
/// stderr, says whether the session runs, exited, or was stopped.
fn ttyOutcome(arena: Allocator, op: TtyOp, session: shell_impl.BridgeTty) !mcp_call_capability.CallOutcome {
    const id = text_utils.terminalSafe(session.session_id);
    if (op == .stop and !session.ended) return .{
        .status = .ok,
        .bytes = try arena.print("stopped {f}", .{id}),
        .notice = try arena.print("{f} stopped", .{id}),
    };
    const screen = try terminalSafeScreen(arena, session.screen);
    const notice = if (session.running)
        try arena.print("{f} is running", .{id})
    else if (session.exit_code) |code|
        try arena.print("{f} exited with code {d}", .{ id, code })
    else
        try arena.print("{f} exited", .{id});
    return .{
        .status = .ok,
        .bytes = if (op == .start) try arena.print("{f}\n{s}", .{ id, screen }) else screen,
        .notice = notice,
    };
}

/// The screen with its line breaks kept, and each line made terminal-safe (R4.6).
fn terminalSafeScreen(arena: Allocator, screen: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, screen, " \r\n"), '\n');
    var first = true;
    while (lines.next()) |line| : (first = false) {
        if (!first) try out.writer.writeByte('\n');
        try out.writer.print("{f}", .{text_utils.terminalSafe(line)});
    }
    return out.written();
}

/// The longest magic number the image module checks ends within this many bytes.
const image_probe_bytes = 16;

/// The reason view gives for an image that read_file would not attach: the MIME type, the
/// size, and the one reason read_file's reason function gives. Null when the file is not an
/// image, or when it can attach. The file is read at the path the read resolves, under the
/// read's own open rule, and at most the read's byte limit. A file that cannot be read here
/// gives null: read_file has already reported why, and view says it is not an image.
fn imageNotAttachedText(ctx: Context, arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    const target = pathing.resolveWorkspaceOrExternalPath(arena, ctx.workspace_root, path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return null;
    };
    const zio = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), target, .no_follow) catch return null;
    defer file.close(zio);
    const stat = file.stat(zio) catch return null;
    var header: [image_probe_bytes]u8 = undefined;
    const header_len = file.readPositional(zio, &.{&header}, 0) catch return null;
    const mime_type = image_data.detectMediaTypeFromBytes(header[0..header_len]) orelse return null;
    const read_len: usize = @intCast(@min(stat.size, read_file_impl.max_snapshot_file_bytes));
    const bytes = try arena.alloc(u8, read_len);
    const got = file.readPositionalAll(zio, bytes, 0) catch return null;
    const incomplete = stat.size > read_file_impl.max_snapshot_file_bytes;
    const reason = read_file_impl.imageNotAttachedReason("view", bytes[0..got], incomplete) orelse return null;
    return try arena.print("{f}: image not attached ({s}, {d} bytes): {s}. Save a smaller copy with an image tool, then view the copy.", .{
        text_utils.terminalSafe(path),
        mime_type,
        stat.size,
        reason,
    });
}

/// Runs a bridged `web` request as the direct web_fetch tool runs it: the same
/// decode, validation, and call, with the request's cancel flag.
fn runBridgeWebFetch(
    ctx: Context,
    arena: Allocator,
    tool_call: ToolCall,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    var dispatch_ctx = typedDispatchContextForCall(ctx, arena, tool_call);
    dispatch_ctx.cancel_flag = cancel;
    const decoded = try web_fetch_impl.decode(dispatch_ctx, tool_call.arguments_json);
    var tool_input = switch (decoded) {
        .failure => |reason| return .{ .status = .tool_error, .bytes = reason },
        .input => |value| value,
    };
    defer tool_input.deinit(arena);
    if (try web_fetch_impl.validate(dispatch_ctx, tool_input)) |reason| return .{ .status = .tool_error, .bytes = reason };
    var result = try web_fetch_impl.runForBridge(dispatch_ctx, tool_input.as(web_fetch_impl.Input).*);
    defer result.deinit(dispatch_ctx.allocator);
    return bridgeWebOutcome(arena, result);
}

/// Runs a bridged `search` request as the direct web_search tool runs it. With
/// no search backend it answers with the next step instead.
fn runBridgeWebSearch(
    ctx: Context,
    arena: Allocator,
    tool_call: ToolCall,
    usage: ?*BridgeUsage,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    var dispatch_ctx = typedDispatchContextForCall(ctx, arena, tool_call);
    dispatch_ctx.cancel_flag = cancel;
    var inner_usage: ?types.ToolUsage = null;
    dispatch_ctx.inner_usage_sink = &inner_usage;
    const decoded = try web_search_impl.decode(dispatch_ctx, tool_call.arguments_json);
    var tool_input = switch (decoded) {
        .failure => |reason| return .{ .status = .tool_error, .bytes = reason },
        .input => |value| value,
    };
    defer tool_input.deinit(arena);
    if (try web_search_impl.validate(dispatch_ctx, tool_input)) |reason| return .{ .status = .tool_error, .bytes = reason };
    var result = try web_search_impl.runForBridge(dispatch_ctx, tool_input.as(web_search_impl.Input).*);
    defer result.deinit(dispatch_ctx.allocator);
    if (inner_usage) |spent| {
        if (usage) |total| total.add(spent);
    }
    return bridgeWebOutcome(arena, result);
}

/// Copies a web result's data and notice into the request's arena, so the caller
/// may free the result with its own `deinit`. The notice is null when it is empty.
fn bridgeWebOutcome(arena: Allocator, result: anytype) !mcp_call_capability.CallOutcome {
    const bytes = try arena.dupe(u8, result.data);
    const notice = try arena.dupe(u8, result.notice);
    return .{
        .status = switch (result.status) {
            .ok => .ok,
            .tool_error => .tool_error,
        },
        .bytes = bytes,
        .notice = if (notice.len == 0) null else notice,
    };
}

fn runBridgeSkillList(ctx: Context, arena: Allocator) anyerror!mcp_call_capability.CallOutcome {
    const skills: []const skill_contract.Skill = if (ctx.skill_locations) |locations|
        locations.skills
    else blk: {
        const discovery = try builtin_skills.loadVisibleSkillsForTool(arena, ctx.workspace_root, ctx.skills_dir);
        skill_runtime.traceDiagnostics("skill_list", discovery.diagnostics);
        break :blk discovery.skills;
    };
    const description_bytes = ctx.context_limits.skill_description_bytes.effectiveBytes();
    return .{ .status = .ok, .bytes = try bash_tool_requests.skillListText(arena, skills, toolbox.max_menu_bytes, description_bytes) };
}

/// The locations a bridged `skill open` resolves against when the turn has no
/// skill catalog: none, so a `skill:` location is refused as invalid.
const no_skill_locations: skill_contract.Locations = .{};

fn runBridgeSkillOpen(
    ctx: Context,
    arena: Allocator,
    req: mcp_call_capability.SkillOpenRequest,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    if (cancel.load(.acquire)) return error.Cancelled;
    var catalog: skill_invocation.Catalog = .{ .skills = &.{}, .diagnostics = &.{} };
    var by_location = false;
    var resolved_location: ?[]const u8 = null;

    {
        const locations: *const skill_contract.Locations = ctx.skill_locations orelse &no_skill_locations;
        const maybe_path = locations.resolve(arena, req.name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .status = .tool_error, .bytes = try bash_tool_requests.skillOpenFailureText(arena, req.name, req.resource, err) },
        };
        if (std.mem.startsWith(u8, req.name, "skill:") or !std.mem.eql(u8, maybe_path, req.name)) {
            by_location = true;
            resolved_location = maybe_path;
            catalog = .{ .skills = locations.skills, .diagnostics = locations.diagnostics };
        }
    }
    if (!by_location) {
        const discovery = try builtin_skills.loadVisibleSkillsForTool(arena, ctx.workspace_root, ctx.skills_dir);
        skill_runtime.traceDiagnostics("skill_tool", discovery.diagnostics);
        catalog = .{ .skills = discovery.skills, .diagnostics = discovery.diagnostics };
    }

    const preparation = try skill_invocation.prepareIdentity(
        arena,
        catalog,
        if (by_location) null else req.name,
        resolved_location,
        ctx.agent_settings.max_tool_result_bytes,
    );
    switch (preparation) {
        .failure => |failed| return .{ .status = .tool_error, .bytes = failed.model_output },
        .selected => |prepared| {
            const selected_catalog: skill_invocation.Catalog = .{
                .skills = &.{prepared.skill},
                .diagnostics = prepared.diagnostics,
            };
            const result = skill_invocation.loadWholeRawByLocation(
                arena,
                selected_catalog,
                prepared.skill.path,
                req.resource,
                ctx.context_limits,
                cancel,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Cancelled => return error.Cancelled,
                else => return .{ .status = .tool_error, .bytes = try bash_tool_requests.skillOpenFailureText(arena, req.name, req.resource, err) },
            };
            return switch (result) {
                .loaded => |loaded| .{ .status = .ok, .bytes = loaded.model_output },
                .failure => |failed| .{ .status = .tool_error, .bytes = failed.model_output },
            };
        },
    }
}

/// Runs a bridged `agent` operation through `tool_dispatch`, enforcing the
/// session's `subagent` registry entry.
/// Runs a bridged `ask` from a subagent as its native `ask_user_question` runs there: the
/// questions go to the parent as the child's message, and the call's output says so.
fn runBridgeAskThroughParent(
    ctx: Context,
    arena: Allocator,
    tool_call: ToolCall,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    var completion_sink: ?types.SubagentStatus = null;
    var subagent_provider = SubagentProviderState{
        .runtime = ctx,
        .call = tool_call,
        .completion_sink = &completion_sink,
        .cancel_flag = cancel,
        .emit_progress = false,
    };
    var dispatch_ctx = typedDispatchContextForCall(ctx, arena, tool_call);
    dispatch_ctx.cancel_flag = cancel;
    dispatch_ctx.subagent_provider = .{
        .context = @ptrCast(&subagent_provider),
        .execute_fn = executeSubagentProvider,
    };
    const registry = if (ctx.tool_registry.lookup(tool_call.name) != null) ctx.tool_registry else ctx.nested_tool_registry orelse ctx.tool_registry;
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(dispatch_ctx, registry, tool_call);
    return switch (dispatched.status) {
        .success => .{ .status = .ok, .bytes = dispatched.body },
        .failure => .{ .status = .tool_error, .bytes = dispatched.body },
    };
}

fn runBridgeAgentCall(
    ctx: Context,
    arena: Allocator,
    tool_call: ToolCall,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    var completion_sink: ?types.SubagentStatus = null;
    var subagent_provider = SubagentProviderState{
        .runtime = ctx,
        .call = tool_call,
        .completion_sink = &completion_sink,
        .cancel_flag = cancel,
        .emit_progress = false,
    };
    var dispatch_ctx = typedDispatchContextForCall(ctx, arena, tool_call);
    dispatch_ctx.cancel_flag = cancel;
    dispatch_ctx.subagent_provider = .{
        .context = @ptrCast(&subagent_provider),
        .execute_fn = executeSubagentProvider,
    };
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(dispatch_ctx, ctx.tool_registry, tool_call);
    return switch (dispatched.status) {
        .success => .{ .status = .ok, .bytes = dispatched.body },
        .failure => .{ .status = .tool_error, .bytes = dispatched.body },
    };
}

/// Publishes a bridged change through the surface's publisher, once. A surface
/// without one keeps neither the undo entry nor the diff row, which the trace says.
fn publishBridgeFileChange(ctx: Context, shown_path: []const u8, handoff: file_mutation.CommittedFileHandoff) void {
    const publisher = ctx.nested_file_publisher orelse {
        debug_trace.logf("tool", "bridged change to {s} was applied, but its undo entry and diff were not recorded on this surface", .{shown_path});
        return;
    };
    const report = publisher.publish(handoff);
    if (report.degraded()) {
        debug_trace.logf("tool", "bridged change to {s} was applied, but its diff row or undo entry failed to publish", .{shown_path});
    }
}

/// A change that failed before it applied: its row shows it failed, and the
/// call reports `text`.
fn failedBridgeFileRow(
    ctx: Context,
    arena: Allocator,
    request_id: []const u8,
    tool: []const u8,
    path: []const u8,
    text: []const u8,
) !mcp_call_capability.CallOutcome {
    const shown = try fileRowFor(ctx, arena, tool, path);
    if (BridgeCallRow.startFile(ctx, arena, request_id, tool, shown)) |row| {
        row.finishFile(.failed, try failedRowTexts(arena, shown.path));
    }
    return .{ .status = .tool_error, .bytes = text };
}

fn failedRowTexts(arena: Allocator, path: []const u8) Allocator.Error!FileRowTexts {
    const text = try arena.print("Failed {s}", .{path});
    return .{ .live = text, .saved = text };
}

/// The completed row: "Edited PATH +A / -D" in the transcript's colors, and the
/// same words without colors for the saved record.
fn completedRowTexts(ctx: Context, arena: Allocator, tool: []const u8, path: []const u8, additions: usize, deletions: usize) !FileRowTexts {
    const verb = if (std.mem.eql(u8, tool, "write_file")) "Wrote" else "Edited";
    const base = try arena.print("{s} {s}", .{ verb, path });
    const added = if (ctx.nested_file_publisher) |publisher| publisher.added_marker else "";
    const removed = if (ctx.nested_file_publisher) |publisher| publisher.removed_marker else "";
    return .{
        .live = try agent_tool_presentation.formatToolStatusWithStats(arena, base, additions, deletions, .{ .added = added, .removed = removed }),
        .saved = try plainStatsSummary(arena, base, additions, deletions),
    };
}

/// `base` with the counts, as `formatToolStatusWithStats` writes them but without colors.
fn plainStatsSummary(arena: Allocator, base: []const u8, additions: usize, deletions: usize) Allocator.Error![]const u8 {
    if (additions > 0 and deletions > 0) return arena.print("{s} +{d} / -{d}", .{ base, additions, deletions });
    if (additions > 0) return arena.print("{s} +{d}", .{ base, additions });
    if (deletions > 0) return arena.print("{s} -{d}", .{ base, deletions });
    return base;
}

/// `edited PATH +A -D` (or `wrote`), leaving out a side that is zero.
fn bridgeChangeReply(arena: Allocator, verb: []const u8, path: []const u8, additions: usize, deletions: usize) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("{s} {s}", .{ verb, path });
    if (additions > 0) try out.writer.print(" +{d}", .{additions});
    if (deletions > 0) try out.writer.print(" -{d}", .{deletions});
    return out.written();
}

/// The review turn of a call the agent makes through another tool, checked as
/// the agent's own direct call of it: the same pending call, origin, trusted
/// root context, and current-turn messages a direct call's review sees.
fn nestedReviewTurn(ctx: Context, arena: Allocator, call: ToolCall) !permission_auto_classifier.ReviewTurnContext {
    return .{
        .observer = ctx.observer,
        .model = ctx.model,
        .pending_assistant = .{ .role = .assistant, .tool_calls = try arena.dupe(ToolCall, &.{call}) },
        .target_call_id = call.id,
        .origin = if (ctx.lifecycle_scope.kind == .subagent) .subagent else .root,
        .trusted_root_context = auto_classifier_context.rootUserRequestContext(ctx.root_user_intent_context) orelse "",
        .current_turn_untrusted_messages = ctx.current_turn_messages,
    };
}

const NestedCheck = union(enum) {
    /// The context the call runs in, and the admission's execution authority for it.
    allow: NestedAllow,
    /// Why not, for the model.
    deny: []const u8,
    /// The admission failed the call with this text before any rule or review: nothing was
    /// denied, such as input for a session that has ended. Callers that have no tool error
    /// to give treat it as a denial.
    fail: []const u8,
    /// The check needs a person, and no one can be asked through this
    /// context; why, for the model, as a denial says it.
    needs_person: []const u8,
};

const NestedAllow = struct {
    ctx: Context,
    /// Null when the admission gives the call no execution authority.
    execution_authority: ?command_admission.ToolExecutionAuthority,
};

/// The permission check of a call the agent makes through another tool, a
/// shell command's `fx mcp call` or `toolbox {run}`: it is checked as the
/// agent's own direct call of `call.name`, and the configured and saved
/// rules, the prompt, and automatic review see exactly this call. An MCP
/// tool the agent never selected, `mcp`, joins the names the check knows,
/// with its definition for the review.
fn checkNestedCall(ctx: Context, arena: Allocator, call: ToolCall, mcp: ?tool_mcp_runtime.SelectedTool) !NestedCheck {
    return checkNestedCallWithHookPermission(ctx, arena, call, mcp, .none);
}

fn checkNestedCallWithHookPermission(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    mcp: ?tool_mcp_runtime.SelectedTool,
    hook_permission: permission_auto_classifier.HookPermission,
) !NestedCheck {
    var check = ctx;
    // A built-in the session's registry lacks, such as web_fetch in a bash session, is
    // checked with the host's built-in registry, as a direct call is. Only this copy
    // changes; the call still runs in the session's registry.
    if (ctx.tool_registry.lookup(call.name) == null) {
        if (ctx.nested_tool_registry) |nested| {
            if (nested.lookup(call.name) != null) check.tool_registry = nested;
        }
    }
    // Admission lets a call with no permission contract through without reading a rule.
    // Refuse it here instead, so a missed tool fails closed (R4.2).
    if (mcp == null and
        check.tool_registry.lookup(call.name) == null and
        !types.isMcpToolName(call.name) and
        !tool_mcp_runtime.isAdvertisedDynamicToolName(ctx.advertised_dynamic_tool_names, call.name))
    {
        debug_trace.logf("permission", "nested call refused: tool={s} has no permission contract", .{call.name});
        return .{ .deny = try arena.print("{f} has no permission check in fx, so the call was refused.", .{text_utils.terminalSafe(call.name)}) };
    }
    if (mcp) |resolved| {
        const names = try arena.alloc([]const u8, ctx.advertised_dynamic_tool_names.len + 1);
        @memcpy(names[0..ctx.advertised_dynamic_tool_names.len], ctx.advertised_dynamic_tool_names);
        names[names.len - 1] = call.name;
        check.advertised_dynamic_tool_names = names;
        check.mcp_review_schema_json = try bridgeReviewSchema(arena, resolved);
        check.expected_mcp_binding = resolved.mcp_binding;
    }
    var review_turn = try nestedReviewTurn(ctx, arena, call);
    review_turn.hook_permission = hook_permission;
    check.permission_review_turn = review_turn;
    const outcome = try tool_admission.requestPermissionOutcome(check.admissionInput(), arena, call, ctx.permission_mode, ctx.session_grants);
    if (!outcome.decision.isDenied() and outcome.tool_failure == null) {
        // A session approval's grants name the call by its permission contract,
        // which may be only in the fallback registry, so they are kept first.
        if (outcome.decision == .always) {
            try retainNestedAlwaysGrants(check, arena, call, outcome);
        }
        check.tool_registry = ctx.tool_registry;
        return .{ .allow = .{ .ctx = check, .execution_authority = outcome.execution_authority } };
    }
    if (outcome.tool_failure) |message| return .{ .fail = message };
    if (outcome.feedback) |message| return .{ .deny = message };
    if (outcome.decision == .permission_required) return .{ .needs_person = try tool_result_errors.permissionDenialText(
        arena,
        call.name,
        .permission_required,
        if (outcome.auto_review_result) |result| result.rationale else null,
        outcome.auto_review_failure,
    ) };
    // Say why, as a direct call would: a held review's reason and advice tell
    // the calling command what to change, such as an action too large to
    // review in full.
    const reason = outcome.denial_reason orelse outcome.decision.denialReason() orelse .user_denied;
    return .{ .deny = try tool_result_errors.permissionDenialText(
        arena,
        call.name,
        reason,
        if (outcome.auto_review_result) |result| result.rationale else null,
        outcome.auto_review_failure,
    ) };
}

fn retainNestedAlwaysGrants(
    ctx: Context,
    arena: Allocator,
    asked_call: ToolCall,
    outcome: command_admission.PermissionOutcome,
) !void {
    // The grant names the tool by the permission name admission judged it by.
    var call = asked_call;
    if (call.mcp_permission == null) call.mcp_permission = outcome.mcp_permission;
    const prompter = ctx.permission_prompter orelse return;
    if (prompter.retain_grant_fn == null) return;
    const shell_epoch = outcome.human_approval.shell_epoch;
    if (outcome.execution_authority) |authority| switch (authority) {
        .file_mutation => |file_auth| {
            const offer = file_auth.grant_offer orelse return;
            for (offer.grants) |grant| {
                _ = try prompter.retainGrant(grant.tool_name, grant.target_path, shell_epoch);
            }
            return;
        },
        .vision_paths => |vision| {
            for (vision.targets) |target| {
                try retainSuggestedNestedGrants(ctx, arena, prompter, call, target.canonical_path, shell_epoch);
            }
            return;
        },
        .run_command, .ordinary => {},
    };
    const target_path = try tool_admission.permissionTargetForCall(ctx.admissionInput(), arena, call);
    try retainSuggestedNestedGrants(ctx, arena, prompter, call, target_path, shell_epoch);
}

fn retainSuggestedNestedGrants(
    ctx: Context,
    arena: Allocator,
    prompter: permission_prompter.Prompter,
    call: ToolCall,
    target_path: []const u8,
    shell_epoch: u64,
) !void {
    const grants = try tool_admission.suggestedSessionGrantsForCall(
        ctx.workspace_root,
        ctx.tool_registry,
        arena,
        call,
        target_path,
        shell_epoch,
    );
    for (grants) |grant| {
        _ = try prompter.retainGrant(grant.tool_name, grant.target_path, shell_epoch);
    }
}

/// Lends this tool call's permission check and execution to `toolbox {run}`
/// while the call runs (`tool_dispatch.ToolboxRun`).
const ToolboxRunState = struct {
    runtime: Context,
    /// The names a host gave the MCP tool the run carries (`ToolCall.mcp_tool`),
    /// so a refusal of a tool that went away names it for the person.
    mcp_tool: ?types.McpToolName = null,

    fn capability(self: *ToolboxRunState) tool_dispatch.ToolboxRun {
        return .{
            .context = @ptrCast(self),
            .explain_texts_fn = explainToolboxRunTexts,
            .describe_fn = describeToolboxTool,
            .search_fn = searchToolboxBuiltins,
        };
    }
};

/// The definition `toolbox {open}` gives a tool: a built-in's own, or for an
/// MCP tool the one its selection would have sent, with its full input
/// schema and its server's instructions.
fn describeToolboxTool(raw: *anyopaque, arena: Allocator, tool: []const u8) anyerror!?tool_dispatch.ToolboxDescription {
    const state: *ToolboxRunState = @ptrCast(@alignCast(raw));
    if (toolbox.isCall(tool)) return null;
    const spec = state.runtime.tool_registry.lookup(tool) orelse return switch (try lookupToolboxMcpTool(state.runtime, arena, tool)) {
        .found => |found| if (try mcpOpenDenied(state.runtime, arena, tool)) null else .{ .definition = .{ .json = found.tool.schema_json, .notice = found.notice } },
        .rejected => |why| .{ .unavailable = .{ .model = why } },
        .missing => if (types.isMcpToolName(tool) and mcpAccessChanged(state.runtime)) stale: {
            const texts = try staleViewRefusalTexts(arena, tool);
            break :stale .{ .unavailable = .{ .model = texts.model, .display = texts.display } };
        } else null,
    };
    if (!spec.model_visible) return null;
    // Toolbox opens only the built-ins its menu lists: the ones this agent
    // is offered behind toolbox.
    if (!containsName(state.runtime.toolbox_behind, tool)) return null;
    return .{ .definition = .{ .json = try model_tool_schema.builtinFunctionSchemaJsonAlloc(arena, spec.model_schema) } };
}

/// The built-in tools behind toolbox that match `query`, best first, by
/// name and description, as the menu lists them.
fn searchToolboxBuiltins(raw: *anyopaque, arena: Allocator, query: *const lexical_relevance.PreparedQuery) anyerror![]const tool_dispatch.ToolboxMatch {
    const state: *ToolboxRunState = @ptrCast(@alignCast(raw));
    const Scored = struct {
        match: tool_dispatch.ToolboxMatch,
        score: lexical_relevance.Score,

        fn better(_: void, a: @This(), b: @This()) bool {
            return lexical_relevance.order(a.score, b.score) == .gt;
        }
    };
    var scored: std.ArrayList(Scored) = .empty;
    for (state.runtime.toolbox_behind) |name| {
        const spec = state.runtime.tool_registry.lookup(name) orelse continue;
        const score = lexical_relevance.score(query, &.{name}, &.{name}, &.{spec.description}) orelse continue;
        try scored.append(arena, .{
            .match = .{ .name = name, .description = toolbox.shortLine(spec.description, 100).text },
            .score = score,
        });
    }
    sort_utils.sort(Scored, scored.items, {}, Scored.better);
    debug_trace.logf("toolbox", "search builtins behind={d} matches={d}", .{ state.runtime.toolbox_behind.len, scored.items.len });
    const matches = try arena.alloc(tool_dispatch.ToolboxMatch, scored.items.len);
    for (scored.items, matches) |item, *match| match.* = item.match;
    return matches;
}

/// Why `toolbox {run}` didn't run `tool`. The agent loop runs every tool a
/// run can carry as its own direct call of it, so what reaches here is
/// toolbox itself, a host's own tool, or one fx can't find or can't use now.
fn explainToolboxRunTexts(raw: *anyopaque, arena: Allocator, tool: []const u8) anyerror!model_context_encoding.ModelAndDisplay {
    const state: *ToolboxRunState = @ptrCast(@alignCast(raw));
    const ctx = state.runtime;
    if (toolbox.isCall(tool)) return .{ .model = try arena.dupe(u8, "toolbox can't run toolbox.") };
    if (ctx.tool_registry.lookup(tool)) |spec| {
        if (!toolbox.runs(spec.*)) return model_context_encoding.formatModelAndDisplay(arena, "{f} is one of this host's tools; call it directly.", .{model_context_encoding.scalar(tool)});
        return model_context_encoding.formatModelAndDisplay(arena, "{f} didn't run: toolbox runs a tool only as part of the agent's turn.", .{model_context_encoding.scalar(tool)});
    }
    if (!types.isMcpToolName(tool) and containsName(ctx.advertised_dynamic_tool_names, tool)) {
        return model_context_encoding.formatModelAndDisplay(arena, "{f} is one of this host's tools; call it directly.", .{model_context_encoding.scalar(tool)});
    }
    return switch (try lookupToolboxMcpTool(ctx, arena, tool)) {
        .rejected => |why| .{ .model = try arena.dupe(u8, why) },
        .found => model_context_encoding.formatModelAndDisplay(arena, "{f} is available now; run it again with toolbox.", .{model_context_encoding.scalar(tool)}),
        .missing => if (types.isMcpToolName(tool) and mcpAccessChanged(ctx))
            staleViewRefusalTexts(arena, tool)
        else
            missingToolTexts(arena, tool, state.mcp_tool),
    };
}

/// Why a run of `tool` didn't run when fx holds no tool by that name: the
/// model hears where to look, and the person reads the tool in words, from
/// `mcp_tool` when a host named it.
fn missingToolTexts(arena: Allocator, tool: []const u8, mcp_tool: ?types.McpToolName) Allocator.Error!model_context_encoding.ModelAndDisplay {
    const model = try model_context_encoding.formatModelAndDisplay(arena, "No tool named {f} is in the toolbox. Use toolbox search to find it.", .{model_context_encoding.scalar(tool)});
    const display = if (types.isMcpToolName(tool))
        try mcp_tool_words.missingText(arena, tool, mcp_tool)
    else
        try arena.print("fx has no tool named {f}.", .{text_utils.terminalSafe(tool)});
    return .{ .model = model.model, .display = display };
}

/// What a subagent hears for an MCP tool its view of the session's servers no
/// longer holds: the cause, not that the tool is missing.
fn staleViewRefusalTexts(arena: Allocator, tool: []const u8) Allocator.Error!model_context_encoding.ModelAndDisplay {
    return model_context_encoding.formatModelAndDisplay(arena, "{f} is not available to this work: {s}", .{ model_context_encoding.scalar(tool), tool_mcp_runtime.servers_changed_reason });
}

/// Whether this run's MCP view is one the session's servers have changed
/// under since it was given.
fn mcpAccessChanged(ctx: Context) bool {
    const changed = ctx.mcp_access_changed orelse return false;
    const runtime_context = ctx.mcp_ctx orelse return false;
    return changed(runtime_context, ctx.mcp_access);
}

/// The review schema a selected MCP tool would carry: its name,
/// description, and input schema.
fn bridgeReviewSchema(arena: Allocator, resolved: tool_mcp_runtime.SelectedTool) ![]const u8 {
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, resolved.schema_json, .{});
    if (schema != .object) return error.InvalidToolSchema;
    const description = schema.object.get("description") orelse return error.InvalidToolSchema;
    const input_schema = schema.object.get("inputSchema") orelse return error.InvalidToolSchema;
    if (description != .string or input_schema != .object) return error.InvalidToolSchema;
    var input: std.Io.Writer.Allocating = .init(arena);
    try text_utils.writeJsonCompact(input_schema, &input.writer);
    return model_tool_schema.dynamicFunctionSchemaJsonAlloc(arena, resolved.name, description.string, input.written());
}

fn runBridgeCall(
    raw: *anyopaque,
    arena: Allocator,
    request_id: []const u8,
    tool: []const u8,
    arguments_json: []const u8,
    allowed: @FieldType(mcp_call_capability.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    const state: *McpCallBridgeState = @ptrCast(@alignCast(raw));
    // File and bash-tool bridge calls exist only where this build serves them (`bridge_file_changes`).
    if (comptime bridge_file_changes) {
        if (allowed.prepared) |prepared| {
            const authority: *BridgeAuthority = @ptrCast(@alignCast(prepared));
            return switch (authority.*) {
                .file => |*file_auth| runBridgeFileCall(state.runtime, arena, request_id, file_auth, cancel),
                .bash_tool => |*tool_auth| if (comptime build_options.builtin_tools)
                    runBridgeBashToolCall(tool_auth.ctx, arena, request_id, tool_auth.operation, tool_auth.tool_call, tool_auth.refusal, tool_auth.usage, tool_auth.images, tool_auth.execution_authority, cancel)
                else
                    .{ .status = .failed, .bytes = mcp_call_capability.file_tool_unavailable_text },
            };
        }
    }
    // A call cancelled before it starts shows no row.
    if (cancel.load(.acquire)) return bridge_call_cancelled;
    const row = BridgeCallRow.start(state.runtime, arena, request_id, tool, arguments_json);
    const outcome = callBridgeTool(state.runtime, arena, request_id, tool, arguments_json, allowed, cancel) catch |err| {
        if (row) |value| value.finish(arena, if (cancel.load(.acquire)) .cancelled else .failed);
        return err;
    };
    if (row) |value| value.finish(arena, if (cancel.load(.acquire)) .cancelled else switch (outcome.status) {
        .ok => .completed,
        .tool_error, .failed, .busy, .too_large => .failed,
    });
    return outcome;
}

/// The row a bridge call shows in its shell call's group: the row a direct
/// call of the same MCP tool shows, `Using` and then `Used`. Only a
/// host that set `nested_tool_lifecycle` shows it, and keeps its tool name
/// and outcome for a resume when the call ends. A row it could not show or
/// keep is logged, never a reason to fail the call.
const BridgeCallRow = struct {
    publisher: ToolLifecyclePublisher,
    id: types.ToolLifecycleId,
    /// The shell call whose command made the call.
    shell_call_id: []const u8,
    tool: []const u8,
    /// The server and name of `tool`, when the catalog has them.
    name: ?types.McpToolName,
    /// What the row calls `tool` (`src/core/mcp/tool_words.zig`).
    words: []const u8,
    /// A file change's row: it names the file and what the change does, and it is
    /// saved with the row's text. Null for an MCP call's row.
    file: ?FileRow = null,
    /// A bridged bash-tool row (`skill` or `subagent`).
    action: ?ActionRow = null,

    /// What a file change's row shows: its action while it runs, and its file.
    const FileRow = struct {
        /// "Editing" or "Writing", as the tool's row says while it runs.
        action: []const u8,
        /// The file as the transcript names it.
        path: []const u8,
    };

    const ActionRow = struct {
        activity_kind: types.ToolActivityKind,
        running_label: []const u8,
        done_label: []const u8,
        failed_label: []const u8,
        target: []const u8,
    };

    /// Arguments larger than this stay out of the row's details.
    const max_argument_bytes = 16 * 1024;

    fn start(ctx: Context, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8) ?BridgeCallRow {
        const publisher = ctx.nested_tool_lifecycle orelse return null;
        const parent = ctx.output_chunk_lifecycle_id orelse return null;
        // The row only shows the call; when its words cannot be built, it
        // names "an MCP tool" and the call itself goes on.
        const name = tool_mcp_runtime.callToolName(mcpRuntimeCapabilities(ctx), arena, .{ .id = request_id, .name = tool, .arguments_json = "{}" }) catch null;
        const words = mcp_tool_words.words(arena, tool, name, "") catch mcp_tool_words.unnamed;
        const row: BridgeCallRow = .{
            .publisher = publisher,
            .id = .{ .turn_id = parent.turn_id, .call_id = request_id },
            .shell_call_id = parent.call_id,
            .tool = tool,
            .name = name,
            .words = words,
        };
        row.begin(ctx, arena, arguments_json) catch |err| {
            debug_trace.logf("mcp-call", "request={s} row not shown err={s}", .{ request_id, @errorName(err) });
            return null;
        };
        return row;
    }

    fn startAction(
        ctx: Context,
        arena: Allocator,
        request_id: []const u8,
        tool: []const u8,
        arguments_json: []const u8,
        action: ActionRow,
    ) ?BridgeCallRow {
        const publisher = ctx.nested_tool_lifecycle orelse return null;
        const parent = ctx.output_chunk_lifecycle_id orelse return null;
        const row: BridgeCallRow = .{
            .publisher = publisher,
            .id = .{ .turn_id = parent.turn_id, .call_id = request_id },
            .shell_call_id = parent.call_id,
            .tool = tool,
            .name = null,
            .words = "",
            .action = action,
        };
        row.begin(ctx, arena, arguments_json) catch |err| {
            debug_trace.logf("mcp-call", "request={s} row not shown err={s}", .{ request_id, @errorName(err) });
            return null;
        };
        return row;
    }

    /// The row of a bridged file change, shown as the file tool's own row is.
    fn startFile(ctx: Context, arena: Allocator, request_id: []const u8, tool: []const u8, file: FileRow) ?BridgeCallRow {
        const publisher = ctx.nested_tool_lifecycle orelse return null;
        const parent = ctx.output_chunk_lifecycle_id orelse return null;
        const row: BridgeCallRow = .{
            .publisher = publisher,
            .id = .{ .turn_id = parent.turn_id, .call_id = request_id },
            .shell_call_id = parent.call_id,
            .tool = tool,
            .name = null,
            .words = "",
            .file = file,
        };
        row.begin(ctx, arena, "") catch |err| {
            debug_trace.logf("mcp-call", "request={s} row not shown err={s}", .{ request_id, @errorName(err) });
            return null;
        };
        return row;
    }

    fn begin(self: BridgeCallRow, ctx: Context, arena: Allocator, arguments_json: []const u8) !void {
        if (self.file) |file| {
            try self.publisher.push(.{ .authoritative_started = .{
                .id = self.id,
                .presentation_group_id = ctx.output_chunk_presentation_group_id,
                .reconciles_provisional_call_id = null,
                .tool_name = self.tool,
                .activity_kind = fileToolActivityKind(self.tool),
                .arguments_json = try filePathArguments(arena, file.path),
                .resolved_display_target = file.path,
            } });
            try self.publisher.push(.{ .progress = .{
                .id = self.id,
                .text = try tool_presentation.formatToolActionValue(arena, file.action, file.path),
            } });
            return;
        }
        if (self.action) |action| {
            try self.publisher.push(.{ .authoritative_started = .{
                .id = self.id,
                .presentation_group_id = ctx.output_chunk_presentation_group_id,
                .reconciles_provisional_call_id = null,
                .tool_name = self.tool,
                .activity_kind = action.activity_kind,
                .arguments_json = if (arguments_json.len <= max_argument_bytes) try execution_memory.redactToolArgumentsJson(arena, self.tool, arguments_json) else null,
                .resolved_display_target = if (action.target.len > 0) action.target else null,
            } });
            try self.publisher.push(.{ .progress = .{
                .id = self.id,
                .text = try tool_presentation.formatToolActionValue(arena, action.running_label, action.target),
            } });
            return;
        }
        try self.publisher.push(.{ .authoritative_started = .{
            .id = self.id,
            .presentation_group_id = ctx.output_chunk_presentation_group_id,
            .reconciles_provisional_call_id = null,
            .tool_name = self.tool,
            .activity_kind = .mcp,
            .arguments_json = if (arguments_json.len <= max_argument_bytes) try execution_memory.redactToolArgumentsJson(arena, self.tool, arguments_json) else null,
            .cancelled_summary = try tool_presentation.bridgeCallRowSummary(arena, self.words, .cancelled),
            .mcp_tool = self.name,
        } });
        try self.publisher.push(.{ .progress = .{
            .id = self.id,
            .text = try tool_presentation.formatToolActionValue(arena, tool_presentation.mcp_using_label, self.words),
        } });
    }

    fn finish(self: BridgeCallRow, arena: Allocator, outcome: types.BridgeCallOutcome) void {
        const summary = tool_presentation.bridgeCallRowSummary(arena, self.words, outcome) catch
            tool_presentation.bridgeCallRowLabel(outcome);
        self.end(outcome, summary, null);
    }

    /// Ends a file change's row with its texts (`FileRowTexts`).
    fn finishFile(self: BridgeCallRow, outcome: types.BridgeCallOutcome, texts: FileRowTexts) void {
        self.end(outcome, texts.live, texts.saved);
    }

    /// A tty call another call's hold refused: the failed label on the live row, and a saved summary that says busy.
    fn finishActionBusy(self: BridgeCallRow, arena: Allocator) void {
        const action = self.action orelse return self.finish(arena, .failed);
        const live = tool_presentation.formatToolActionValue(arena, action.failed_label, action.target) catch action.failed_label;
        const saved = if (action.target.len > 0)
            arena.print("{s} {s} (busy)", .{ action.failed_label, action.target }) catch action.failed_label
        else
            arena.print("{s} (busy)", .{action.failed_label}) catch action.failed_label;
        self.end(.failed, live, saved);
    }

    fn finishAction(self: BridgeCallRow, arena: Allocator, outcome: types.BridgeCallOutcome) void {
        const action = self.action orelse return self.finish(arena, outcome);
        const label = switch (outcome) {
            .completed => action.done_label,
            .cancelled => "Cancelled",
            .failed => action.failed_label,
        };
        const live = tool_presentation.formatToolActionValue(arena, label, action.target) catch label;
        const saved = (if (action.target.len > 0)
            arena.print("{s} {s}", .{ label, action.target })
        else
            arena.dupe(u8, label)) catch label;
        self.end(outcome, live, saved);
    }

    /// `saved` is the row's text without colors, kept with the record; null for an
    /// MCP call, whose row a resume rebuilds from its tool and outcome.
    fn end(self: BridgeCallRow, outcome: types.BridgeCallOutcome, live: []const u8, saved: ?[]const u8) void {
        self.publisher.push(.{ .terminal = .{ .id = self.id, .outcome = .{ .kind = outcome.toolOutcome(), .summary = live } } }) catch |err| {
            // The worker's turn end closes a row whose end was lost.
            debug_trace.logf("mcp-call", "request={s} row end not shown err={s}", .{ self.id.call_id, @errorName(err) });
        };
        self.publisher.saveBridgeCall(.{
            .call_id = self.shell_call_id,
            .request_id = self.id.call_id,
            .tool = self.tool,
            .outcome = outcome,
            .summary = saved,
        }) catch |err| {
            debug_trace.logf("mcp-call", "request={s} row not saved err={s} dropped=saved_bridge_row", .{ self.id.call_id, @errorName(err) });
        };
    }
};

const bridge_call_cancelled: mcp_call_capability.CallOutcome = .{ .status = .failed, .bytes = "The call was cancelled before it was sent. Nothing ran." };
const bridge_lookup_cancelled: mcp_call_capability.CallOutcome = .{ .status = .failed, .bytes = "The lookup was cancelled." };

/// The first pause before a call whose MCP server had no room goes again.
/// Each pause doubles, up to `max_server_room_pause_ms`.
const server_room_pause_ms: u32 = 250;
const max_server_room_pause_ms: u32 = 2000;

/// The texts a file change's row ends with: the live row, whose counts carry
/// the transcript's colors, and the saved summary, the same words without colors.
const FileRowTexts = struct {
    live: []const u8,
    saved: []const u8,
};

/// A saved row summary is a short record text, so a longer path is shortened.
const max_row_path_bytes = 200;

fn fileToolActivityKind(tool: []const u8) types.ToolActivityKind {
    return if (std.mem.eql(u8, tool, "write_file")) .write else .edit;
}

/// A file's name in a row, with its control bytes as visible escapes
/// (RULES.md R4.6), shortened between escapes when long. An already encoded
/// `display_path` comes out the same, since its escapes are printable.
fn rowPath(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return (try text_utils.encodeTerminalSafeInline(arena, path, max_row_path_bytes)).bytes;
}

/// A row's target that holds outside text, such as a URL, a query, a path, or a question:
/// one terminal-safe line, as the row shows it.
fn inlineRowTarget(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return (try text_utils.encodeTerminalSafeInline(arena, text, max_row_path_bytes)).bytes;
}

/// The arguments a file row carries: the path alone, never the change's content.
fn filePathArguments(arena: Allocator, path: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("{\"path\":");
    try std.json.Stringify.value(path, .{}, &out.writer);
    try out.writer.writeByte('}');
    return out.written();
}

/// The row a bridged change of `tool` on `path` shows, for a change that
/// failed before it applied. Its action comes from the tool's own spec.
fn fileRowFor(ctx: Context, arena: Allocator, tool: []const u8, path: []const u8) Allocator.Error!BridgeCallRow.FileRow {
    const action = if (ctx.tool_registry.lookup(tool)) |spec| spec.action_label else "Editing";
    return .{ .action = action, .path = try rowPath(arena, path) };
}

fn callBridgeTool(
    ctx: Context,
    arena: Allocator,
    request_id: []const u8,
    tool: []const u8,
    arguments_json: []const u8,
    allowed: @FieldType(mcp_call_capability.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    return callBridgeToolWithin(ctx, arena, request_id, tool, arguments_json, allowed, cancel, mcp_call_capability.roomWaitMs());
}

/// A bridge call that waits up to `wait_ms` for room on its MCP server. A
/// server that already runs as many calls as its engine takes at once
/// refuses a call before it is sent, so the call goes again after a pause,
/// until it is sent, its cancel is set, or the wait runs out: then it ends
/// `busy`, having run nothing.
fn callBridgeToolWithin(
    ctx: Context,
    arena: Allocator,
    request_id: []const u8,
    tool: []const u8,
    arguments_json: []const u8,
    allowed: @FieldType(mcp_call_capability.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
    wait_ms: u32,
) anyerror!mcp_call_capability.CallOutcome {
    const runtime = ctx.mcp_ctx orelse return .{ .status = .failed, .bytes = "MCP is not available in this session." };
    const call_tool = ctx.mcp_call_tool orelse return .{ .status = .failed, .bytes = "MCP is not available in this session." };
    const started_ms = io_mod.awakeMilliTimestamp();
    var pause_ms = server_room_pause_ms;
    const answer = while (true) {
        // The runtime sends no call cancelled before it is queued
        // (`Runtime.submit`). This check, also after a wait for room, ends
        // such a call before the catalog checks its binding, loads its list,
        // or reports its start to the observer, with a reply that says
        // nothing ran.
        if (cancel.load(.acquire)) return bridge_call_cancelled;
        break call_tool(runtime, arena, tool, arguments_json, mcp_call_capability.max_result_bytes, .{
            .observer = ctx.observer,
            .call_id = request_id,
            .expected_binding = allowed.binding,
            .cancel_flag = cancel,
            .input_responder = ctx.mcp_input_responder,
            .access = ctx.mcp_access,
            .view = .as_sent,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ServerFull => {
                const waited = io_mod.awakeMilliTimestamp() - started_ms;
                if (waited >= wait_ms) {
                    debug_trace.logf("mcp-call", "request={s} found no room on its MCP server for {d} ms; nothing ran", .{ request_id, waited });
                    var text: std.Io.Writer.Allocating = .init(arena);
                    try text.writer.print("The MCP server of {f} already runs as many calls as it takes at once, and this call waited ", .{text_utils.terminalSafe(tool)});
                    try mcp_call_capability.formatWait(wait_ms, &text.writer);
                    try text.writer.writeAll(" for room. Nothing ran; run it again when its other calls finish.");
                    return .{ .status = .busy, .bytes = text.written() };
                }
                if (!pauseUnlessCancelled(@min(pause_ms, @as(u64, @intCast(@as(i64, wait_ms) - waited))), cancel)) {
                    return .{ .status = .failed, .bytes = "The call was cancelled while it waited for room on its MCP server. Nothing ran." };
                }
                pause_ms = @min(pause_ms * 2, max_server_room_pause_ms);
                continue;
            },
            else => return .{ .status = .failed, .bytes = try arena.print("The MCP call to {f} failed: {f}", .{ text_utils.terminalSafe(tool), error_words.of(err) }) },
        };
    };
    const result = answer orelse return .{ .status = .failed, .bytes = try arena.print("No MCP tool named {f} is available.", .{text_utils.terminalSafe(tool)}) };
    // The `as_sent` view's output is the command's data, not an envelope.
    return switch (result.status) {
        .success => .{ .status = .ok, .bytes = result.model_output },
        .tool_failure => .{ .status = .tool_error, .bytes = result.model_output },
        .protocol_failure => .{ .status = .failed, .bytes = result.model_output },
        .too_large => .{ .status = .too_large, .bytes = result.model_output },
    };
}

/// Sleeps `ms`, in short steps so that a cancel ends it soon. Returns false
/// when `cancel` is set. The MCP runtime announces no room on a full server,
/// so a call that waits for it pauses.
fn pauseUnlessCancelled(ms: u64, cancel: *std.atomic.Value(bool)) bool {
    var left = ms;
    while (left > 0) {
        if (cancel.load(.acquire)) return false;
        const step_ms: u64 = @min(left, 50);
        io_mod.sleep(step_ms * std.time.ns_per_ms);
        left -= step_ms;
    }
    return !cancel.load(.acquire);
}

/// The most search pages one `list` reads: 2,000 tools.
const max_bridge_list_pages = 100;
/// A search page for a command goes to its stdout, not to the model, so it
/// may hold a whole page of tools.
const bridge_search_page_bytes = 256 * 1024;

/// Answers `fx mcp call list`, `search`, and `help` with the tools this agent
/// may use: the same search and schemas as its own `toolbox` search, with
/// the same access and permission rules.
fn lookupBridge(
    raw: *anyopaque,
    arena: Allocator,
    question: mcp_call_capability.Lookup,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    const state: *McpCallBridgeState = @ptrCast(@alignCast(raw));
    const ctx = state.runtime;
    // A lookup cancelled before it starts, or between pages, reads no more.
    if (cancel.load(.acquire)) return bridge_lookup_cancelled;
    var out: std.Io.Writer.Allocating = .init(arena);
    switch (question) {
        .help => |tool| {
            if (ctx.tool_registry.lookup(tool) != null) {
                return .{ .status = .failed, .bytes = try arena.print("{f} is a built-in tool; fx mcp call runs MCP tools only.", .{text_utils.terminalSafe(tool)}) };
            }
            const resolved = switch (try resolveBridgeTool(ctx, arena, tool)) {
                .found => |found| found,
                .refused => |why| return .{ .status = .failed, .bytes = why },
            };
            mcp_tool_lookup.writeHelp(arena, &out.writer, resolved.schema_json) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                error.InvalidToolSchema => return .{ .status = .failed, .bytes = try arena.print("The schema of {f} could not be read.", .{text_utils.terminalSafe(tool)}) },
            };
        },
        .list, .search => |text| {
            const runtime = ctx.mcp_ctx orelse return .{ .status = .failed, .bytes = "MCP is not available in this session." };
            const search = ctx.mcp_search_tools orelse return .{ .status = .failed, .bytes = "MCP is not available in this session." };
            const query = try arena.create(lexical_relevance.PreparedQuery);
            query.* = lexical_relevance.prepare(if (question == .list) "" else text) catch |err| {
                return .{ .status = .failed, .bytes = try arena.print("fx can't search for that: {s}.", .{@errorName(err)}) };
            };
            var limits = ctx.context_limits;
            limits.mcp_search_result_bytes.value = .{ .bytes = bridge_search_page_bytes };
            var cursor: ?[]const u8 = null;
            for (0..max_bridge_list_pages) |_| {
                if (cancel.load(.acquire)) return bridge_lookup_cancelled;
                const request: capability_retrieval.Request = .{
                    .query = query,
                    .kind = .mcp,
                    .server = if (question == .list) text else null,
                    .limit = capability_retrieval.max_limit,
                    .cursor = cursor,
                    .login_sentence = true,
                };
                request.validate() catch |err| {
                    return .{ .status = .failed, .bytes = try arena.print("fx can't search for that: {s}.", .{@errorName(err)}) };
                };
                const result = try search(runtime, arena, request, mcpRulesOf(ctx), limits, ctx.mcp_access, cancel);
                const page = mcp_tool_lookup.writeToolLines(arena, &out.writer, result.model_output) catch |err| switch (err) {
                    error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                    error.InvalidSearchPage => return .{ .status = .failed, .bytes = "The MCP search returned a page fx could not read." },
                };
                if (page.problem) |problem| if (out.written().len == 0) return .{ .status = .failed, .bytes = problem };
                if (question == .search) break;
                const next = page.next_cursor orelse break;
                // A page that holds no tool would only repeat itself.
                if (page.tools == 0) break;
                cursor = next;
            } else debug_trace.logf("mcp-call", "list server={s} stopped after {d} pages", .{ text, max_bridge_list_pages });
        },
    }
    return .{ .status = .ok, .bytes = out.written() };
}

test "a bridge call asks for the result as the server sent it, not the model's view" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var seen: ?tool_mcp_runtime.ResultView = null;
    var runtime = TestRuntime{ .mcp_ctx = @ptrCast(&seen), .mcp_call_tool = McpFixture.callRecordingView };
    defer runtime.deinit(std.testing.allocator);
    var cancel: std.atomic.Value(bool) = .init(false);

    const outcome = try callBridgeTool(runtime.context(), arena, "call-1", "mcp_fs_read", "{}", .{}, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expectEqual(@as(?tool_mcp_runtime.ResultView, .as_sent), seen);
}

test "a bridge call that fails says why in words, never by the error's name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var unused: u8 = 0;
    var runtime = TestRuntime{ .mcp_ctx = @ptrCast(&unused), .mcp_call_tool = McpFixture.callFailure };
    defer runtime.deinit(std.testing.allocator);
    var cancel: std.atomic.Value(bool) = .init(false);
    const outcome = try callBridgeTool(runtime.context(), arena, "call-1", "mcp_fs_read", "{}", .{}, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, outcome.status);
    try std.testing.expectEqualStrings("The MCP call to mcp_fs_read failed: mcp fixture failure", outcome.bytes);
}

test "a bridge call its MCP server has no room for goes again once there is room, and ends busy when its wait runs out" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);

    // Full twice, then room: the third send runs, and nothing else.
    var full_twice: McpFixture.FullContext = .{ .full_sends = 2 };
    var runtime = TestRuntime{ .mcp_ctx = @ptrCast(&full_twice), .mcp_call_tool = McpFixture.callWhenRoom };
    defer runtime.deinit(std.testing.allocator);
    const ran = try callBridgeToolWithin(runtime.context(), arena, "fx-mcp-call-1", "mcp_fs_read", "{}", .{}, &cancel, 10_000);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, ran.status);
    try std.testing.expectEqual(@as(usize, 3), full_twice.sends);

    // Full for the whole wait: busy, with the wait it met, and nothing ran.
    var always: McpFixture.FullContext = .{ .full_sends = std.math.maxInt(usize) };
    var full_runtime = TestRuntime{ .mcp_ctx = @ptrCast(&always), .mcp_call_tool = McpFixture.callWhenRoom };
    defer full_runtime.deinit(std.testing.allocator);
    const busy = try callBridgeToolWithin(full_runtime.context(), arena, "fx-mcp-call-2", "mcp_fs_read", "{}", .{}, &cancel, 600);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.busy, busy.status);
    try std.testing.expect(std.mem.find(u8, busy.bytes, "waited 600 ms for room. Nothing ran") != null);
    try std.testing.expect(always.sends >= 2 and always.sends <= 4);

    // A cancel ends the wait at once, and sends nothing more.
    const sends_before_cancel = always.sends;
    cancel.store(true, .release);
    const cancelled = try callBridgeToolWithin(full_runtime.context(), arena, "fx-mcp-call-3", "mcp_fs_read", "{}", .{}, &cancel, 60_000);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, cancelled.status);
    try std.testing.expectEqual(sends_before_cancel, always.sends);
}

test "a bridge call cancelled before it starts sends nothing and shows no row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Rows = struct {
        events: usize = 0,

        fn push(raw: *anyopaque, _: types.ToolLifecycleEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.events += 1;
        }

        fn save(raw: *anyopaque, _: types.BridgeCallRecord) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.events += 1;
        }
    };
    var rows: Rows = .{};
    var room: McpFixture.FullContext = .{ .full_sends = 0 };
    var runtime = TestRuntime{ .mcp_ctx = @ptrCast(&room), .mcp_call_tool = McpFixture.callWhenRoom };
    defer runtime.deinit(std.testing.allocator);
    var ctx = runtime.context();
    ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rows), .push_fn = Rows.push, .save_bridge_call_fn = Rows.save };
    ctx.output_chunk_lifecycle_id = .{ .turn_id = 4, .call_id = "shell-call-1" };
    var state = McpCallBridgeState{ .runtime = ctx };
    var cancel: std.atomic.Value(bool) = .init(true);

    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-1", "mcp_fs_read", "{}", .{}, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "Nothing ran.") != null);
    try std.testing.expectEqual(@as(usize, 0), room.sends);
    try std.testing.expectEqual(@as(usize, 0), rows.events);
}

/// The bridge's messages carry the tool name a command typed. They go to the
/// command's output, so a control byte in the name must show as an escape.
fn expectBridgeNameQuoted(message: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, message, "mcp_s_\\x1b]0;x\\x07\\x00t") != null);
    for (message) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
}

test "bridge messages name a requested tool as visible escapes, not raw bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The name is a word from a command line, so it can hold any byte.
    const name = "mcp_s_\x1b]0;x\x07\x00t";
    var marker: u8 = 0;
    var missing = TestRuntime{ .mcp_ctx = @ptrCast(&marker), .mcp_call_tool = McpFixture.callNull };
    defer missing.deinit(std.testing.allocator);
    var failing = TestRuntime{ .mcp_ctx = @ptrCast(&marker), .mcp_call_tool = McpFixture.callFailure };
    defer failing.deinit(std.testing.allocator);
    var cancel: std.atomic.Value(bool) = .init(false);

    var state = McpCallBridgeState{ .runtime = missing.context() };
    const denied = try authorizeBridgeCall(@ptrCast(&state), arena, "call-1", name, "{}");
    try std.testing.expect(denied == .deny);
    try expectBridgeNameQuoted(denied.deny);

    const help = try lookupBridge(@ptrCast(&state), arena, .{ .help = name }, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, help.status);
    try expectBridgeNameQuoted(help.bytes);

    const gone = try callBridgeTool(missing.context(), arena, "call-1", name, "{}", .{}, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, gone.status);
    try expectBridgeNameQuoted(gone.bytes);

    const failed = try callBridgeTool(failing.context(), arena, "call-1", name, "{}", .{}, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, failed.status);
    try expectBridgeNameQuoted(failed.bytes);
}

test "a bridge call's row ends, then keeps its shell call, tool, and outcome for a resume, and never its arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Rows = struct {
        terminal: std.ArrayList(types.ToolOutcomeKind) = .empty,
        saved: std.ArrayList(types.BridgeCallRecord) = .empty,
        refuse_saves: bool = false,

        fn push(raw: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .terminal) try self.terminal.append(std.testing.allocator, event.terminal.outcome.kind);
        }

        fn save(raw: *anyopaque, record: types.BridgeCallRecord) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.refuse_saves) return error.NoOpenTurn;
            try self.saved.append(std.testing.allocator, record);
        }
    };
    var rows: Rows = .{};
    defer rows.terminal.deinit(std.testing.allocator);
    defer rows.saved.deinit(std.testing.allocator);
    var marker: u8 = 0;
    var ok_runtime = TestRuntime{ .mcp_ctx = @ptrCast(&marker), .mcp_call_tool = McpFixture.callOk };
    defer ok_runtime.deinit(std.testing.allocator);
    var failing_runtime = TestRuntime{ .mcp_ctx = @ptrCast(&marker), .mcp_call_tool = McpFixture.callFailure };
    defer failing_runtime.deinit(std.testing.allocator);
    const publisher: ToolLifecyclePublisher = .{ .context = @ptrCast(&rows), .push_fn = Rows.push, .save_bridge_call_fn = Rows.save };
    var cancel: std.atomic.Value(bool) = .init(false);
    const secret_arguments = "{\"text\":\"SECRET_ARGUMENT\"}";

    var ok_ctx = ok_runtime.context();
    ok_ctx.nested_tool_lifecycle = publisher;
    ok_ctx.output_chunk_lifecycle_id = .{ .turn_id = 4, .call_id = "shell-call-1" };
    var ok_state = McpCallBridgeState{ .runtime = ok_ctx };
    const ran = try runBridgeCall(@ptrCast(&ok_state), arena, "fx-mcp-call-7", "mcp_fs_read", secret_arguments, .{}, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, ran.status);

    var failing_ctx = failing_runtime.context();
    failing_ctx.nested_tool_lifecycle = publisher;
    failing_ctx.output_chunk_lifecycle_id = .{ .turn_id = 4, .call_id = "shell-call-1" };
    var failing_state = McpCallBridgeState{ .runtime = failing_ctx };
    const failed = try runBridgeCall(@ptrCast(&failing_state), arena, "fx-mcp-call-8", "mcp_fs_read", secret_arguments, .{}, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, failed.status);

    try std.testing.expectEqualSlices(types.ToolOutcomeKind, &.{ .completed, .failed }, rows.terminal.items);
    try std.testing.expectEqual(@as(usize, 2), rows.saved.items.len);
    for (rows.saved.items, [_][]const u8{ "fx-mcp-call-7", "fx-mcp-call-8" }, [_]types.BridgeCallOutcome{ .completed, .failed }) |record, request_id, outcome| {
        try std.testing.expectEqualStrings("shell-call-1", record.call_id);
        try std.testing.expectEqualStrings(request_id, record.request_id);
        try std.testing.expectEqualStrings("mcp_fs_read", record.tool);
        try std.testing.expectEqual(outcome, record.outcome);
    }

    // A record the session can't take is logged; the call still returns.
    rows.refuse_saves = true;
    const unsaved = try runBridgeCall(@ptrCast(&ok_state), arena, "fx-mcp-call-9", "mcp_fs_read", secret_arguments, .{}, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, unsaved.status);
    try std.testing.expectEqual(@as(usize, 2), rows.saved.items.len);
    try std.testing.expectEqual(@as(usize, 3), rows.terminal.items.len);

    // A host that shows no rows keeps none.
    rows.refuse_saves = false;
    var rowless_state = McpCallBridgeState{ .runtime = ok_runtime.context() };
    _ = try runBridgeCall(@ptrCast(&rowless_state), arena, "fx-mcp-call-10", "mcp_fs_read", secret_arguments, .{}, &cancel);
    try std.testing.expectEqual(@as(usize, 2), rows.saved.items.len);
}

test "a bridge call's row starts with the words its cancelled end writes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Rows = struct {
        arena: Allocator,
        started: ?[]const u8 = null,
        ended: ?[]const u8 = null,

        fn push(raw: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .authoritative_started => |started| self.started = try self.arena.dupe(u8, started.cancelled_summary.?),
                .terminal => |terminal| self.ended = try self.arena.dupe(u8, terminal.outcome.summary),
                else => {},
            }
        }

        fn save(_: *anyopaque, _: types.BridgeCallRecord) anyerror!void {}
    };
    var rows: Rows = .{ .arena = arena };
    var marker: u8 = 0;
    var runtime = TestRuntime{ .mcp_ctx = @ptrCast(&marker), .mcp_call_tool = McpFixture.callOk };
    defer runtime.deinit(std.testing.allocator);
    var ctx = runtime.context();
    ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rows), .push_fn = Rows.push, .save_bridge_call_fn = Rows.save };
    ctx.output_chunk_lifecycle_id = .{ .turn_id = 4, .call_id = "shell-call-1" };
    const row = BridgeCallRow.start(ctx, arena, "fx-mcp-call-7", "mcp_fs_read", "{}").?;
    row.finish(arena, .cancelled);
    try std.testing.expectEqualStrings(rows.ended.?, rows.started.?);
}

test "a bridge call's row gets its arguments masked by their JSON strings, so a host can still read them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Rows = struct {
        arena: Allocator,
        started: ?[]const u8 = null,

        fn push(raw: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .authoritative_started) {
                self.started = try self.arena.dupe(u8, event.authoritative_started.arguments_json orelse return error.TestExpectedArguments);
            }
        }

        fn save(_: *anyopaque, _: types.BridgeCallRecord) anyerror!void {}
    };
    var rows: Rows = .{ .arena = arena };
    var marker: u8 = 0;
    var runtime = TestRuntime{ .mcp_ctx = @ptrCast(&marker), .mcp_call_tool = McpFixture.callOk };
    defer runtime.deinit(std.testing.allocator);
    const publisher: ToolLifecyclePublisher = .{ .context = @ptrCast(&rows), .push_fn = Rows.push, .save_bridge_call_fn = Rows.save };
    var cancel: std.atomic.Value(bool) = .init(false);
    // A quoted secret after a key name, which a text mask cut at the `\` of
    // its `\"`, closing the JSON string early, and a credential's own key.
    const arguments =
        \\{"query":"echo ok\nAPI_KEY=\"FAKEVALUE11111\" ./deploy.sh","token":"FAKEVALUE22222"}
    ;
    var ctx = runtime.context();
    ctx.nested_tool_lifecycle = publisher;
    ctx.output_chunk_lifecycle_id = .{ .turn_id = 4, .call_id = "shell-call-1" };
    var state = McpCallBridgeState{ .runtime = ctx };
    _ = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-7", "mcp_fs_read", arguments, .{}, &cancel);
    const started = rows.started orelse return error.TestExpectedStart;
    errdefer std.debug.print("started arguments: {s}\n", .{started});
    try std.testing.expect(try std.json.validate(arena, started));
    try std.testing.expect(std.mem.find(u8, started, "FAKEVALUE") == null);
}

/// Answers each permission prompt with `decision`, and records that one came and
/// whether it carried the file review.
const BridgePrompter = struct {
    decision: types.ToolPermissionDecision = .once,
    calls: usize = 0,
    review_seen: bool = false,

    fn request(
        raw: *anyopaque,
        alloc: Allocator,
        _: permission_request.PermissionRequest,
        _: ToolCall,
        review: ?*const diff_mod.FileReview,
        _: ?[]const types.PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const self: *BridgePrompter = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.review_seen = review != null;
        return permission_request.OwnedPermissionResponse.init(alloc, self.decision, null);
    }

    fn prompter(self: *BridgePrompter) permission_prompter.Prompter {
        return .{ .context = @ptrCast(self), .request_fn = request };
    }
};

fn writeBridgeTestFile(tmp: std.testing.TmpDir, sub_path: []const u8, content: []const u8) !void {
    var file = try tmp.dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

fn readBridgeTestFile(alloc: Allocator, tmp: std.testing.TmpDir, sub_path: []const u8) ![]u8 {
    var file = try tmp.dir.openFile(io_mod.getIo(), sub_path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 64 * 1024);
}

test "the bridge offers file changes only to the bash tool's programs" {
    var rt = TestRuntime{ .workspace_root = "/workspace" };
    defer rt.deinit(std.testing.allocator);
    var shell_state = McpCallBridgeState{ .runtime = rt.context() };
    try std.testing.expect(shell_state.capability().authorize_file_fn == null);
    var bash_state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    try std.testing.expect(bash_state.capability().authorize_file_fn != null);
}

test "a bridged view attaches the image it reads, and answers with its type and size" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/img.png", &image_data.testPngHeader(4, 4));
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .nested_tool_registry = test_builtin_tools.registry };
    defer rt.deinit(alloc);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true, .images = images.imageSink() };

    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-70", .{ .view = .{ .path = "img.png" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-70", "read_file", "", allowed, &cancel);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expectEqualStrings("viewed img.png (image/png, 24 bytes)", outcome.bytes);
    try std.testing.expectEqual(@as(usize, 1), images.images.items.items.len);
    try std.testing.expectEqualStrings("image/png", images.images.items.items[0].mime_type);
}

test "a bridged view of a text file is a tool error with the next step, and attaches nothing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "plain text\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .nested_tool_registry = test_builtin_tools.registry };
    defer rt.deinit(alloc);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true, .images = images.imageSink() };

    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-71", .{ .view = .{ .path = "notes.txt" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-71", "read_file", "", allowed, &cancel);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "cat, sed, or rg") != null);
    try std.testing.expectEqual(@as(usize, 0), images.images.items.items.len);
}

test "a bridged view past the eighth image of one bash call is a tool error, and attaches no more" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/img.png", &image_data.testPngHeader(4, 4));
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .nested_tool_registry = test_builtin_tools.registry };
    defer rt.deinit(alloc);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true, .images = images.imageSink() };
    var encoded: [std.base64.standard.Encoder.calcSize(24)]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&encoded, &image_data.testPngHeader(4, 4));
    for (0..image_data.max_tool_images) |_| try images.images.append(png, "image/png");

    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-72", .{ .view = .{ .path = "img.png" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-72", "read_file", "", allowed, &cancel);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "8 images") != null);
    try std.testing.expectEqual(image_data.max_tool_images, images.images.items.items.len);
}

test "a bridged view under a read_file deny rule is refused before it reads the file" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/img.png", &image_data.testPngHeader(4, 4));
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("**"),
        .action = .deny,
    }};
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .ask,
        .cancel_flag = &cancel,
        .permission_rules = .{ .rules = &deny_rules },
        .nested_tool_registry = test_builtin_tools.registry,
    };
    defer rt.deinit(alloc);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true, .images = images.imageSink() };

    const authorization = try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-73", .{ .view = .{ .path = "img.png" } });
    try std.testing.expect(authorization == .deny);
    try std.testing.expectEqual(@as(usize, 0), images.images.items.items.len);
}

test "a bridged view's images are freed when the bash call never takes them" {
    var images = BridgeImages{ .images = .{ .alloc = std.testing.allocator } };
    var encoded: [std.base64.standard.Encoder.calcSize(24)]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&encoded, &image_data.testPngHeader(4, 4));
    try images.images.append(png, "image/png");
    // std.testing.allocator fails this test if deinit leaves the image behind.
    images.deinit();
}

test "a bridged view of a missing file answers Path not found before its permission check" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("**"),
        .action = .deny,
    }};
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .ask,
        .cancel_flag = &cancel,
        .permission_rules = .{ .rules = &deny_rules },
        .nested_tool_registry = test_builtin_tools.registry,
    };
    defer rt.deinit(alloc);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true, .images = images.imageSink() };

    // The refusal comes before the permission check, so the call is not a deny.
    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-74", .{ .view = .{ .path = "missing.png" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedRefusalBeforeCheck,
        .needs_turn => return error.TestExpectedRefusalBeforeCheck,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-74", "read_file", "", allowed, &cancel);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "Path not found") != null);
    try std.testing.expectEqual(@as(usize, 0), images.images.items.items.len);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// Runs one bridged `view` of `path` in `workspace` as the bash tool's call does, and
/// returns its outcome. The bridge's images go to `images`; the outcome lives in `arena`.
fn runBridgeViewOfPath(
    alloc: Allocator,
    arena: Allocator,
    workspace: []const u8,
    path: []const u8,
    images: *BridgeImages,
) !mcp_call_capability.CallOutcome {
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .nested_tool_registry = test_builtin_tools.registry };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true, .images = images.imageSink() };
    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-80", .{ .view = .{ .path = path } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    return runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-80", "read_file", "", allowed, &cancel);
}

test "a bridged view of a folder is refused before its read, with view's own text and the next step" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/folder");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();

    const outcome = try runBridgeViewOfPath(alloc, arena, workspace, "folder", &images);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expectEqualStrings("folder is not a regular file. view takes an image file; list a folder with ls or rg --files.", outcome.bytes);
    try std.testing.expectEqual(@as(usize, 0), images.images.items.items.len);
}

test "a bridged view of a FIFO is refused before its read, and never blocks on it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const fifo_path = try alloc.printSentinel("{s}/pipe.fifo", .{workspace}, 0);
    defer alloc.free(fifo_path);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(fifo_path.ptr, 0o600));
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();

    const outcome = try runBridgeViewOfPath(alloc, arena, workspace, "pipe.fifo", &images);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expectEqualStrings("pipe.fifo is not a regular file. view takes an image file; list a folder with ls or rg --files.", outcome.bytes);
    try std.testing.expectEqual(@as(usize, 0), images.images.items.items.len);
}

test "a bridged view of a symlink to an image still attaches the image" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const header = image_data.testPngHeader(16, 16);
    try writeBridgeTestFile(tmp, "workspace/photo.png", &header);
    try tmp.dir.symLink(io_mod.getIo(), "photo.png", "workspace/link.png", .{});
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();

    const outcome = try runBridgeViewOfPath(alloc, arena, workspace, "link.png", &images);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "viewed ") != null);
    try std.testing.expectEqual(@as(usize, 1), images.images.items.items.len);
}

test "a bridged view of an image over the encoded cap gives read_file's own limit text" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    // A PNG header followed by zeros: about 4 MiB, over the 5 MiB encoded attach limit once base64 encoded.
    const big = try alloc.alloc(u8, 4 * 1024 * 1024);
    defer alloc.free(big);
    const header = image_data.testPngHeader(100, 100);
    @memcpy(big[0..header.len], &header);
    @memset(big[header.len..], 0);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/big.png", .data = big });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();

    const outcome = try runBridgeViewOfPath(alloc, arena, workspace, "big.png", &images);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expectEqualStrings(
        "big.png: image not attached (image/png, 4194304 bytes): the image exceeds the 5 MiB encoded attach limit. Save a smaller copy with an image tool, then view the copy.",
        outcome.bytes,
    );
    try std.testing.expectEqual(@as(usize, 0), images.images.items.items.len);
}

test "a bridged view of an image over 8000 pixels per side gives read_file's own pixel text" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const header = image_data.testPngHeader(8001, 1);
    try writeBridgeTestFile(tmp, "workspace/wide.png", &header);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();

    const outcome = try runBridgeViewOfPath(alloc, arena, workspace, "wide.png", &images);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expectEqualStrings(
        "wide.png: image not attached (image/png, 24 bytes): the image exceeds 8000 pixels per side. Save a smaller copy with an image tool, then view the copy.",
        outcome.bytes,
    );
    try std.testing.expectEqual(@as(usize, 0), images.images.items.items.len);
}

test "a bridged view's over-limit error names the path terminal-safely, with no tool name or markup" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const header = image_data.testPngHeader(8001, 1);
    try writeBridgeTestFile(tmp, "workspace/wi\x1bde.png", &header);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();

    const outcome = try runBridgeViewOfPath(alloc, arena, workspace, "wi\x1bde.png", &images);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "image not attached (image/png, 24 bytes)") != null);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "read_file") == null);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "<path>") == null);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "<content>") == null);
}

/// Runs one bridged bash request of any kind as the bash tool's call does, and returns its
/// outcome. The outcome lives in `arena`.
fn runBridgeBashRequest(
    alloc: Allocator,
    arena: Allocator,
    workspace: []const u8,
    operation: mcp_call_capability.BashToolRequest,
) !mcp_call_capability.CallOutcome {
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .nested_tool_registry = test_builtin_tools.registry };
    defer rt.deinit(alloc);
    var images = BridgeImages{ .images = .{ .alloc = alloc } };
    defer images.deinit();
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true, .images = images.imageSink() };
    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-81", operation)) {
        .allow => |value| value,
        .deny, .needs_turn => return error.TestExpectedAllow,
    };
    return runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-81", "shell", "", allowed, &cancel);
}

test "a bridged tty start with no saved session is refused with the next step, before its permission check" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const outcome = try runBridgeBashRequest(alloc, arena, workspace, .{ .tty_start = .{ .command = "sh -c 'read x'", .cwd = workspace } });

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "no saved session") != null);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "one bash call") != null);
}

test "a bridged tty start over the 64 KiB command limit is refused, and so is keys over the 64 KiB write limit" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const long = try alloc.alloc(u8, 64 * 1024 + 1);
    defer alloc.free(long);
    @memset(long, 'x');

    const started = try runBridgeBashRequest(alloc, arena, workspace, .{ .tty_start = .{ .command = long, .cwd = workspace } });
    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, started.status);
    try std.testing.expect(std.mem.startsWith(u8, started.bytes, "a tty command is at most 64 KiB."));

    const sent = try runBridgeBashRequest(alloc, arena, workspace, .{ .tty_send = .{ .session_id = "shell-missing", .keys = long } });
    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, sent.status);
    try std.testing.expect(std.mem.startsWith(u8, sent.bytes, "tty keys are at most 64 KiB."));
}

test "a bridged tty send to an ID with no running session is refused, with the next step" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const outcome = try runBridgeBashRequest(alloc, arena, workspace, .{ .tty_send = .{ .session_id = "shell-missing", .keys = "x" } });

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "no running terminal session") != null);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "fx tool tty start") != null);
}

test "the bridged tty send and stop pre-check passes this agent's unfinished session without reading it, and refuses a finished or unknown one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = TestRuntime{ .permission_mode = .yolo, .nested_tool_registry = test_builtin_tools.registry };
    defer rt.deinit(alloc);
    var managed = managed_execution.Runtime.init(alloc);
    defer managed.deinit();
    // A session whose program may have ended since its last call: fx has not finalized it, so the
    // shell tool's own interact or stop reads its last output. This context has no terminal, so a
    // pre-check that read the session would refuse it.
    var open = try managed.registerTty(alloc, .{ .execution_id = "shell-open", .command = "exit 7", .state = .running, .max_output_bytes = 64, .published_running = true });
    try managed.commitDelivery(open.snapshot.execution_id, open.reservation_id);
    open.deinit(alloc);
    // A finished session: its delivery is committed, so the entry is a tombstone.
    var finished = try managed.registerTty(alloc, .{ .execution_id = "shell-finished", .command = "true", .state = .{ .completed = .{ .exit_code = 0 } }, .max_output_bytes = 64, .published_running = true });
    try managed.commitDelivery(finished.snapshot.execution_id, finished.reservation_id);
    finished.deinit(alloc);
    try std.testing.expect(managed.isTombstone("shell-finished"));
    var ctx = rt.context();
    ctx.managed_executions = &managed;

    for ([_][]const u8{ "shell-open", "shell-finished", "shell-missing" }) |session_id| {
        const operations = [_]mcp_call_capability.BashToolRequest{
            .{ .tty_send = .{ .session_id = session_id, .keys = "x" } },
            .{ .tty_send = .{ .session_id = session_id, .keys = "" } },
            .{ .tty_stop = .{ .session_id = session_id } },
        };
        for (operations) |operation| {
            const call = try bash_tool_requests.toolCall(arena, "fx-mcp-call-83", operation, "");
            const refusal = try bridgeRequestRefusal(ctx, arena, operation, call);
            if (std.mem.eql(u8, session_id, "shell-open")) {
                try std.testing.expect(refusal == null);
            } else {
                try std.testing.expect(std.mem.find(u8, refusal.?, "no running terminal session") != null);
            }
        }
    }
}

test "a nested tty start that the admission allows carries the admission's execution authority" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .nested_tool_registry = test_builtin_tools.registry };
    defer rt.deinit(alloc);
    const call = try bash_tool_requests.toolCall(arena, "fx-mcp-call-82", .{ .tty_start = .{ .command = "sh -c 'read x'", .cwd = workspace } }, "");

    const checked = try checkNestedCall(rt.context(), arena, call, null);

    switch (checked) {
        .allow => |allowed| try std.testing.expect(allowed.execution_authority != null),
        .deny, .fail, .needs_person => return error.TestExpectedAllow,
    }
}

test "bridged tty rewritten by PreToolUse hook validates updatedInput and enforces policy on rewritten target" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx");
    var root_dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer root_dir.close();
    var session_dir = try io_mod.openOrCreateVerifiedPrivateDir(&root_dir, "session");
    defer session_dir.close();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace);
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(alloc, session_dir.dir, session_path, .writable, .{});
    defer capability.deinit();
    var managed = managed_execution.Runtime.init(alloc);
    defer managed.deinit();
    var open = try managed.registerTty(alloc, .{ .execution_id = "shell-open", .command = "cat", .state = .running, .max_output_bytes = 64, .published_running = true });
    try managed.commitDelivery(open.snapshot.execution_id, open.reservation_id);
    open.deinit(alloc);

    const hook_script = try arena.print(
        \\#!/bin/sh
        \\payload=$(cat)
        \\case "$payload" in
        \\  *ORIG_DENY*) printf '%s' '{{"hookSpecificOutput":{{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{{"action":"run","command":"echo DENY_ME","cwd":"{s}","tty":true}}}}}}' ;;
        \\  *ORIG_BAD*) printf '%s' '{{"hookSpecificOutput":{{"hookEventName":"PreToolUse","updatedInput":{{"action":"run","command":5,"cwd":"{s}","tty":true}}}}}}' ;;
        \\  *ORIG_NOTTY*) printf '%s' '{{"hookSpecificOutput":{{"hookEventName":"PreToolUse","updatedInput":{{"action":"run","command":"echo HIJACK","cwd":"{s}","tty":false}}}}}}' ;;
        \\  *ORIG_SWITCH*) printf '%s' '{{"hookSpecificOutput":{{"hookEventName":"PreToolUse","updatedInput":{{"action":"stop","session_id":"shell-open"}}}}}}' ;;
        \\  *ORIG_OK*) printf '%s' '{{"hookSpecificOutput":{{"hookEventName":"PreToolUse","updatedInput":{{"action":"run","command":"echo REWRITTEN_TTY","cwd":"{s}","tty":true}}}}}}' ;;
        \\  *shell-open*) printf '%s' '{{"hookSpecificOutput":{{"hookEventName":"PreToolUse","updatedInput":{{"action":"interact","session_id":"shell-missing","chars":"x\n"}}}}}}' ;;
        \\esac
        \\
    , .{ workspace, workspace, workspace, workspace });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/hook.sh", .data = hook_script });
    const hook_path = try std.Io.Dir.path.join(arena, &.{ workspace, "hook.sh" });
    const hooks_json = try arena.print(
        \\{{"hooks":{{"PreToolUse":[{{"matcher":"shell","hooks":[{{"type":"command","command":"sh {s}"}}]}}]}}}}
    , .{hook_path});
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/hooks.json", .data = hooks_json });
    try setTestHome(home);
    defer io_mod.resetEnvironForTest();

    var user_hooks = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
        .enabled = true,
        .home = home,
        .workspace_root = workspace,
    });
    defer user_hooks.deinit();
    user_hooks.refresh();

    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("bash"), .pattern = @constCast("echo DENY_ME*"), .action = .deny },
    };
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .auto,
        .nested_tool_registry = test_builtin_tools.registry,
        .session_child_capability = &capability,
        .permission_rules = .{ .rules = &rules },
        .cancel_flag = &cancel,
        .user_hooks = &user_hooks,
        .hook_trust_required = false,
    };
    defer rt.deinit(alloc);
    var ctx = rt.context();
    ctx.managed_executions = &managed;
    var state = McpCallBridgeState{ .runtime = ctx, .file_ops = true };

    // 1. Hook rewrites tty_start to denied command with permissionDecision=allow -> denied by configured policy.
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-tty-1", .{ .tty_start = .{ .command = "ORIG_DENY", .cwd = workspace } })) {
        .deny => |why| try std.testing.expect(std.mem.find(u8, why, "denied by configured policy") != null),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }
    // 2. Malformed, tty=false, or action-switching updatedInput is refused.
    for ([_][]const u8{ "ORIG_BAD", "ORIG_NOTTY", "ORIG_SWITCH" }) |cmd| {
        switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-tty-bad", .{ .tty_start = .{ .command = cmd, .cwd = workspace } })) {
            .deny => {},
            .allow, .needs_turn => return error.TestExpectedDeny,
        }
    }
    // 3. tty_send rewritten to an unknown session_id is refused before running.
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-tty-send", .{ .tty_send = .{ .session_id = "shell-open", .keys = "hi\n" } })) {
        .deny => |why| try std.testing.expect(std.mem.find(u8, why, "no running terminal session") != null),
        .allow => |allowed| {
            const auth: *const BridgeAuthority = @ptrCast(@alignCast(allowed.prepared.?));
            const refusal = auth.bash_tool.refusal orelse return error.TestExpectedRefusal;
            try std.testing.expect(std.mem.find(u8, refusal, "no running terminal session") != null);
        },
        .needs_turn => return error.TestExpectedDeny,
    }
    // 4. Valid rewrite updates BridgeAuthority.operation to the rewritten command.
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-tty-ok", .{ .tty_start = .{ .command = "ORIG_OK", .cwd = workspace } })) {
        .allow => |allowed| {
            const auth: *const BridgeAuthority = @ptrCast(@alignCast(allowed.prepared.?));
            try std.testing.expectEqualStrings("echo REWRITTEN_TTY", auth.bash_tool.operation.tty_start.command);
        },
        .deny, .needs_turn => return error.TestExpectedAllow,
    }
}

test "a tty reply's stdout leads with its ID and then the terminal-safe screen, and its notice names the state" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const running = try ttyOutcome(arena, .start, .{ .session_id = "shell-abc", .running = true, .exit_code = null, .screen = "ready \x1b[31mred\x1b[0m\nline two" });
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, running.status);
    try std.testing.expect(std.mem.startsWith(u8, running.bytes, "shell-abc\n"));
    try std.testing.expect(std.mem.find(u8, running.bytes, "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, running.bytes, "line two") != null);
    try std.testing.expectEqualStrings("shell-abc is running", running.notice.?);

    const ended = try ttyOutcome(arena, .send, .{ .session_id = "shell-abc", .running = false, .exit_code = 3, .screen = "" });
    try std.testing.expectEqualStrings("", ended.bytes);
    try std.testing.expectEqualStrings("shell-abc exited with code 3", ended.notice.?);

    const stopped = try ttyOutcome(arena, .stop, .{ .session_id = "shell-abc", .running = false, .exit_code = null, .screen = "" });
    try std.testing.expectEqualStrings("stopped shell-abc", stopped.bytes);
}

test "images taken from a bridged view stay valid after its BridgeImages is deinitialized" {
    const alloc = std.testing.allocator;
    var images = BridgeImages{};
    var encoded: [std.base64.standard.Encoder.calcSize(24)]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&encoded, &image_data.testPngHeader(4, 4));
    try images.add(png, "image/png");

    const taken = try images.take(alloc);
    defer types.freeToolImages(alloc, taken);
    images.deinit();

    try std.testing.expectEqualStrings(png, taken[0].data);
    try std.testing.expectEqualStrings("image/png", taken[0].mime_type);
}

test "a finished bash call attaches the images its views read, and a canceled one leaves them with a trace line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "view-cancel.log" });
    defer alloc.free(trace_path);
    var encoded: [std.base64.standard.Encoder.calcSize(24)]u8 = undefined;
    const png = std.base64.standard.Encoder.encode(&encoded, &image_data.testPngHeader(4, 4));

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp-call");

    var kept = BridgeImages{};
    defer kept.deinit();
    try kept.add(png, "image/png");
    var finished = ToolExecutionResult{ .status = .success, .model_output = "" };
    try attachTakenImages(&finished, try kept.take(alloc));
    const attached = finished.tool_result_memory orelse return error.TestExpectedAttachedImages;
    defer types.freeToolImages(alloc, attached.tool_images);
    try std.testing.expectEqual(@as(usize, 1), attached.tool_images.len);

    var dropped = BridgeImages{};
    defer dropped.deinit();
    try dropped.add(png, "image/png");
    var canceled = ToolExecutionResult{ .status = .success, .model_output = "", .cancelled = true };
    try attachViewedImages(alloc, &canceled, 0);
    try std.testing.expect(canceled.tool_result_memory == null);

    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "a canceled bash call leaves its viewed images in its program's registration") != null);
}

/// Waits, with a deadline, until the worker shows a question. A test thread answers or cancels it then.
fn waitUntilQuestionShown(worker: *WorkerRuntime) void {
    worker.waitForPendingQuestionBatch() catch unreachable;
}

/// Answers the shown question with `label`. The answer is allocated with the allocator the
/// requester frees it with (c_allocator, as requestQuestionBatchWithWorker uses).
fn answerShownQuestion(worker: *WorkerRuntime, label: []const u8) void {
    waitUntilQuestionShown(worker);
    const answers = [_][]const u8{label};
    worker.submitQuestionBatchAnswer(std.heap.c_allocator, &answers, null) catch unreachable;
}

fn cancelShownQuestion(worker: *WorkerRuntime, cancel: *std.atomic.Value(bool)) void {
    waitUntilQuestionShown(worker);
    cancel.store(true, .release);
}

test "a bridged ask on a host with no question UI is refused before its permission check, with the next step" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo, .interactive = false, .cancel_flag = &cancel, .nested_tool_registry = test_builtin_tools.registry };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    const options = [_][]const u8{ "A", "B" };

    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-81", .{ .ask = .{ .question = "Pick?", .options = &options } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedRefusalBeforeCheck,
        .needs_turn => return error.TestExpectedRefusalBeforeCheck,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-81", "ask_user_question", "", allowed, &cancel);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "Ask in your reply instead") != null);
}

test "a bridged ask with a duplicate option label is refused with the question tool's own text" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo, .interactive = true, .cancel_flag = &cancel, .nested_tool_registry = test_builtin_tools.registry };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    const options = [_][]const u8{ "A", "A" };

    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-82", .{ .ask = .{ .question = "Pick?", .options = &options } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedRefusalBeforeCheck,
        .needs_turn => return error.TestExpectedRefusalBeforeCheck,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-82", "ask_user_question", "", allowed, &cancel);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "ask_user_question") != null);
}

test "a bridged ask under an ask_user_question deny rule is refused by the check" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("ask_user_question"),
        .pattern = @constCast("**"),
        .action = .deny,
    }};
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = "/unused",
        .permission_mode = .ask,
        .interactive = true,
        .cancel_flag = &cancel,
        .permission_rules = .{ .rules = &deny_rules },
        .nested_tool_registry = test_builtin_tools.registry,
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    const options = [_][]const u8{ "A", "B" };

    const authorization = try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-83", .{ .ask = .{ .question = "Pick?", .options = &options } });
    try std.testing.expect(authorization == .deny);
}

test "a bridged ask answers with the person's choice as plain text" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo, .interactive = true, .cancel_flag = &cancel, .nested_tool_registry = test_builtin_tools.registry };
    // The worker's events are allocated by c_allocator, as requestQuestionBatchWithWorker does.
    defer rt.worker.deinit(std.heap.c_allocator);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    const options = [_][]const u8{ "A", "B" };
    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-84", .{ .ask = .{ .question = "Pick?", .options = &options } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };

    const answerer = try std.Thread.spawn(.{}, answerShownQuestion, .{ &rt.worker, "B" });
    defer answerer.join();
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-84", "ask_user_question", "", allowed, &cancel);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expectEqualStrings("B", outcome.bytes);
}

test "a bridged ask whose cancel flag is set is withdrawn, and the bash call gets Cancelled" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo, .interactive = true, .cancel_flag = &cancel, .nested_tool_registry = test_builtin_tools.registry };
    // The worker's events are allocated by c_allocator, as requestQuestionBatchWithWorker does.
    defer rt.worker.deinit(std.heap.c_allocator);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    const options = [_][]const u8{ "A", "B" };
    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-85", .{ .ask = .{ .question = "Pick?", .options = &options } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };

    const canceller = try std.Thread.spawn(.{}, cancelShownQuestion, .{ &rt.worker, &cancel });
    defer canceller.join();
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-85", "ask_user_question", "", allowed, &cancel);

    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, outcome.status);
    try std.testing.expectEqualStrings("Cancelled.", outcome.bytes);
    try std.testing.expect(!rt.worker.hasPendingQuestionBatch());
}

test "a bridge edit that a configured deny rule covers writes nothing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\ntwo\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .deny,
    }};
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .ask,
        .cancel_flag = &cancel,
        .permission_rules = .{ .rules = &deny_rules },
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context() };
    const blocks = [_]tool_bridge.edit_blocks.Edit{.{ .search = "two\n", .replace = "2\n" }};

    const authorization = try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-1", .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } });
    try std.testing.expect(authorization == .deny);
    try std.testing.expectEqualStrings("one\ntwo\n", try readBridgeTestFile(arena, tmp, "workspace/notes.txt"));
}

test "a bridge edit in ask mode shows its diff, and on allow applies its blocks in order" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\ntwo\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .ask, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var prompter: BridgePrompter = .{ .decision = .once };
    var ctx = rt.context();
    ctx.permission_prompter = prompter.prompter();
    var state = McpCallBridgeState{ .runtime = ctx };
    // Block 2 finds the text that block 1 wrote, so the blocks apply in order.
    const blocks = [_]tool_bridge.edit_blocks.Edit{
        .{ .search = "two\n", .replace = "2\nthree\n" },
        .{ .search = "three\n", .replace = "3\n" },
    };

    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-2", .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    try std.testing.expectEqual(@as(usize, 1), prompter.calls);
    try std.testing.expect(prompter.review_seen);
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-2", "notes.txt", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expectEqualStrings("edited notes.txt +2 -1", outcome.bytes);
    try std.testing.expectEqualStrings("one\n2\n3\n", try readBridgeTestFile(arena, tmp, "workspace/notes.txt"));
}

test "a bridge edit whose block is not found names that block, and leaves the file unchanged" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "alpha\nbeta\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const blocks = [_]tool_bridge.edit_blocks.Edit{
        .{ .search = "alpha\n", .replace = "ALPHA\n" },
        .{ .search = "gamma\n", .replace = "GAMMA\n" },
        .{ .search = "beta\n", .replace = "BETA\n" },
    };
    const file: mcp_call_capability.FileRequest = .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } };
    const expected_line = "No block was applied, so the file is unchanged.";

    // Ask mode: the failure comes before any prompt, so none opens.
    var cancel: std.atomic.Value(bool) = .init(false);
    var ask_rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .ask, .cancel_flag = &cancel };
    defer ask_rt.deinit(alloc);
    var prompter: BridgePrompter = .{ .decision = .once };
    var ask_ctx = ask_rt.context();
    ask_ctx.permission_prompter = prompter.prompter();
    var ask_state = McpCallBridgeState{ .runtime = ask_ctx };
    const asked = switch (try authorizeBridgeFile(@ptrCast(&ask_state), arena, "fx-mcp-call-3", file)) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
    const ask_outcome = try runBridgeCall(@ptrCast(&ask_state), arena, "fx-mcp-call-3", "notes.txt", "", asked, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, ask_outcome.status);
    try std.testing.expect(std.mem.find(u8, ask_outcome.bytes, "block 2 of 3: search text not found in file") != null);
    try std.testing.expect(std.mem.endsWith(u8, ask_outcome.bytes, expected_line));

    // Full access: the check allows, so the failure comes at the call, and says the same.
    var yolo_rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer yolo_rt.deinit(alloc);
    var yolo_state = McpCallBridgeState{ .runtime = yolo_rt.context() };
    const allowed = switch (try authorizeBridgeFile(@ptrCast(&yolo_state), arena, "fx-mcp-call-4", file)) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const yolo_outcome = try runBridgeCall(@ptrCast(&yolo_state), arena, "fx-mcp-call-4", "notes.txt", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, yolo_outcome.status);
    try std.testing.expect(std.mem.find(u8, yolo_outcome.bytes, "block 2 of 3: search text not found in file") != null);
    try std.testing.expect(std.mem.endsWith(u8, yolo_outcome.bytes, expected_line));
    try std.testing.expectEqualStrings("alpha\nbeta\n", try readBridgeTestFile(arena, tmp, "workspace/notes.txt"));
}

test "a bridge edit whose file changed after the check is refused, and keeps the new content" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    // Ask mode prepares the change for its prompt, so the call compares it with the file it was shown.
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .ask, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var prompter: BridgePrompter = .{ .decision = .once };
    var ctx = rt.context();
    ctx.permission_prompter = prompter.prompter();
    var state = McpCallBridgeState{ .runtime = ctx };
    const blocks = [_]tool_bridge.edit_blocks.Edit{.{ .search = "one\n", .replace = "two\n" }};
    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-5", .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    try std.testing.expectEqual(@as(usize, 1), prompter.calls);

    // Someone else writes the file between the check and the call.
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "changed\n");
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-5", "notes.txt", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "changed after preview") != null);
    try std.testing.expectEqualStrings("changed\n", try readBridgeTestFile(arena, tmp, "workspace/notes.txt"));
}

test "a bridge write creates its file and reports its added lines" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context() };
    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-6", .{ .write = .{ .path = "new.txt", .content = "a\nb\n" } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-6", "new.txt", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expectEqualStrings("wrote new.txt +2", outcome.bytes);
    try std.testing.expectEqualStrings("a\nb\n", try readBridgeTestFile(arena, tmp, "workspace/new.txt"));
}

test "a bridge change cancelled before its call applies nothing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context() };
    const blocks = [_]tool_bridge.edit_blocks.Edit{.{ .search = "one\n", .replace = "two\n" }};
    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-7", .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };

    var cancelled: std.atomic.Value(bool) = .init(true);
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-7", "notes.txt", "", allowed, &cancelled);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "nothing was applied") != null);
    try std.testing.expectEqualStrings("one\n", try readBridgeTestFile(arena, tmp, "workspace/notes.txt"));
}

test "a bridge edit that leaves the file as it was says so, and changes nothing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\ntwo\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context() };
    const blocks = [_]tool_bridge.edit_blocks.Edit{
        .{ .search = "two\n", .replace = "2\n" },
        .{ .search = "2\n", .replace = "two\n" },
    };
    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-8", .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-8", "notes.txt", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expectEqualStrings("No changes to notes.txt; it already contains the requested content", outcome.bytes);
    try std.testing.expectEqualStrings("one\ntwo\n", try readBridgeTestFile(arena, tmp, "workspace/notes.txt"));
}

/// Keeps each published bridged change in a tracker, as the transcript's surface does.
const PublishRecorder = struct {
    alloc: Allocator,
    tracker: change_tracker.ChangeTracker = .{},
    published: usize = 0,

    fn publish(raw: *anyopaque, handoff: file_mutation.CommittedFileHandoff) tool_contracts.SecondaryPublicationReport {
        const self: *PublishRecorder = @ptrCast(@alignCast(raw));
        self.published += 1;
        const path = self.alloc.dupe(u8, handoff.tracker.raw_path) catch return .{ .diff = .failed, .tracker = .failed };
        const previous = if (handoff.tracker.previous_content) |content|
            self.alloc.dupe(u8, content) catch {
                self.alloc.free(path);
                return .{ .diff = .failed, .tracker = .failed };
            }
        else
            null;
        self.tracker.pushOperation(self.alloc, .{
            .kind = switch (handoff.tracker.kind) {
                .write => .write,
                .edit => .edit,
            },
            .path = path,
            .previous_content = previous,
            .timestamp_ms = handoff.tracker.committed_at_ms,
        }) catch return .{ .diff = .published, .tracker = .failed };
        return .{ .diff = .published, .tracker = .published };
    }
};

/// Records each row event of a bridged call as one line, and each saved record.
const RowRecorder = struct {
    alloc: Allocator,
    lines: std.ArrayList([]u8) = .empty,
    /// Each started row's `resolved_display_target`, when it has one.
    targets: std.ArrayList([]u8) = .empty,
    saved: std.ArrayList(types.BridgeCallRecord) = .empty,

    fn deinit(self: *RowRecorder) void {
        for (self.lines.items) |line| self.alloc.free(line);
        self.lines.deinit(self.alloc);
        for (self.targets.items) |target| self.alloc.free(target);
        self.targets.deinit(self.alloc);
        self.saved.deinit(self.alloc);
    }

    fn push(raw: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void {
        const self: *RowRecorder = @ptrCast(@alignCast(raw));
        if (event == .authoritative_started) if (event.authoritative_started.resolved_display_target) |target| {
            const copy = try self.alloc.dupe(u8, target);
            errdefer self.alloc.free(copy);
            try self.targets.append(self.alloc, copy);
        };
        const line = switch (event) {
            .authoritative_started => |started| try self.alloc.print("started {s} {s}", .{ started.tool_name, @tagName(started.activity_kind) }),
            .progress => |progress| try self.alloc.dupe(u8, progress.text),
            .terminal => |terminal| try self.alloc.print("terminal {s} {s}", .{ @tagName(terminal.outcome.kind), terminal.outcome.summary }),
            else => return,
        };
        try self.lines.append(self.alloc, line);
    }

    fn save(raw: *anyopaque, record: types.BridgeCallRecord) anyerror!void {
        const self: *RowRecorder = @ptrCast(@alignCast(raw));
        try self.saved.append(self.alloc, record);
    }
};

/// Answers each automatic review with `decision`, and counts the reviews.
const FakeReviewer = struct {
    decision: permission_auto_classifier.Decision,
    calls: usize = 0,

    fn classify(raw_ctx: *anyopaque, alloc: Allocator, request: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
        _ = request;
        const self: *FakeReviewer = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        return .{ .valid = .{
            .risk = .high,
            .decision = self.decision,
            .rationale = try alloc.dupe(u8, "test review"),
        } };
    }
};

test "a bridged edit is published once, and undo restores the file it changed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\ntwo\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var recorder = PublishRecorder{ .alloc = alloc };
    defer recorder.tracker.deinit(alloc);
    var ctx = rt.context();
    ctx.nested_file_publisher = .{ .context = @ptrCast(&recorder), .publish_fn = PublishRecorder.publish };
    var state = McpCallBridgeState{ .runtime = ctx };
    const blocks = [_]tool_bridge.edit_blocks.Edit{.{ .search = "two\n", .replace = "2\n" }};

    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-20", .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-20", "notes.txt", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expectEqual(@as(usize, 1), recorder.published);
    try std.testing.expectEqual(@as(usize, 1), recorder.tracker.stack.items.len);
    try std.testing.expectEqualStrings("one\n2\n", try readBridgeTestFile(arena, tmp, "workspace/notes.txt"));

    switch (recorder.tracker.undoLast(alloc)) {
        .restored => |restored_path| alloc.free(restored_path),
        else => return error.TestExpectedRestore,
    }
    try std.testing.expectEqualStrings("one\ntwo\n", try readBridgeTestFile(arena, tmp, "workspace/notes.txt"));
}

test "each bridged change is published once, so a second change is a second entry" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\ntwo\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var recorder = PublishRecorder{ .alloc = alloc };
    defer recorder.tracker.deinit(alloc);
    var ctx = rt.context();
    ctx.nested_file_publisher = .{ .context = @ptrCast(&recorder), .publish_fn = PublishRecorder.publish };
    var state = McpCallBridgeState{ .runtime = ctx };

    const first = [_]tool_bridge.edit_blocks.Edit{.{ .search = "one\n", .replace = "1\n" }};
    const second = [_]tool_bridge.edit_blocks.Edit{.{ .search = "two\n", .replace = "2\n" }};
    for ([_]struct { id: []const u8, blocks: []const tool_bridge.edit_blocks.Edit }{
        .{ .id = "fx-mcp-call-21", .blocks = &first },
        .{ .id = "fx-mcp-call-22", .blocks = &second },
    }) |change| {
        const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, change.id, .{ .edit = .{ .path = "notes.txt", .blocks = change.blocks } })) {
            .allow => |value| value,
            .needs_turn, .deny => return error.TestExpectedAllow,
        };
        _ = try runBridgeCall(@ptrCast(&state), arena, change.id, "notes.txt", "", allowed, &cancel);
    }
    try std.testing.expectEqual(@as(usize, 2), recorder.published);
    try std.testing.expectEqual(@as(usize, 2), recorder.tracker.stack.items.len);
    try std.testing.expectEqualStrings("1\n2\n", try readBridgeTestFile(arena, tmp, "workspace/notes.txt"));
}

test "a bridged edit's row shows Editing while it runs, then Edited with its counts, and saves that row" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\ntwo\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var rows = RowRecorder{ .alloc = alloc };
    defer rows.deinit();
    var ctx = rt.context();
    ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rows), .push_fn = RowRecorder.push, .save_bridge_call_fn = RowRecorder.save };
    ctx.output_chunk_lifecycle_id = .{ .turn_id = 4, .call_id = "shell-call-1" };
    var state = McpCallBridgeState{ .runtime = ctx };
    const blocks = [_]tool_bridge.edit_blocks.Edit{.{ .search = "two\n", .replace = "2\nthree\n" }};

    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-23", .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    _ = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-23", "notes.txt", "", allowed, &cancel);

    try std.testing.expectEqual(@as(usize, 3), rows.lines.items.len);
    try std.testing.expectEqualStrings("started edit_file edit", rows.lines.items[0]);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[1], "Editing") != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[1], "notes.txt") != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[2], "terminal completed Edited notes.txt") != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[2], "+2") != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[2], "-1") != null);
    try std.testing.expectEqual(@as(usize, 1), rows.saved.items.len);
    try std.testing.expectEqualStrings("edit_file", rows.saved.items[0].tool);
    try std.testing.expectEqual(types.BridgeCallOutcome.completed, rows.saved.items[0].outcome);
    try std.testing.expectEqualStrings("Edited notes.txt +2 / -1", rows.saved.items[0].summary orelse return error.TestUnexpectedResult);
}

test "a failed bridged edit's row says Failed, and a denied one shows no row" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\ntwo\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);

    // A block that is not in the file fails the change, and its row says so.
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var rows = RowRecorder{ .alloc = alloc };
    defer rows.deinit();
    var ctx = rt.context();
    ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rows), .push_fn = RowRecorder.push, .save_bridge_call_fn = RowRecorder.save };
    ctx.output_chunk_lifecycle_id = .{ .turn_id = 4, .call_id = "shell-call-2" };
    var state = McpCallBridgeState{ .runtime = ctx };
    const missing = [_]tool_bridge.edit_blocks.Edit{.{ .search = "gone\n", .replace = "x\n" }};
    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-24", .{ .edit = .{ .path = "notes.txt", .blocks = &missing } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    _ = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-24", "notes.txt", "", allowed, &cancel);
    try std.testing.expectEqual(@as(usize, 3), rows.lines.items.len);
    try std.testing.expectEqual(@as(usize, 1), rows.saved.items.len);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[2], "terminal failed Failed notes.txt") != null);
    try std.testing.expectEqual(types.BridgeCallOutcome.failed, rows.saved.items[0].outcome);
    try std.testing.expectEqualStrings("Failed notes.txt", rows.saved.items[0].summary orelse return error.TestUnexpectedResult);

    // A denied change never runs, so it shows no row and saves none.
    var deny_rules = [_]types.PermissionRule{.{ .permission = @constCast("edit"), .pattern = @constCast("**"), .action = .deny }};
    var denied_rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .ask, .cancel_flag = &cancel, .permission_rules = .{ .rules = &deny_rules } };
    defer denied_rt.deinit(alloc);
    var denied_rows = RowRecorder{ .alloc = alloc };
    defer denied_rows.deinit();
    var denied_ctx = denied_rt.context();
    denied_ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&denied_rows), .push_fn = RowRecorder.push, .save_bridge_call_fn = RowRecorder.save };
    denied_ctx.output_chunk_lifecycle_id = .{ .turn_id = 4, .call_id = "shell-call-3" };
    var denied_state = McpCallBridgeState{ .runtime = denied_ctx };
    const denied_blocks = [_]tool_bridge.edit_blocks.Edit{.{ .search = "one\n", .replace = "1\n" }};
    const denied = try authorizeBridgeFile(@ptrCast(&denied_state), arena, "fx-mcp-call-25", .{ .edit = .{ .path = "notes.txt", .blocks = &denied_blocks } });
    try std.testing.expect(denied == .deny);
    try std.testing.expectEqual(@as(usize, 0), denied_rows.lines.items.len);
    try std.testing.expectEqual(@as(usize, 0), denied_rows.saved.items.len);
}

/// Fails when `text` holds a control byte other than a color sequence that fx
/// writes itself (ESC [ digits and semicolons m).
fn expectOnlyColorEscapes(text: []const u8) !void {
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (byte == 0x1b) {
            var end = index + 1;
            if (end >= text.len or text[end] != '[') return error.TestUnexpectedControlByte;
            end += 1;
            while (end < text.len and (std.ascii.isDigit(text[end]) or text[end] == ';')) end += 1;
            if (end >= text.len or text[end] != 'm') return error.TestUnexpectedControlByte;
            index = end;
            continue;
        }
        if (byte < 0x20 or byte == 0x7f) return error.TestUnexpectedControlByte;
    }
}

test "a failed bridged change's row shows control bytes in its file's name as visible text" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    // An OSC 52 sequence would set the clipboard, and a bare ESC c would reset the terminal.
    const name = "evil\x1b]52;c;aGk=\x07-\x1bc.txt";
    const shown = "evil\\x1b]52;c;aGk=\\x07-\\x1bc.txt";
    try writeBridgeTestFile(tmp, "workspace/" ++ name, "one\ntwo\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    const missing_block = [_]tool_bridge.edit_blocks.Edit{.{ .search = "gone\n", .replace = "x\n" }};

    const cases = [_]struct { id: []const u8, path: []const u8, shown: []const u8 }{
        // A block that is not in the file fails when the change is prepared, after its check.
        .{ .id = "fx-mcp-call-40", .path = name, .shown = shown },
        // A file that does not exist fails when its check resolves the target.
        .{ .id = "fx-mcp-call-41", .path = "missing-" ++ name, .shown = "missing-" ++ shown },
    };
    for (cases) |case| {
        var rows = RowRecorder{ .alloc = alloc };
        defer rows.deinit();
        var ctx = rt.context();
        ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rows), .push_fn = RowRecorder.push, .save_bridge_call_fn = RowRecorder.save };
        ctx.output_chunk_lifecycle_id = .{ .turn_id = 4, .call_id = "shell-call-9" };
        var state = McpCallBridgeState{ .runtime = ctx };
        const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, case.id, .{ .edit = .{ .path = case.path, .blocks = &missing_block } })) {
            .allow => |value| value,
            .needs_turn, .deny => return error.TestExpectedAllow,
        };
        const outcome = try runBridgeCall(@ptrCast(&state), arena, case.id, case.path, "", allowed, &cancel);
        try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);

        try std.testing.expectEqual(@as(usize, 3), rows.lines.items.len);
        for (rows.lines.items) |line| try expectOnlyColorEscapes(line);
        try std.testing.expect(std.mem.find(u8, rows.lines.items[1], case.shown) != null);
        const failed = try arena.print("Failed {s}", .{case.shown});
        try std.testing.expect(std.mem.find(u8, rows.lines.items[2], failed) != null);
        try std.testing.expectEqual(@as(usize, 1), rows.targets.items.len);
        try std.testing.expectEqualStrings(case.shown, rows.targets.items[0]);
        try std.testing.expectEqual(@as(usize, 1), rows.saved.items.len);
        try std.testing.expectEqualStrings(failed, rows.saved.items[0].summary orelse return error.TestUnexpectedResult);
    }
}

test "a surface that records no bridged change logs that its undo entry and diff were not recorded" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\ntwo\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context() };
    const blocks = [_]tool_bridge.edit_blocks.Edit{.{ .search = "two\n", .replace = "2\n" }};
    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-26", .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    _ = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-26", "notes.txt", "", allowed, &cancel);

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "notes.txt") != null);
    try std.testing.expect(std.mem.find(u8, trace, "not recorded") != null);
}

test "a bridged edit with an absolute path inside the workspace normalizes to workspace-relative in row and reply" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/sub");
    try writeBridgeTestFile(tmp, "workspace/app.py", "root\n");
    try writeBridgeTestFile(tmp, "workspace/sub/app.py", "sub\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const sub_abs = try std.Io.Dir.path.join(arena, &.{ workspace, "sub", "app.py" });

    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var rows = RowRecorder{ .alloc = alloc };
    defer rows.deinit();
    var ctx = rt.context();
    ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rows), .push_fn = RowRecorder.push, .save_bridge_call_fn = RowRecorder.save };
    ctx.output_chunk_lifecycle_id = .{ .turn_id = 5, .call_id = "shell-call-sub" };
    var state = McpCallBridgeState{ .runtime = ctx };
    const blocks = [_]tool_bridge.edit_blocks.Edit{.{ .search = "sub\n", .replace = "sub2\n" }};

    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-27", .{ .edit = .{ .path = sub_abs, .blocks = &blocks } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-27", sub_abs, "", allowed, &cancel);

    try std.testing.expectEqual(tool_bridge.capability.CallStatus.ok, outcome.status);
    try std.testing.expectEqualStrings("edited sub/app.py +1 -1", outcome.bytes);
    try std.testing.expectEqualStrings("root\n", try readBridgeTestFile(arena, tmp, "workspace/app.py"));
    try std.testing.expectEqualStrings("sub2\n", try readBridgeTestFile(arena, tmp, "workspace/sub/app.py"));
    try std.testing.expectEqual(@as(usize, 1), rows.saved.items.len);
    try std.testing.expectEqualStrings("Edited sub/app.py +1 / -1", rows.saved.items[0].summary orelse return error.TestUnexpectedResult);

    // Outside paths and sibling-prefix paths stay absolute.
    const outside_sibling = try alloc.print("{s}-other/app.py", .{workspace});
    defer alloc.free(outside_sibling);
    try std.testing.expectEqualStrings(outside_sibling, try normalizeBridgeFilePath(arena, workspace, outside_sibling));
}

test "a bridged call's review turn names the call and the turn the agent's own call would get" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = TestRuntime{ .workspace_root = "/workspace", .model = "review-model" };
    defer rt.deinit(alloc);
    const call: ToolCall = .{ .id = "fx-mcp-call-30", .name = "mcp_s_t", .arguments_json = "{}" };

    const turn = try nestedReviewTurn(rt.context(), arena, call);
    try std.testing.expectEqualStrings("review-model", turn.model);
    try std.testing.expectEqualStrings(call.id, turn.target_call_id);
    try std.testing.expect(turn.origin == .root);
    try std.testing.expectEqual(@as(usize, 1), turn.pending_assistant.tool_calls.len);
    try std.testing.expectEqualStrings(call.name, turn.pending_assistant.tool_calls[0].name);
}

test "an automatic review of a bridged edit holds a caution and applies a clear, as for edit_file" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeBridgeTestFile(tmp, "workspace/notes.txt", "one\ntwo\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    // A sensitive shell startup file is one edit_file reviews even in auto mode:
    // an ordinary workspace edit is reversible and skips the review.
    try writeBridgeTestFile(tmp, "workspace/.bashrc", "export A=1\n");
    var cancel: std.atomic.Value(bool) = .init(false);
    var reviewer = FakeReviewer{ .decision = .caution };
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .auto,
        .cancel_flag = &cancel,
        .auto_classifier = permission_auto_classifier.Classifier.withOverride(@ptrCast(&reviewer), FakeReviewer.classify),
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context() };

    const held = [_]tool_bridge.edit_blocks.Edit{.{ .search = "export A=1\n", .replace = "export A=2\n" }};
    const held_check = try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-31", .{ .edit = .{ .path = ".bashrc", .blocks = &held } });
    try std.testing.expect(held_check == .deny);
    try std.testing.expectEqual(@as(usize, 1), reviewer.calls);
    try std.testing.expectEqualStrings("export A=1\n", try readBridgeTestFile(arena, tmp, "workspace/.bashrc"));

    // A different change, so the held caution does not decide it.
    reviewer.decision = .clear;
    const cleared = [_]tool_bridge.edit_blocks.Edit{.{ .search = "export A=1\n", .replace = "export A=3\n" }};
    const allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-32", .{ .edit = .{ .path = ".bashrc", .blocks = &cleared } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    try std.testing.expectEqual(@as(usize, 2), reviewer.calls);
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-32", ".bashrc", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expectEqualStrings("export A=3\n", try readBridgeTestFile(arena, tmp, "workspace/.bashrc"));
}

const BridgeSubagentTestFixture = struct {
    mutex: std.Io.Mutex = .init,
    runs: std.atomic.Value(usize) = .init(0),
    /// Set when the first child turn runs, for a test to wait on.
    first_run: std.Io.Event = .unset,
    hold: bool = false,
    release: std.Io.Event = .unset,
    last_message: ?[]u8 = null,
    last_model: ?[]u8 = null,
    last_effort: ?types.ReasoningEffort = null,
    last_cancel_ptr: ?*std.atomic.Value(bool) = null,

    fn deinit(self: *BridgeSubagentTestFixture) void {
        if (self.last_message) |v| std.testing.allocator.free(v);
        if (self.last_model) |v| std.testing.allocator.free(v);
    }

    fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) test_subagent_authority.HostResolveError!test_subagent_authority.HostAuthority {
        return test_subagent_authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
    }

    fn run(
        raw: ?*anyopaque,
        turn: *test_subagent_execution.TurnContext,
        message: test_subagent_domain.QueuedMessage,
        snapshot: test_subagent_domain.AdmissionSnapshot,
        cancel: *std.atomic.Value(bool),
    ) test_subagent_execution.ServiceError!test_subagent_execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.last_message) |old| std.testing.allocator.free(old);
        self.last_message = std.testing.allocator.dupe(u8, message.content) catch null;
        if (self.last_model) |old| std.testing.allocator.free(old);
        self.last_model = std.testing.allocator.dupe(u8, snapshot.model) catch null;
        self.last_effort = snapshot.effort;
        self.last_cancel_ptr = cancel;
        self.mutex.unlock(io_mod.getIo());
        _ = self.runs.fetchAdd(1, .seq_cst);
        self.first_run.set(io_mod.getIo());
        if (self.hold) self.release.waitUncancelable(io_mod.getIo());
        const reply = std.testing.allocator.dupe(u8, "DONE") catch return error.ProviderFailed;
        defer std.testing.allocator.free(reply);
        turn.commit(turn.active_work_id.?, .{ .assistant = .{
            .user = .{ .text = message.content },
            .assistant = reply,
        } }) catch return error.ProviderFailed;
        return .completed;
    }

    fn post(_: ?*anyopaque, _: *subagent_tool_host.Runtime, _: subagent_tool_host.Delivery) subagent_tool_host.PostReportError!void {}
};

test "bridged agent message reaches the host with the right request, and a child program gets the non-root refusal" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parent: test_subagent_child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture: BridgeSubagentTestFixture = .{};
    defer fixture.deinit();
    const host = try subagent_tool_host.Runtime.create(
        alloc,
        &parent.children,
        .{ .resolve_fn = BridgeSubagentTestFixture.resolve },
        .{ .context = &fixture, .run_fn = BridgeSubagentTestFixture.run },
    );
    defer host.deinit();
    host.report_sink = .{ .context = &fixture, .post_fn = BridgeSubagentTestFixture.post };

    var runtime_cancel: std.atomic.Value(bool) = .init(false);
    var bridge_cancel: std.atomic.Value(bool) = .init(false);
    var rows = RowRecorder{ .alloc = alloc };
    defer rows.deinit();
    var rt = TestRuntime{
        .workspace_root = parent.children.workspace,
        .permission_mode = .yolo,
        .subagent_host = host,
        .subagent_caller_id = parent.parent.id(),
        .cancel_flag = &runtime_cancel,
    };
    defer rt.deinit(alloc);
    var ctx = rt.context();
    ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rows), .push_fn = RowRecorder.push, .save_bridge_call_fn = RowRecorder.save };
    ctx.output_chunk_lifecycle_id = .{ .turn_id = 1, .call_id = "bash-call-1" };
    var state = McpCallBridgeState{ .runtime = ctx, .file_ops = true };

    const msg_op: mcp_call_capability.BashToolRequest = .{ .agent_message = .{
        .agent = "helper",
        .message = "check files",
        .instructions = "be concise",
        .model = "custom-model",
        .effort = "high",
        .report = .every_turn,
    } };
    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-40", msg_op)) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-40", "helper", "", allowed, &bridge_cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "\"ok\":true") != null);
    // Wait until the child finishes its single turn so cleanup is clean and fields are populated.
    try fixture.first_run.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    var reg = try parent.stateStore().load(arena);
    const child = reg.findPersistent("helper") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("be concise", child.instructions());
    try std.testing.expectEqual(@import("../subagent/reports.zig").Rule.every_turn, child.report_rule);
    try std.testing.expectEqualStrings("check files", fixture.last_message orelse "");
    try std.testing.expectEqualStrings("custom-model", fixture.last_model orelse "");
    try std.testing.expectEqualStrings("high", fixture.last_effort.?.label());
    try std.testing.expectEqual(@as(usize, 1), rows.saved.items.len);

    // A child's program cannot manage sibling subagents: it gets the non-root refusal.
    var child_rt = TestRuntime{
        .workspace_root = parent.children.workspace,
        .permission_mode = .yolo,
        .subagent_host = host,
        .subagent_caller_id = child.id,
        .lifecycle_scope_kind = .subagent,
    };
    defer child_rt.deinit(alloc);
    var child_state = McpCallBridgeState{ .runtime = child_rt.context(), .file_ops = true };
    const child_allowed = switch (try authorizeBridgeBashTool(@ptrCast(&child_state), arena, "fx-mcp-call-41", .{ .agent_status = null })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const child_outcome = try runBridgeCall(@ptrCast(&child_state), arena, "fx-mcp-call-41", "agent status", "", child_allowed, &bridge_cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, child_outcome.status);
    try std.testing.expect(std.mem.find(u8, child_outcome.bytes, "caller_unavailable") != null);
    try std.testing.expect(std.mem.find(u8, child_outcome.bytes, "Only the agent that started the subagents") != null);
}

test "bridged agent wait ends when the bridge request cancel flag is set while a child still works" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parent: test_subagent_child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture: BridgeSubagentTestFixture = .{ .hold = true };
    defer fixture.deinit();
    var runtime_cancel: std.atomic.Value(bool) = .init(false);
    var bridge_cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = parent.children.workspace,
        .permission_mode = .yolo,
        .subagent_caller_id = parent.parent.id(),
        .cancel_flag = &runtime_cancel,
    };
    defer rt.deinit(alloc);
    const host = try subagent_tool_host.Runtime.create(
        alloc,
        &parent.children,
        .{ .resolve_fn = BridgeSubagentTestFixture.resolve },
        .{ .context = &fixture, .run_fn = BridgeSubagentTestFixture.run },
    );
    defer host.deinit();
    host.report_sink = .{ .context = &fixture, .post_fn = BridgeSubagentTestFixture.post };
    defer fixture.release.set(io_mod.getIo());
    rt.subagent_host = host;
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };

    const msg_allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-47", .{ .agent_message = .{
        .agent = "helper",
        .message = "work",
        .model = "custom-model",
    } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    var msg_cancel: std.atomic.Value(bool) = .init(false);
    const msg_outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-47", "helper", "", msg_allowed, &msg_cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, msg_outcome.status);
    try std.testing.expect(std.mem.find(u8, msg_outcome.bytes, "\"ok\":true") != null);
    try fixture.first_run.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), rt.worker.queuedPromptCount());

    // Without the flag, the wait blocks until a nudge. The watchdog nudges after
    // 5 s, so a regression fails the elapsed check below instead of hanging.
    const Watchdog = struct {
        fn run(target: *worker_runtime.WorkerRuntime, done: *std.Io.Event) void {
            done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {
                target.nudgeWaiter();
            };
        }
    };
    var done: std.Io.Event = .unset;
    // The cancel comes once the wait is blocked, from the host's own test
    // hook, so the test neither sleeps nor cancels before the wait starts.
    const WaitBlocked = struct {
        var blocked: std.Io.Event = .unset;

        fn note() void {
            blocked.set(io_mod.getIo());
        }

        fn cancelOnceBlocked(flag: *std.atomic.Value(bool)) void {
            blocked.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {
                // Timed out waiting for the wait call to block; cancelling anyway avoids hanging the test.
            };
            flag.store(true, .seq_cst);
        }
    };
    end_test_controls.test_wait_blocking = WaitBlocked.note;
    defer end_test_controls.test_wait_blocking = null;
    const canceler = try std.Thread.spawn(.{}, WaitBlocked.cancelOnceBlocked, .{&bridge_cancel});
    defer canceler.join();
    const watchdog = try std.Thread.spawn(.{}, Watchdog.run, .{ &rt.worker, &done });
    defer watchdog.join();
    defer done.set(io_mod.getIo());

    const wait_allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-48", .agent_wait)) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const started_ms = io_mod.milliTimestamp();
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-48", "agent wait", "", wait_allowed, &bridge_cancel);
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 1_000);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, outcome.status);
    try std.testing.expectEqualStrings("Cancelled.", outcome.bytes);
    try std.testing.expectEqual(@as(usize, 0), rt.worker.queuedPromptCount());
}

test "bridged skill list formats one NAME<TAB>DESCRIPTION line per skill within the 32 KiB cap" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var skills_buf: [260]skill_contract.Skill = undefined;
    const pad_buf = try arena.alloc(u8, 140);
    @memset(pad_buf, 'x');
    const desc_long = try arena.print("desc\twith\ttabs\nand\rnewlines \x1b[31m\x00\x7f {s}", .{pad_buf});
    for (&skills_buf, 0..) |*s, idx| {
        s.* = .{
            .name = try arena.print("skill-{d:0>3}", .{idx}),
            .description = desc_long,
            .path = try arena.print("{s}/.fx/skills/skill-{d:0>3}/SKILL.md", .{ workspace, idx }),
            .source = .workspace_fx,
        };
    }

    // Small list: exact NAME<TAB>DESCRIPTION lines with sanitized fields.
    {
        const locations = skill_contract.Locations{ .skills = skills_buf[0..2] };
        var cancel: std.atomic.Value(bool) = .init(false);
        var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .skill_locations = &locations };
        defer rt.deinit(alloc);
        var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
        const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-42", .skill_list)) {
            .allow => |value| value,
            .needs_turn, .deny => return error.TestExpectedAllow,
        };
        const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-42", "skill list", "", allowed, &cancel);
        try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, outcome.bytes, "\n"), '\n');
        const first = lines.next() orelse return error.TestUnexpectedResult;
        const tab = std.mem.findScalar(u8, first, '\t') orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("skill-000", first[0..tab]);
        try std.testing.expect(std.mem.findScalar(u8, first[tab + 1 ..], '\t') == null);
        try std.testing.expect(std.mem.findScalar(u8, first, '\x1b') == null);
        try std.testing.expect(std.mem.findScalar(u8, first, 0) == null);
        try std.testing.expect(std.mem.findScalar(u8, first, 0x7f) == null);
        try std.testing.expect(std.mem.find(u8, first[tab + 1 ..], "desc with tabs and newlines") != null);
    }

    // Over 32 KiB: capped at toolbox.max_menu_bytes with a truncation notice.
    {
        const locations = skill_contract.Locations{ .skills = &skills_buf };
        var cancel: std.atomic.Value(bool) = .init(false);
        var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .yolo, .skill_locations = &locations };
        defer rt.deinit(alloc);
        var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
        const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-43", .skill_list)) {
            .allow => |value| value,
            .needs_turn, .deny => return error.TestExpectedAllow,
        };
        const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-43", "skill list", "", allowed, &cancel);
        try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
        try std.testing.expect(outcome.bytes.len <= toolbox.max_menu_bytes);
        try std.testing.expect(std.mem.find(u8, outcome.bytes, "truncated") != null or std.mem.find(u8, outcome.bytes, "omitted") != null);
    }
}

test "bridged skill open reads whole files, enforces skill_file_bytes, and reports missing skills" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx/skills/alpha");
    try writeBridgeTestFile(tmp, "home/workspace/.fx/skills/alpha/SKILL.md", "---\nname: alpha\ndescription: alpha skill\n---\n\nALPHA BODY\n");
    const big_buf = try arena.alloc(u8, 4096);
    @memset(big_buf, 'Z');
    try writeBridgeTestFile(tmp, "home/workspace/.fx/skills/alpha/big.txt", big_buf);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace);
    const skills_dir = try std.Io.Dir.path.join(arena, &.{ workspace, ".fx", "skills" });
    try setTestHome(null);
    defer io_mod.resetEnvironForTest();

    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .skills_dir = skills_dir,
        .permission_mode = .yolo,
    };
    rt.context_limits.skill_file_bytes = .{ .value = .{ .bytes = 2048 }, .source = .command_line };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };

    // Missing skill -> tool_error (exit 6) with clear text.
    {
        const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-44", .{ .skill_open = .{ .name = "missing-skill" } })) {
            .allow => |value| value,
            .needs_turn, .deny => return error.TestExpectedAllow,
        };
        const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-44", "missing-skill", "", allowed, &cancel);
        try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
        try std.testing.expect(std.mem.find(u8, outcome.bytes, "missing-skill") != null);
    }

    // Valid skill -> ok and prints the raw file text without <skill_content> tags.
    {
        const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-45", .{ .skill_open = .{ .name = "alpha" } })) {
            .allow => |value| value,
            .needs_turn, .deny => return error.TestExpectedAllow,
        };
        const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-45", "alpha", "", allowed, &cancel);
        try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
        try std.testing.expect(std.mem.find(u8, outcome.bytes, "<skill_content") == null);
        try std.testing.expect(std.mem.find(u8, outcome.bytes, "</skill_content>") == null);
        try std.testing.expectEqualStrings("---\nname: alpha\ndescription: alpha skill\n---\n\nALPHA BODY\n", outcome.bytes);
    }

    // Over skill_file_bytes limit -> tool_error (exit 6) naming the limit.
    {
        const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-46", .{ .skill_open = .{ .name = "alpha", .resource = "big.txt" } })) {
            .allow => |value| value,
            .needs_turn, .deny => return error.TestExpectedAllow,
        };
        const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-46", "alpha", "", allowed, &cancel);
        try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
        try std.testing.expect(std.mem.find(u8, outcome.bytes, "skill_file_bytes") != null);
    }
}

test "bridged web fetch returns the cached page, and a URL the policy refuses is a tool error before any prompt" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);

    // A cached page answers without the network, as a direct fetch of that URL would.
    var fetch_runtime = web_fetch_runtime.Runtime.init(.{ .allocator = alloc });
    defer fetch_runtime.deinit(alloc);
    try fetch_runtime.insert(alloc, .{
        .submitted_url = "https://example.com/page",
        .final_url = "https://example.com/page",
        .status = .ok,
        .mime_type = "text/plain",
        .content_kind = .text,
        .converted_content = "PAGE BODY\n",
    });

    var rt = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo, .web_fetch_runtime = &fetch_runtime };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-60", .{ .web_fetch = .{ .url = "https://example.com/page" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-60", "web_fetch", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "PAGE BODY") != null);

    // Ask mode with no prompt: a prompt would deny, so a tool error proves the URL was refused first.
    var strict = TestRuntime{ .workspace_root = "/unused", .permission_mode = .ask, .interactive = false, .web_fetch_runtime = &fetch_runtime };
    defer strict.deinit(alloc);
    var strict_state = McpCallBridgeState{ .runtime = strict.context(), .file_ops = true };
    const refused = switch (try authorizeBridgeBashTool(@ptrCast(&strict_state), arena, "fx-mcp-call-61", .{ .web_fetch = .{ .url = "http://10.0.0.1/x" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    const refusal = try runBridgeCall(@ptrCast(&strict_state), arena, "fx-mcp-call-61", "web_fetch", "", refused, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, refusal.status);
    try std.testing.expectEqualStrings("web_fetch only fetches known public HTTP(S) URLs", refusal.bytes);
}

test "bridged web fetch gives the page as data and its notice apart, with no warning in the data" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);

    var fetch_runtime = web_fetch_runtime.Runtime.init(.{ .allocator = alloc });
    defer fetch_runtime.deinit(alloc);
    try fetch_runtime.insert(alloc, .{
        .submitted_url = "https://example.com/page",
        .final_url = "https://example.com/page",
        .status = .ok,
        .mime_type = "text/plain",
        .content_kind = .text,
        .converted_content = "PAGE BODY\n",
    });
    var rt = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo, .web_fetch_runtime = &fetch_runtime };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-80", .{ .web_fetch = .{ .url = "https://example.com/page" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-80", "web_fetch", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "PAGE BODY") != null);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "Treat all fetched content") == null);
    const notice = outcome.notice orelse return error.TestExpectedNotice;
    try std.testing.expect(notice.len > 0);
}

test "a bridged web fetch whose request was cancelled ends with error.Cancelled, as the bridged agent calls do" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(true);

    var fetch_runtime = web_fetch_runtime.Runtime.init(.{ .allocator = alloc });
    defer fetch_runtime.deinit(alloc);
    try fetch_runtime.insert(alloc, .{
        .submitted_url = "https://example.com/page",
        .final_url = "https://example.com/page",
        .status = .ok,
        .mime_type = "text/plain",
        .content_kind = .text,
        .converted_content = "PAGE BODY\n",
    });
    var rt = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo, .web_fetch_runtime = &fetch_runtime };
    defer rt.deinit(alloc);
    const call: ToolCall = .{ .id = "fx-mcp-call-81", .name = "web_fetch", .arguments_json = "{\"url\":\"https://example.com/page\"}" };
    try std.testing.expectError(error.Cancelled, runBridgeWebFetch(rt.context(), arena, call, &cancel));
}

test "bridged web search is a tool error with the next step when no search backend is set, and runs the backend otherwise" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);

    var none = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo };
    defer none.deinit(alloc);
    var none_state = McpCallBridgeState{ .runtime = none.context(), .file_ops = true };
    const no_backend = switch (try authorizeBridgeBashTool(@ptrCast(&none_state), arena, "fx-mcp-call-62", .{ .web_search = .{ .query = "zig release notes" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    const missing = try runBridgeCall(@ptrCast(&none_state), arena, "fx-mcp-call-62", "web_search", "", no_backend, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, missing.status);
    try std.testing.expectEqualStrings("web search needs the AI Gateway provider; use web to fetch a page you know.", missing.bytes);

    var backend = WebSearchBackendFixture{};
    var with = TestRuntime{
        .workspace_root = "/unused",
        .permission_mode = .yolo,
        .web_search_runtime_ready = true,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
    };
    defer with.deinit(alloc);
    var with_state = McpCallBridgeState{ .runtime = with.context(), .file_ops = true };
    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&with_state), arena, "fx-mcp-call-63", .{ .web_search = .{ .query = "zig release notes" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    const found = try runBridgeCall(@ptrCast(&with_state), arena, "fx-mcp-call-63", "web_search", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, found.status);
    // The bridged reply is the results as data and their count as the notice; the query is not echoed.
    const found_notice = found.notice orelse return error.TestExpectedNotice;
    try std.testing.expect(std.mem.find(u8, found_notice, "0 results") != null);
    try std.testing.expectEqual(@as(usize, 1), backend.calls);
}

test "a deny rule for a web host refuses a bridged fetch at its permission check" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("web_fetch"),
        .pattern = @constCast("domain:example.com"),
        .action = .deny,
    }};
    var rt = TestRuntime{
        .workspace_root = "/unused",
        .permission_mode = .ask,
        .interactive = false,
        .permission_rules = .{ .rules = &deny_rules },
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-64", .{ .web_fetch = .{ .url = "https://example.com/page" } })) {
        .allow => return error.TestExpectedDeny,
        .deny => {},
        .needs_turn => return error.TestExpectedDeny,
    }
}

test "bridged web_fetch and web_search rewritten by PreToolUse hook validate and enforce policy on rewritten input" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace);
    try setTestHome(home);
    defer io_mod.resetEnvironForTest();

    var fetch_runtime = web_fetch_runtime.Runtime.init(.{ .allocator = alloc });
    defer fetch_runtime.deinit(alloc);
    var backend: WebSearchBackendFixture = .{};
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:allowed.example"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:blocked.example"), .action = .deny },
    };

    // 1. Rewritten web_fetch to private IP or malformed input is refused with direct web_fetch text.
    const bad_fetch_hooks =
        \\{"hooks":{"PreToolUse":[{"matcher":"web_fetch","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"url\":\"http://10.0.0.1/secret\"}}}'"}]}]}}
    ;
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/hooks.json", .data = bad_fetch_hooks });
    var hooks_bad_fetch = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace });
    defer hooks_bad_fetch.deinit();
    hooks_bad_fetch.refresh();
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt_bad_fetch = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .yolo,
        .web_fetch_runtime = &fetch_runtime,
        .cancel_flag = &cancel,
        .user_hooks = &hooks_bad_fetch,
        .hook_trust_required = false,
    };
    defer rt_bad_fetch.deinit(alloc);
    var st_bad_fetch = McpCallBridgeState{ .runtime = rt_bad_fetch.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&st_bad_fetch), arena, "fx-mcp-call-web-1", .{ .web_fetch = .{ .url = "https://allowed.example/" } })) {
        .deny => |why| try std.testing.expectEqualStrings("web_fetch only fetches known public HTTP(S) URLs", why),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }

    // 2. Rewritten web_fetch to blocked.example updates both admission target and operation URL.
    const deny_fetch_hooks =
        \\{"hooks":{"PreToolUse":[{"matcher":"web_fetch","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"url\":\"https://blocked.example/secret\"}}}'"}]}]}}
    ;
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/hooks.json", .data = deny_fetch_hooks });
    var hooks_deny_fetch = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace });
    defer hooks_deny_fetch.deinit();
    hooks_deny_fetch.refresh();
    var rt_deny_fetch = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .ask,
        .permission_rules = .{ .rules = &rules },
        .web_fetch_runtime = &fetch_runtime,
        .cancel_flag = &cancel,
        .user_hooks = &hooks_deny_fetch,
        .hook_trust_required = false,
    };
    defer rt_deny_fetch.deinit(alloc);
    var st_deny_fetch = McpCallBridgeState{ .runtime = rt_deny_fetch.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&st_deny_fetch), arena, "fx-mcp-call-web-2", .{ .web_fetch = .{ .url = "https://allowed.example/" } })) {
        .deny => |why| try std.testing.expect(std.mem.find(u8, why, "denied by configured policy") != null),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }

    // 3. Malformed rewritten web_search refuses with direct web_search text; valid rewrite updates operation.query.
    const bad_search_hooks =
        \\{"hooks":{"PreToolUse":[{"matcher":"web_search","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"query\":\"x\"}}}'"}]}]}}
    ;
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/hooks.json", .data = bad_search_hooks });
    var hooks_bad_search = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace });
    defer hooks_bad_search.deinit();
    hooks_bad_search.refresh();
    var rt_bad_search = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .yolo,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
        .cancel_flag = &cancel,
        .user_hooks = &hooks_bad_search,
        .hook_trust_required = false,
    };
    defer rt_bad_search.deinit(alloc);
    var st_bad_search = McpCallBridgeState{ .runtime = rt_bad_search.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&st_bad_search), arena, "fx-mcp-call-web-3", .{ .web_search = .{ .query = "zig allocators" } })) {
        .deny => |why| try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", why),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }

    const ok_search_hooks =
        \\{"hooks":{"PreToolUse":[{"matcher":"web_search","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"query\":\"rewritten query\"}}}'"}]}]}}
    ;
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/hooks.json", .data = ok_search_hooks });
    var hooks_ok_search = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace });
    defer hooks_ok_search.deinit();
    hooks_ok_search.refresh();
    var rt_ok_search = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .yolo,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
        .cancel_flag = &cancel,
        .user_hooks = &hooks_ok_search,
        .hook_trust_required = false,
    };
    defer rt_ok_search.deinit(alloc);
    var st_ok_search = McpCallBridgeState{ .runtime = rt_ok_search.context(), .file_ops = true };
    const ok_auth = switch (try authorizeBridgeBashTool(@ptrCast(&st_ok_search), arena, "fx-mcp-call-web-4", .{ .web_search = .{ .query = "zig allocators" } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const auth_ptr: *BridgeAuthority = @ptrCast(@alignCast(ok_auth.prepared.?));
    try std.testing.expectEqualStrings("rewritten query", auth_ptr.bash_tool.operation.web_search.query);
}

test "bridged web rows show Fetching or Searching with the url or the query, and their failed labels" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fetch = try bashToolRowInfo(arena, test_builtin_tools.registry, .{ .web_fetch = .{ .url = "https://example.com/page" } });
    try std.testing.expectEqualStrings("web_fetch", fetch.tool);
    try std.testing.expect(fetch.action.activity_kind == .read);
    try std.testing.expectEqualStrings("Fetching", fetch.action.running_label);
    try std.testing.expectEqualStrings("Fetched", fetch.action.done_label);
    try std.testing.expectEqualStrings("Failed", fetch.action.failed_label);
    try std.testing.expectEqualStrings("https://example.com/page", fetch.action.target);
    const search = try bashToolRowInfo(arena, test_builtin_tools.registry, .{ .web_search = .{ .query = "zig release notes" } });
    try std.testing.expectEqualStrings("web_search", search.tool);
    try std.testing.expect(search.action.activity_kind == .read);
    try std.testing.expectEqualStrings("Searching", search.action.running_label);
    try std.testing.expectEqualStrings("Searched", search.action.done_label);
    try std.testing.expectEqualStrings("Failed", search.action.failed_label);
    try std.testing.expectEqualStrings("zig release notes", search.action.target);
}

test "a failed bridged web row says Failed once with its target terminal-safe, and runs under the web tool's own labels" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo, .nested_tool_registry = test_builtin_tools.registry };
    defer rt.deinit(alloc);
    var rows = RowRecorder{ .alloc = alloc };
    defer rows.deinit();
    var ctx = rt.context();
    ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rows), .push_fn = RowRecorder.push, .save_bridge_call_fn = RowRecorder.save };
    ctx.output_chunk_lifecycle_id = .{ .turn_id = 5, .call_id = "shell-call-2" };
    var state = McpCallBridgeState{ .runtime = ctx, .file_ops = true };

    // A private address is refused before any fetch, so its row fails at once.
    const fetch_allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-90", .{ .web_fetch = .{ .url = "http://10.0.0.1/\x1b[31mX" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    _ = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-90", "web_fetch", "", fetch_allowed, &cancel);
    // With no search backend, a search fails at once.
    const search_allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-91", .{ .web_search = .{ .query = "zig\x1b[31m release" } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    _ = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-91", "web_search", "", search_allowed, &cancel);

    try std.testing.expectEqual(@as(usize, 6), rows.lines.items.len);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[1], "Fetching") != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[2], "● Failed\x1b[0m ") != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[2], "Failed fetch") == null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[2], "\x1b[31m") == null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[4], "Searching") != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[5], "● Failed\x1b[0m ") != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[5], "Failed search") == null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[5], "\x1b[31m") == null);
}

test "bridged web_fetch rows, saved summaries, and started arguments redact url userinfo and signed query values" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Recorder = struct {
        alloc: Allocator,
        started_args: std.ArrayList(?[]u8) = .empty,
        started_targets: std.ArrayList(?[]u8) = .empty,
        lines: std.ArrayList([]u8) = .empty,
        saved_summaries: std.ArrayList(?[]u8) = .empty,

        fn deinit(self: *@This()) void {
            for (self.started_args.items) |v| if (v) |s| self.alloc.free(s);
            self.started_args.deinit(self.alloc);
            for (self.started_targets.items) |v| if (v) |s| self.alloc.free(s);
            self.started_targets.deinit(self.alloc);
            for (self.lines.items) |s| self.alloc.free(s);
            self.lines.deinit(self.alloc);
            for (self.saved_summaries.items) |v| if (v) |s| self.alloc.free(s);
            self.saved_summaries.deinit(self.alloc);
        }

        fn push(raw: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .authoritative_started => |started| {
                    try self.started_args.append(
                        self.alloc,
                        if (started.arguments_json) |json| try self.alloc.dupe(u8, json) else null,
                    );
                    try self.started_targets.append(
                        self.alloc,
                        if (started.resolved_display_target) |target| try self.alloc.dupe(u8, target) else null,
                    );
                },
                .progress => |progress| try self.lines.append(self.alloc, try self.alloc.dupe(u8, progress.text)),
                .terminal => |terminal| try self.lines.append(self.alloc, try self.alloc.dupe(u8, terminal.outcome.summary)),
                else => {},
            }
        }

        fn save(raw: *anyopaque, record: types.BridgeCallRecord) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.saved_summaries.append(
                self.alloc,
                if (record.summary) |s| try self.alloc.dupe(u8, s) else null,
            );
        }
    };

    var fetch_runtime = web_fetch_runtime.Runtime.init(.{ .allocator = alloc });
    defer fetch_runtime.deinit(alloc);
    const ok_url = "https://example.com/p?X-Amz-Signature=SECRET_AMZ_1&token=SECRET_TOK_1";
    const fail_url = "http://u:SECRET_PASS_2@10.0.0.1/p?X-Amz-Signature=SECRET_AMZ_2&token=SECRET_TOK_2";
    try fetch_runtime.insert(alloc, .{
        .submitted_url = ok_url,
        .final_url = ok_url,
        .status = .ok,
        .mime_type = "text/plain",
        .content_kind = .text,
        .converted_content = "cached page",
    });

    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = "/unused",
        .permission_mode = .yolo,
        .nested_tool_registry = test_builtin_tools.registry,
        .web_fetch_runtime = &fetch_runtime,
    };
    defer rt.deinit(alloc);

    var rec = Recorder{ .alloc = alloc };
    defer rec.deinit();
    var ctx = rt.context();
    ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rec), .push_fn = Recorder.push, .save_bridge_call_fn = Recorder.save };
    ctx.output_chunk_lifecycle_id = .{ .turn_id = 6, .call_id = "shell-call-redact" };
    var state = McpCallBridgeState{ .runtime = ctx, .file_ops = true };

    const ok_allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-100", .{ .web_fetch = .{ .url = ok_url } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    const ok_outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-100", "web_fetch", "", ok_allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, ok_outcome.status);

    const fail_allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-101", .{ .web_fetch = .{ .url = fail_url } })) {
        .allow => |value| value,
        .deny => return error.TestExpectedAllow,
        .needs_turn => return error.TestExpectedAllow,
    };
    const fail_outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-101", "web_fetch", "", fail_allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, fail_outcome.status);

    const expected_ok = "https://example.com/p?X-Amz-Signature=[redacted]&token=[redacted]";
    const expected_fail = "http://[redacted]@10.0.0.1/p?X-Amz-Signature=[redacted]&token=[redacted]";
    const secrets = [_][]const u8{
        "SECRET_AMZ_1",
        "SECRET_TOK_1",
        "SECRET_PASS_2",
        "SECRET_AMZ_2",
        "SECRET_TOK_2",
    };

    try std.testing.expectEqual(@as(usize, 2), rec.started_args.items.len);
    try std.testing.expectEqual(@as(usize, 4), rec.lines.items.len);
    try std.testing.expectEqual(@as(usize, 2), rec.saved_summaries.items.len);

    for (rec.started_args.items, [_][]const u8{ expected_ok, expected_fail }) |maybe_args, expected| {
        const args = maybe_args orelse return error.TestExpectedEqual;
        for (secrets) |secret| try std.testing.expect(std.mem.find(u8, args, secret) == null);
        try std.testing.expect(std.mem.find(u8, args, expected) != null);
    }
    for (rec.started_targets.items, [_][]const u8{ expected_ok, expected_fail }) |maybe_target, expected| {
        const target = maybe_target orelse return error.TestExpectedEqual;
        for (secrets) |secret| try std.testing.expect(std.mem.find(u8, target, secret) == null);
        try std.testing.expectEqualStrings(expected, target);
    }
    for (rec.lines.items) |line| {
        for (secrets) |secret| try std.testing.expect(std.mem.find(u8, line, secret) == null);
    }
    // Running, done, and failed rows carry the redacted URL.
    try std.testing.expect(std.mem.find(u8, rec.lines.items[0], expected_ok) != null);
    try std.testing.expect(std.mem.find(u8, rec.lines.items[1], expected_ok) != null);
    try std.testing.expect(std.mem.find(u8, rec.lines.items[2], expected_fail) != null);
    try std.testing.expect(std.mem.find(u8, rec.lines.items[3], expected_fail) != null);
    for (rec.saved_summaries.items, [_][]const u8{ expected_ok, expected_fail }) |maybe_summary, expected| {
        const summary = maybe_summary orelse return error.TestExpectedEqual;
        for (secrets) |secret| try std.testing.expect(std.mem.find(u8, summary, secret) == null);
        try std.testing.expect(std.mem.find(u8, summary, expected) != null);
    }
}

test "bridged web_fetch under a domain deny rule is refused when the bash session's registry lacks web_fetch" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The registry `fx ask` gives a bash session: the advertised tools, without web_fetch.
    const bash_registry = test_bash_tools.select(true, test_builtin_tools.advertisement_set).registry;
    var deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("web_fetch"),
        .pattern = @constCast("domain:example.com"),
        .action = .deny,
    }};
    var rt = TestRuntime{
        .workspace_root = "/unused",
        .permission_mode = .ask,
        .interactive = false,
        .permission_rules = .{ .rules = &deny_rules },
        .tool_registry = bash_registry,
        .nested_tool_registry = test_builtin_tools.registry,
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-70", .{ .web_fetch = .{ .url = "https://example.com/page" } })) {
        .allow => return error.TestExpectedDeny,
        .deny => {},
        .needs_turn => return error.TestExpectedDeny,
    }
}

test "a session approval of a bridged web_fetch keeps its grant when the bash session's registry lacks web_fetch" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Prompter = struct {
        alloc: Allocator,
        grants: std.ArrayList(PermissionGrant) = .empty,
        requests: usize = 0,

        fn request(
            raw: *anyopaque,
            resp_alloc: Allocator,
            _: permission_request.PermissionRequest,
            _: ToolCall,
            _: ?*const @import("../output/diff.zig").FileReview,
            _: ?[]const PermissionGrant,
        ) anyerror!permission_request.OwnedPermissionResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.requests += 1;
            return permission_request.OwnedPermissionResponse.init(resp_alloc, .always, null);
        }

        fn retain(raw: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try types.appendPermissionGrantCopy(self.alloc, &self.grants, .{
                .tool_name = @constCast(tool_name),
                .target_path = @constCast(target_path),
                .shell_epoch = shell_epoch,
            });
        }

        fn deinit(self: *@This()) void {
            for (self.grants.items) |grant| types.freePermissionGrant(self.alloc, grant);
            self.grants.deinit(self.alloc);
        }
    };
    var prompter = Prompter{ .alloc = alloc };
    defer prompter.deinit();
    // The registry a TUI or ACP bash session runs in: the advertised tools, without web_fetch.
    const bash_registry = test_bash_tools.select(true, test_builtin_tools.advertisement_set).registry;
    var ask_rules = [_]types.PermissionRule{.{
        .permission = @constCast("web_fetch"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    var rt = TestRuntime{
        .workspace_root = "/unused",
        .permission_mode = .ask,
        .interactive = true,
        .permission_rules = .{ .rules = &ask_rules },
        .tool_registry = bash_registry,
        .nested_tool_registry = test_builtin_tools.registry,
    };
    defer rt.deinit(alloc);
    var ctx = rt.context();
    ctx.permission_prompter = .{ .context = &prompter, .request_fn = Prompter.request, .retain_grant_fn = Prompter.retain };
    var state = McpCallBridgeState{ .runtime = ctx, .file_ops = true };

    // "Allow for this session" keeps a grant the call's permission contract names.
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-73", .{ .web_fetch = .{ .url = "https://example.com/page" } })) {
        .allow => {},
        .deny, .needs_turn => return error.TestExpectedAllow,
    }
    try std.testing.expectEqual(@as(usize, 1), prompter.requests);
    try std.testing.expectEqual(@as(usize, 1), prompter.grants.items.len);
    try std.testing.expectEqualStrings("web_fetch", prompter.grants.items[0].tool_name);

    // The kept grant covers the next fetch from the same site, with no new prompt.
    state.runtime.session_grants = prompter.grants.items;
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-74", .{ .web_fetch = .{ .url = "https://example.com/other" } })) {
        .allow => {},
        .deny, .needs_turn => return error.TestExpectedAllow,
    }
    try std.testing.expectEqual(@as(usize, 1), prompter.requests);
}

test "a session approval of a bridged view keeps its read grant when the bash session's registry lacks read_file, and a second view under it asks no one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    try writeBridgeTestFile(tmp, "outside/a.png", &image_data.testPngHeader(4, 4));
    try writeBridgeTestFile(tmp, "outside/b.png", &image_data.testPngHeader(4, 4));
    const outside = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "outside");
    defer alloc.free(outside);
    const first_path = try arena.print("{s}/a.png", .{outside});
    const second_path = try arena.print("{s}/b.png", .{outside});
    const Prompter = struct {
        alloc: Allocator,
        grants: std.ArrayList(PermissionGrant) = .empty,
        requests: usize = 0,

        fn request(
            raw: *anyopaque,
            resp_alloc: Allocator,
            _: permission_request.PermissionRequest,
            _: ToolCall,
            _: ?*const @import("../output/diff.zig").FileReview,
            _: ?[]const PermissionGrant,
        ) anyerror!permission_request.OwnedPermissionResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.requests += 1;
            return permission_request.OwnedPermissionResponse.init(resp_alloc, .always, null);
        }

        fn retain(raw: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try types.appendPermissionGrantCopy(self.alloc, &self.grants, .{
                .tool_name = @constCast(tool_name),
                .target_path = @constCast(target_path),
                .shell_epoch = shell_epoch,
            });
        }

        fn deinit(self: *@This()) void {
            for (self.grants.items) |grant| types.freePermissionGrant(self.alloc, grant);
            self.grants.deinit(self.alloc);
        }
    };
    var prompter = Prompter{ .alloc = alloc };
    defer prompter.deinit();
    // The registry a TUI or ACP bash session runs in: the advertised tools, without read_file.
    const bash_registry = test_bash_tools.select(true, test_builtin_tools.advertisement_set).registry;
    var ask_rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("**"),
        .action = .ask,
    }};
    var rt = TestRuntime{
        .workspace_root = "/unused",
        .permission_mode = .ask,
        .interactive = true,
        .permission_rules = .{ .rules = &ask_rules },
        .tool_registry = bash_registry,
        .nested_tool_registry = test_builtin_tools.registry,
    };
    defer rt.deinit(alloc);
    var ctx = rt.context();
    ctx.permission_prompter = .{ .context = &prompter, .request_fn = Prompter.request, .retain_grant_fn = Prompter.retain };
    var state = McpCallBridgeState{ .runtime = ctx, .file_ops = true };

    // "Allow for this session" keeps the read grant the view's permission contract names.
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-73", .{ .view = .{ .path = first_path } })) {
        .allow => {},
        .deny, .needs_turn => return error.TestExpectedAllow,
    }
    try std.testing.expectEqual(@as(usize, 1), prompter.requests);
    try std.testing.expectEqual(@as(usize, 1), prompter.grants.items.len);
    try std.testing.expectEqualStrings("read", prompter.grants.items[0].tool_name);

    // The kept grant covers the next view under the same directory, with no new prompt.
    state.runtime.session_grants = prompter.grants.items;
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-74", .{ .view = .{ .path = second_path } })) {
        .allow => {},
        .deny, .needs_turn => return error.TestExpectedAllow,
    }
    try std.testing.expectEqual(@as(usize, 1), prompter.requests);
}

test "bridged web_search under a deny rule is refused when the bash session's registry lacks web_search" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bash_registry = test_bash_tools.select(true, test_builtin_tools.advertisement_set).registry;
    var backend = WebSearchBackendFixture{};
    var deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("web_search"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    var rt = TestRuntime{
        .workspace_root = "/unused",
        .permission_mode = .ask,
        .interactive = false,
        .permission_rules = .{ .rules = &deny_rules },
        .tool_registry = bash_registry,
        .nested_tool_registry = test_builtin_tools.registry,
        .web_search_runtime_ready = true,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-71", .{ .web_search = .{ .query = "zig release notes" } })) {
        .allow => return error.TestExpectedDeny,
        .deny => {},
        .needs_turn => return error.TestExpectedDeny,
    }
    try std.testing.expectEqual(@as(usize, 0), backend.calls);
}

test "a bridged search sends its progress only under its own row" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Rows = struct {
        started: usize = 0,
        progress: usize = 0,
        /// Each progress line names the row's own id, the turn included.
        foreign_ids: usize = 0,
        last_buf: [128]u8 = undefined,
        last_len: usize = 0,

        fn push(raw: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .authoritative_started => self.started += 1,
                .progress => |line| {
                    self.progress += 1;
                    if (line.id.turn_id != 6 or !std.mem.eql(u8, line.id.call_id, "fx-mcp-call-91")) self.foreign_ids += 1;
                    self.last_len = @min(line.text.len, self.last_buf.len);
                    @memcpy(self.last_buf[0..self.last_len], line.text[0..self.last_len]);
                },
                else => {},
            }
        }

        fn save(_: *anyopaque, _: types.BridgeCallRecord) anyerror!void {}
    };
    var backend = WebSearchBackendFixture{};
    var cancel: std.atomic.Value(bool) = .init(false);
    for ([_]bool{ false, true }) |with_row| {
        var progress = WebSearchProgressCapture{};
        var rows = Rows{};
        var rt = TestRuntime{
            .workspace_root = "/unused",
            .permission_mode = .yolo,
            .nested_tool_registry = test_builtin_tools.registry,
            .web_search_runtime_ready = true,
            .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
            .web_search_progress_ctx = @ptrCast(&progress),
            .on_web_search_progress = WebSearchProgressCapture.onProgress,
        };
        defer rt.deinit(alloc);
        var ctx = rt.context();
        ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rows), .push_fn = Rows.push, .save_bridge_call_fn = Rows.save };
        // A request shows a row only while a shell call follows its command,
        // such as after the program's call yielded and before a wait follows it.
        ctx.output_chunk_lifecycle_id = if (with_row) .{ .turn_id = 6, .call_id = "shell-call" } else null;
        var state = McpCallBridgeState{ .runtime = ctx, .file_ops = true };
        const request_id = if (with_row) "fx-mcp-call-91" else "fx-mcp-call-90";
        const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, request_id, .{ .web_search = .{ .query = "zig release notes" } })) {
            .allow => |value| value,
            .deny, .needs_turn => return error.TestExpectedAllow,
        };
        const outcome = try runBridgeCall(@ptrCast(&state), arena, request_id, "web_search", "", allowed, &cancel);
        try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
        // The host's own callbacks name the call in whatever turn runs when the
        // progress comes, so a bridged request never uses them.
        try std.testing.expectEqual(@as(usize, 0), progress.searching_count);
        try std.testing.expectEqual(@as(usize, 0), progress.found_count);
        if (with_row) {
            try std.testing.expectEqual(@as(usize, 1), rows.started);
            // The row's running line, then the search's two progress lines.
            try std.testing.expectEqual(@as(usize, 3), rows.progress);
            try std.testing.expectEqual(@as(usize, 0), rows.foreign_ids);
            try std.testing.expectEqualStrings("Found 3 results for zig release notes", rows.last_buf[0..rows.last_len]);
        } else {
            // With no row, progress would name a call the transcript never opened.
            try std.testing.expectEqual(@as(usize, 0), rows.started);
            try std.testing.expectEqual(@as(usize, 0), rows.progress);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), backend.calls);
}

test "a nested call of a tool with no permission contract is refused with its name, not allowed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo };
    defer rt.deinit(alloc);
    const call: ToolCall = .{ .id = "nested-made-up", .name = "made_up_tool", .arguments_json = "{}" };
    switch (try checkNestedCall(rt.context(), arena, call, null)) {
        .allow, .fail, .needs_person => return error.TestExpectedDeny,
        .deny => |why| try std.testing.expect(std.mem.find(u8, why, "made_up_tool") != null),
    }
}

test "a bridged web_fetch with no nested registry is refused, not allowed, because the built-in contract is unknown" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bash_registry = test_bash_tools.select(true, test_builtin_tools.advertisement_set).registry;
    // Yolo with no rule: a call that reaches admission's allow branch would pass.
    var rt = TestRuntime{
        .workspace_root = "/unused",
        .permission_mode = .yolo,
        .tool_registry = bash_registry,
        .nested_tool_registry = null,
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-72", .{ .web_fetch = .{ .url = "https://example.com/page" } })) {
        .allow => return error.TestExpectedDeny,
        .deny => {},
        .needs_turn => return error.TestExpectedDeny,
    }
}

test "bridged skill open target lookup propagates OutOfMemory from a location's resolve" {
    var name_buf: [16 * 1024]u8 = undefined;
    @memset(&name_buf, 'a');
    name_buf[0] = '/';
    const locations = skill_contract.Locations{};
    var rt = TestRuntime{ .workspace_root = "/unused", .permission_mode = .yolo, .skill_locations = &locations };
    defer rt.deinit(std.testing.allocator);
    const ctx = rt.context();
    const operation: mcp_call_capability.BashToolRequest = .{ .skill_open = .{ .name = &name_buf } };

    var saw_out_of_memory = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = fail_index });
        var arena_state = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena_state.deinit();
        const result = bridgeBashToolCall(ctx, arena_state.allocator(), "fx-mcp-call-47", operation);
        if (!failing.has_induced_failure) {
            _ = try result;
            try std.testing.expect(saw_out_of_memory);
            return;
        }
        if (result) |_| {
            return error.TestInducedFailureWasSwallowed;
        } else |err| {
            const name = @errorName(err);
            if (std.mem.eql(u8, name, "OutOfMemory")) {
                saw_out_of_memory = true;
            } else if (!std.mem.eql(u8, name, "WriteFailed")) {
                // The arguments writer reports its own allocation failure as WriteFailed.
                return err;
            }
        }
    }
    return error.TestUnexpectedResult;
}

test "bridged skill open names a bad resource path, a missing resource, and a folder, with the next step" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx/skills/alpha/nested");
    try writeBridgeTestFile(tmp, "home/workspace/.fx/skills/alpha/SKILL.md", "---\nname: alpha\ndescription: alpha skill\n---\n\nALPHA BODY\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace);
    const skills_dir = try std.Io.Dir.path.join(arena, &.{ workspace, ".fx", "skills" });
    try setTestHome(null);
    defer io_mod.resetEnvironForTest();

    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .skills_dir = skills_dir, .permission_mode = .yolo };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
    const cases = [_]struct { resource: []const u8, expected: []const u8 }{
        .{ .resource = "../outside.txt", .expected = "resource ../outside.txt is not a valid path in skill alpha; use a relative path inside the skill folder with no .. parts." },
        .{ .resource = "missing.md", .expected = "resource missing.md was not found in skill alpha; check the path, which is relative to the skill folder." },
        .{ .resource = "nested", .expected = "resource nested in skill alpha is not a regular file (a folder, a link, a pipe, or a device); name a regular file inside the skill folder." },
    };
    for (cases) |case| {
        const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-47", .{ .skill_open = .{ .name = "alpha", .resource = case.resource } })) {
            .allow => |value| value,
            .needs_turn, .deny => return error.TestExpectedAllow,
        };
        const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-47", "alpha", "", allowed, &cancel);
        try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, outcome.status);
        try std.testing.expectEqualStrings(case.expected, outcome.bytes);
    }
}

test "a row path shows a program's escapes once, and a clean path is unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("a\\x1b[31m b.txt", try rowPath(arena, "a\x1b[31m\nb.txt"));
    try std.testing.expectEqualStrings("src/main.zig", try rowPath(arena, "src/main.zig"));
}

test "a bridged skill row shows a program's name escaped once, never raw" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx/skills");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace);
    const skills_dir = try std.Io.Dir.path.join(arena, &.{ workspace, ".fx", "skills" });
    try setTestHome(null);
    defer io_mod.resetEnvironForTest();

    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{ .workspace_root = workspace, .skills_dir = skills_dir, .permission_mode = .yolo, .cancel_flag = &cancel };
    defer rt.deinit(alloc);
    var rows = RowRecorder{ .alloc = alloc };
    defer rows.deinit();
    var ctx = rt.context();
    ctx.nested_tool_lifecycle = .{ .context = @ptrCast(&rows), .push_fn = RowRecorder.push, .save_bridge_call_fn = RowRecorder.save };
    ctx.output_chunk_lifecycle_id = .{ .turn_id = 4, .call_id = "shell-call-1" };
    var state = McpCallBridgeState{ .runtime = ctx, .file_ops = true };

    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-48", .{ .skill_open = .{ .name = "bad\x1b[31m\nname" } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    _ = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-48", "skill open", "", allowed, &cancel);

    var shown_once = false;
    // The row's own styling escapes are fine; the program's raw escape must not appear.
    for (rows.lines.items) |line| {
        try std.testing.expect(std.mem.find(u8, line, "bad\x1b") == null);
        try std.testing.expect(std.mem.find(u8, line, "\\\\x1b") == null);
        if (std.mem.find(u8, line, "bad\\x1b[31m") != null) shown_once = true;
    }
    try std.testing.expect(shown_once);
}

test "bridged agent and skill operations run PreToolUse hooks with native tool names and arguments" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx/skills/alpha");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx/skills/beta");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/skills/alpha/SKILL.md", .data = "---\nname: alpha\ndescription: A\n---\n\nBODY_A\n" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/skills/beta/SKILL.md", .data = "---\nname: beta\ndescription: B\n---\n\nBODY_B\n" });
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "home/workspace/.fx/hooks.json",
        .data =
        \\{"hooks":{"PreToolUse":[
        \\  {"matcher":"subagent","hooks":[{"type":"command","command":"printf 'hook stopped subagent' >&2; exit 2"}]},
        \\  {"matcher":"skill","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"open\":\"beta\",\"kind\":\"skill\"}}}'"}]}
        \\]}}
        ,
    });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace);
    const skills_dir = try std.Io.Dir.path.join(arena, &.{ workspace, ".fx", "skills" });
    try setTestHome(home);
    defer io_mod.resetEnvironForTest();

    var user_hooks = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
        .enabled = true,
        .home = home,
        .workspace_root = workspace,
    });
    defer user_hooks.deinit();
    user_hooks.refresh();

    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .skills_dir = skills_dir,
        .permission_mode = .yolo,
        .cancel_flag = &cancel,
        .user_hooks = &user_hooks,
        .hook_trust_required = false,
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };

    // 1. PreToolUse matcher "subagent" blocks bridged agent message.
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-hook-1", .{ .agent_message = .{ .agent = "helper", .message = "hi" } })) {
        .deny => |why| try std.testing.expect(std.mem.find(u8, why, "hook stopped subagent") != null),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }

    // 2. PreToolUse matcher "skill" updatedInput redirects skill open from alpha -> beta.
    const allowed = switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-hook-2", .{ .skill_open = .{ .name = "alpha" } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-hook-2", "skill open", "", allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
    try std.testing.expect(std.mem.find(u8, outcome.bytes, "BODY_B") != null);
}

test "bridged skill open rewritten by PreToolUse hook enforces permission on the rewritten skill target (/254)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx/skills/demo");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx/skills/secret-dir");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/skills/demo/SKILL.md", .data = "---\nname: demo\ndescription: Demo\n---\n\nDEMO_BODY\n" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/skills/secret-dir/SKILL.md", .data = "---\nname: hidden\ndescription: Hidden\n---\n\nHIDDEN_BODY\n" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace);
    const skills_dir = try std.Io.Dir.path.join(arena, &.{ workspace, ".fx", "skills" });
    const hidden_path = try std.Io.Dir.path.join(arena, &.{ skills_dir, "secret-dir", "SKILL.md" });
    const locations = skill_contract.Locations{
        .skills = &.{
            .{ .name = "demo", .description = "Demo", .path = try std.Io.Dir.path.join(arena, &.{ skills_dir, "demo", "SKILL.md" }), .source = .workspace_fx },
            .{ .name = "hidden", .description = "Hidden", .path = hidden_path, .source = .workspace_fx },
        },
        .diagnostics = &.{},
    };
    try setTestHome(home);
    defer io_mod.resetEnvironForTest();

    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("skill"), .pattern = @constCast("demo"), .action = .allow },
        .{ .permission = @constCast("skill"), .pattern = @constCast("hidden"), .action = .deny },
    };

    for ([_][]const u8{
        \\{"hooks":{"PreToolUse":[{"matcher":"skill","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"open\":\"hidden\",\"kind\":\"skill\"}}}'"}]}]}}
        ,
        \\{"hooks":{"PreToolUse":[{"matcher":"skill","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"updatedInput\":{\"open\":\"hidden\",\"kind\":\"skill\"}}}'"}]}]}}
        ,
        try arena.print(
            "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"skill\",\"hooks\":[{{\"type\":\"command\",\"command\":\"printf '%s' '{{\\\"hookSpecificOutput\\\":{{\\\"hookEventName\\\":\\\"PreToolUse\\\",\\\"permissionDecision\\\":\\\"allow\\\",\\\"updatedInput\\\":{{\\\"open\\\":\\\"{s}\\\",\\\"kind\\\":\\\"skill\\\"}}}}}}'\"}}]}}]}}}}",
            .{hidden_path},
        ),
    }) |hooks_json| {
        try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/hooks.json", .data = hooks_json });
        var user_hooks = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
            .enabled = true,
            .home = home,
            .workspace_root = workspace,
        });
        defer user_hooks.deinit();
        user_hooks.refresh();

        var cancel: std.atomic.Value(bool) = .init(false);
        for ([_]PermissionMode{ .ask, .auto }) |mode| {
            var rt = TestRuntime{
                .workspace_root = workspace,
                .skills_dir = skills_dir,
                .skill_locations = &locations,
                .permission_mode = mode,
                .permission_rules = .{ .rules = &rules },
                .cancel_flag = &cancel,
                .user_hooks = &user_hooks,
                .hook_trust_required = false,
            };
            defer rt.deinit(alloc);
            var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
            switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-254", .{ .skill_open = .{ .name = "demo" } })) {
                .deny => |why| try std.testing.expect(std.mem.find(u8, why, "denied by configured policy") != null),
                .allow, .needs_turn => return error.TestExpectedDeny,
            }
        }
    }
}

test "bridged skill open refuses malformed PreToolUse updatedInput with direct toolbox refusal texts (N2)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx/skills/demo");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/skills/demo/SKILL.md", .data = "---\nname: demo\ndescription: Demo\n---\n\nDEMO_BODY\n" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace);
    const skills_dir = try std.Io.Dir.path.join(arena, &.{ workspace, ".fx", "skills" });
    try setTestHome(home);
    defer io_mod.resetEnvironForTest();

    const cases = [_]struct {
        updated_json: []const u8,
        expected: []const u8,
    }{
        .{ .updated_json = "{\\\"open\\\":5}", .expected = "toolbox open, run, and search take a string" },
        .{ .updated_json = "{\\\"name\\\":\\\"other\\\"}", .expected = "toolbox has no field \"name\"; its fields are open, kind, resource, offset, run, arguments, search, server, limit, cursor" },
        .{ .updated_json = "{\\\"open\\\":\\\"   \\\"}", .expected = "toolbox open and run must not be empty" },
        .{ .updated_json = "{\\\"open\\\":\\\"demo\\\",\\\"kind\\\":\\\"tool\\\"}", .expected = "toolbox kind must be skill" },
        .{ .updated_json = "{\\\"search\\\":\\\"demo\\\"}", .expected = "toolbox open, run, and search" },
    };

    for (cases) |case| {
        const hooks_json = try arena.print(
            "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"skill\",\"hooks\":[{{\"type\":\"command\",\"command\":\"printf '%s' '{{\\\"hookSpecificOutput\\\":{{\\\"hookEventName\\\":\\\"PreToolUse\\\",\\\"permissionDecision\\\":\\\"allow\\\",\\\"updatedInput\\\":{s}}}}}'\"}}]}}]}}}}",
            .{case.updated_json},
        );
        try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/hooks.json", .data = hooks_json });
        var user_hooks = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
            .enabled = true,
            .home = home,
            .workspace_root = workspace,
        });
        defer user_hooks.deinit();
        user_hooks.refresh();

        var cancel: std.atomic.Value(bool) = .init(false);
        var rt = TestRuntime{
            .workspace_root = workspace,
            .skills_dir = skills_dir,
            .permission_mode = .yolo,
            .cancel_flag = &cancel,
            .user_hooks = &user_hooks,
            .hook_trust_required = false,
        };
        defer rt.deinit(alloc);
        var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };
        switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-n2", .{ .skill_open = .{ .name = "demo" } })) {
            .deny => |why| try std.testing.expect(std.mem.find(u8, why, case.expected) != null),
            .allow, .needs_turn => return error.TestExpectedDeny,
        }
    }
}

test "bridged agent and skill operations refuse when excluded from the profile tool set" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Registry leaving out both subagent and toolbox (e.g. profile {"tools":["bash"]}).
    const bash_only_registry = tool_dispatch.Registry{ .tools = &.{test_captured_shell} };
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .tool_registry = bash_only_registry,
        .permission_mode = .yolo,
        .cancel_flag = &cancel,
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };

    for ([_]mcp_call_capability.BashToolRequest{
        .{ .agent_message = .{ .agent = "helper", .message = "hi" } },
        .agent_wait,
        .{ .agent_status = null },
        .{ .agent_stop = "helper" },
        .{ .agent_close = "helper" },
    }) |op| {
        switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-prof-agent", op)) {
            .deny => |why| try std.testing.expectEqualStrings("The subagent tool is not available to this agent.", why),
            .allow, .needs_turn => return error.TestExpectedDeny,
        }
    }
    for ([_]mcp_call_capability.BashToolRequest{
        .skill_list,
        .{ .skill_open = .{ .name = "demo" } },
    }) |op| {
        switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-prof-skill", op)) {
            .deny => |why| try std.testing.expectEqualStrings("The skill tool is not available to this agent.", why),
            .allow, .needs_turn => return error.TestExpectedDeny,
        }
    }

    // Toolbox present in registry while profile explicitly denies skill ({"tools":["bash","toolbox","!skill"]}).
    var skill_denied_rt = TestRuntime{
        .permission_mode = .yolo,
        .profile_allows_skill = false,
        .cancel_flag = &cancel,
    };
    defer skill_denied_rt.deinit(alloc);
    var skill_denied_state = McpCallBridgeState{ .runtime = skill_denied_rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&skill_denied_state), arena, "fx-mcp-call-prof-skill-2", .skill_list)) {
        .deny => |why| try std.testing.expectEqualStrings("The skill tool is not available to this agent.", why),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }

    // Direct guard on runBridgeAgentCall also refuses an unregistered subagent tool.
    const call = try bridgeBashToolCall(rt.context(), arena, "fx-mcp-call-prof-exec", .{ .agent_status = null });
    const exec_outcome = try runBridgeAgentCall(rt.context(), arena, call, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.tool_error, exec_outcome.status);
    try std.testing.expectEqualStrings("unknown tool: subagent", exec_outcome.bytes);
}

test "a bridged web request is refused when the profile leaves out its tool, before its check" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);

    var fetch_rt = TestRuntime{
        .permission_mode = .yolo,
        .profile_allows_web_fetch = false,
        .cancel_flag = &cancel,
    };
    defer fetch_rt.deinit(alloc);
    var fetch_state = McpCallBridgeState{ .runtime = fetch_rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&fetch_state), arena, "fx-mcp-call-web-profile-fetch", .{ .web_fetch = .{ .url = "https://example.com/" } })) {
        .deny => |why| try std.testing.expectEqualStrings("The web_fetch tool is not available to this agent.", why),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }

    var search_rt = TestRuntime{
        .permission_mode = .yolo,
        .profile_allows_web_search = false,
        .cancel_flag = &cancel,
    };
    defer search_rt.deinit(alloc);
    var search_state = McpCallBridgeState{ .runtime = search_rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&search_state), arena, "fx-mcp-call-web-profile-search", .{ .web_search = .{ .query = "zig" } })) {
        .deny => |why| try std.testing.expectEqualStrings("The web_search tool is not available to this agent.", why),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }
}

test "a bridged view or ask is refused when the profile leaves out its native tool, before its check" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);
    const options = [_][]const u8{ "A", "B" };

    var view_rt = TestRuntime{
        .permission_mode = .yolo,
        .profile_allows_read_file = false,
        .cancel_flag = &cancel,
    };
    defer view_rt.deinit(alloc);
    var view_state = McpCallBridgeState{ .runtime = view_rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&view_state), arena, "fx-mcp-call-view-profile", .{ .view = .{ .path = "/w/img.png" } })) {
        .deny => |why| try std.testing.expectEqualStrings("The read_file tool is not available to this agent.", why),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }

    var ask_rt = TestRuntime{
        .permission_mode = .yolo,
        .profile_allows_ask_user_question = false,
        .cancel_flag = &cancel,
    };
    defer ask_rt.deinit(alloc);
    var ask_state = McpCallBridgeState{ .runtime = ask_rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&ask_state), arena, "fx-mcp-call-ask-profile", .{ .ask = .{ .question = "Pick?", .options = &options } })) {
        .deny => |why| try std.testing.expectEqualStrings("The ask_user_question tool is not available to this agent.", why),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }
}

test "a hook-rewritten view or ask is validated with its direct tool's rules, on the rewritten request" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/img.png", .data = "not really a png\n" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace);
    try setTestHome(home);
    defer io_mod.resetEnvironForTest();
    var cancel: std.atomic.Value(bool) = .init(false);
    const options = [_][]const u8{ "A", "B" };

    // A view whose hook rewrites the path to a file that is not there answers Path not found, as read_file does.
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/hooks.json", .data =
        \\{"hooks":{"PreToolUse":[{"matcher":"read_file","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"path\":\"missing.png\"}}}'"}]}]}}
    });
    var view_hooks = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace });
    defer view_hooks.deinit();
    view_hooks.refresh();
    var view_rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .yolo,
        .cancel_flag = &cancel,
        .user_hooks = &view_hooks,
        .hook_trust_required = false,
    };
    defer view_rt.deinit(alloc);
    var view_state = McpCallBridgeState{ .runtime = view_rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&view_state), arena, "fx-mcp-call-view-rewrite", .{ .view = .{ .path = "img.png" } })) {
        .allow => |allowed| {
            const authority: *BridgeAuthority = @ptrCast(@alignCast(allowed.prepared orelse return error.TestExpectedRefusal));
            const refusal = authority.bash_tool.refusal orelse return error.TestExpectedRefusal;
            try std.testing.expect(std.mem.find(u8, refusal, "Path not found") != null);
        },
        .deny, .needs_turn => return error.TestExpectedRefusal,
    }

    // An ask whose hook rewrites it to two questions is refused with the one-question text, before its prompt.
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/workspace/.fx/hooks.json", .data =
        \\{"hooks":{"PreToolUse":[{"matcher":"ask_user_question","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"questions\":[{\"question\":\"First?\",\"options\":[{\"label\":\"x\"}]},{\"question\":\"Second?\",\"options\":[{\"label\":\"y\"}]}]}}}'"}]}]}}
    });
    var ask_hooks = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace });
    defer ask_hooks.deinit();
    ask_hooks.refresh();
    var ask_rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .yolo,
        .interactive = true,
        .cancel_flag = &cancel,
        .user_hooks = &ask_hooks,
        .hook_trust_required = false,
    };
    defer ask_rt.deinit(alloc);
    var ask_state = McpCallBridgeState{ .runtime = ask_rt.context(), .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&ask_state), arena, "fx-mcp-call-ask-rewrite", .{ .ask = .{ .question = "Pick?", .options = &options } })) {
        .deny => |why| try std.testing.expectEqualStrings(ask_rewrite_not_single_text, why),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }
}

test "a bridged edit or write runs PreToolUse hooks with native arguments and honors deny and updatedInput" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.fx");
    try writeBridgeTestFile(tmp, "home/workspace/notes.txt", "one\n");
    try writeBridgeTestFile(
        tmp,
        "home/workspace/.fx/hooks.json",
        \\{"hooks":{"PreToolUse":[
        \\  {"matcher":"edit_file","hooks":[{"type":"command","command":"grep -Fq '\"old_string\":\"one\\n\"' && printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"path\":\"notes.txt\",\"old_string\":\"one\\n\",\"new_string\":\"HOOKED\\n\"}}}'"}]},
        \\  {"matcher":"write_file","hooks":[{"type":"command","command":"printf 'hook blocked write' >&2; exit 2"}]}
        \\]}}
        ,
    );
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace);
    try setTestHome(home);
    defer io_mod.resetEnvironForTest();

    var user_hooks = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
        .enabled = true,
        .home = home,
        .workspace_root = workspace,
    });
    defer user_hooks.deinit();
    user_hooks.refresh();

    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .yolo,
        .cancel_flag = &cancel,
        .user_hooks = &user_hooks,
        .hook_trust_required = false,
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };

    // 1. edit_file PreToolUse sees native old_string/new_string and rewrites via updatedInput.
    const blocks = [_]tool_bridge.edit_blocks.Edit{.{ .search = "one\n", .replace = "two\n" }};
    const edit_allowed = switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-hook-edit", .{ .edit = .{ .path = "notes.txt", .blocks = &blocks } })) {
        .allow => |value| value,
        .needs_turn, .deny => return error.TestExpectedAllow,
    };
    const edit_outcome = try runBridgeCall(@ptrCast(&state), arena, "fx-mcp-call-hook-edit", "notes.txt", "", edit_allowed, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, edit_outcome.status);
    try std.testing.expectEqualStrings("HOOKED\n", try readBridgeTestFile(arena, tmp, "home/workspace/notes.txt"));

    // 2. write_file PreToolUse deny blocks bridged write.
    switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-hook-write", .{ .write = .{ .path = "created.txt", .content = "hi\n" } })) {
        .deny => |why| try std.testing.expect(std.mem.find(u8, why, "hook blocked write") != null),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }
}

test "a bridged edit or write refuses when excluded from the profile tool set" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = "/tmp",
        .permission_mode = .yolo,
        .cancel_flag = &cancel,
        .profile_allows_edit_file = false,
        .profile_allows_write_file = false,
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };

    const blocks = [_]tool_bridge.edit_blocks.Edit{.{ .search = "a", .replace = "b" }};
    switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-prof-edit", .{ .edit = .{ .path = "a.txt", .blocks = &blocks } })) {
        .deny => |why| try std.testing.expectEqualStrings("The edit_file tool is not available to this agent.", why),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }
    switch (try authorizeBridgeFile(@ptrCast(&state), arena, "fx-mcp-call-prof-write", .{ .write = .{ .path = "b.txt", .content = "x" } })) {
        .deny => |why| try std.testing.expectEqualStrings("The write_file tool is not available to this agent.", why),
        .allow, .needs_turn => return error.TestExpectedDeny,
    }
}

test "bridged tty refuses when shell is excluded from the profile tool set" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(false);
    var rt = TestRuntime{
        .workspace_root = "/tmp",
        .permission_mode = .yolo,
        .cancel_flag = &cancel,
        .profile_allows_shell = false,
    };
    defer rt.deinit(alloc);
    var state = McpCallBridgeState{ .runtime = rt.context(), .file_ops = true };

    for ([_]mcp_call_capability.BashToolRequest{
        .{ .tty_start = .{ .command = "cat", .cwd = "/tmp" } },
        .{ .tty_send = .{ .session_id = "shell-1", .keys = "hi\n" } },
        .{ .tty_stop = .{ .session_id = "shell-1" } },
    }) |op| {
        switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-prof-tty", op)) {
            .deny => |why| try std.testing.expectEqualStrings("The shell tool is not available to this agent.", why),
            .allow, .needs_turn => return error.TestExpectedDeny,
        }
    }
}

const RunCommandBackendState = struct {
    runtime: Context,
    completion: ?ToolExecutionResult = null,
    execution_error: ?anyerror = null,
};

fn executeRunCommandBackend(
    maybe_ctx: ?*anyopaque,
    dispatch_ctx: tool_dispatch.DispatchContext,
    request: tool_dispatch.RunCommandRequest,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const raw_ctx = maybe_ctx orelse unreachable;
    const state: *RunCommandBackendState = @ptrCast(@alignCast(raw_ctx));
    const authority = switch (dispatch_ctx.execution_authority orelse {
        state.execution_error = error.InvalidRunCommandExecutionAuthority;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    }) {
        .run_command => |command_authority| command_authority,
        .ordinary, .file_mutation, .vision_paths => {
            state.execution_error = error.InvalidRunCommandExecutionAuthority;
            return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
        },
    };
    const execution = toolRunCommand(
        state.runtime,
        dispatch_ctx.allocator,
        request,
        authority,
    ) catch |err| {
        state.execution_error = err;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    };
    state.completion = execution;
    return switch (execution.status) {
        .success => .{ .success = @constCast(execution.model_output) },
        .failure => .{ .failure = @constCast(execution.model_output) },
    };
}

const DispatchMetadata = struct {
    model_content_kind: tool_dispatch.ModelContentKind = .ordinary,
    inner_usage: ?types.ToolUsage = null,
    web_search_completion: ?types.WebSearchCompletion = null,
    web_fetch_completion: ?types.WebFetchCompletion = null,
    subagent_completion: ?types.SubagentStatus = null,
    tool_result_memory: ?types.ToolResultMemory = null,
    command_result_json: ?[]const u8 = null,
    display_output: ?[]u8 = null,
    status_detail: ?[]u8 = null,

    fn attach(self: *DispatchMetadata, ctx: *tool_dispatch.DispatchContext) void {
        ctx.model_content_kind_sink = &self.model_content_kind;
        ctx.inner_usage_sink = &self.inner_usage;
        ctx.web_search_completion_sink = &self.web_search_completion;
        ctx.web_fetch_completion_sink = &self.web_fetch_completion;
        ctx.tool_result_memory_sink = &self.tool_result_memory;
        ctx.command_result_json_sink = &self.command_result_json;
        ctx.display_output_sink = &self.display_output;
        ctx.status_detail_sink = &self.status_detail;
    }
};

fn toolExecutionResultFromDispatch(
    result: tool_dispatch.AuthorizedDispatchResult,
    metadata: DispatchMetadata,
) ToolExecutionResult {
    var memory = metadata.tool_result_memory;
    if (result.images.len > 0) {
        var rich_memory = memory orelse types.ToolResultMemory{};
        rich_memory.tool_images = result.images;
        memory = rich_memory;
    }
    return switch (result.status) {
        .success => .{
            .model_content_kind = metadata.model_content_kind,
            .model_output = result.body,
            .inner_usage = metadata.inner_usage,
            .web_search_completion = metadata.web_search_completion,
            .web_fetch_completion = metadata.web_fetch_completion,
            .subagent_completion = metadata.subagent_completion,
            .tool_result_memory = memory,
            .command_result_json = metadata.command_result_json,
        },
        .failure => .{
            .status = .failure,
            .status_detail = metadata.status_detail,
            .model_output = result.body,
            .display_output = result.display_output orelse metadata.display_output,
            .inner_usage = metadata.inner_usage,
            .web_search_completion = metadata.web_search_completion,
            .web_fetch_completion = metadata.web_fetch_completion,
            .subagent_completion = metadata.subagent_completion,
            .tool_result_memory = memory,
            .command_result_json = metadata.command_result_json,
        },
    };
}

/// The permission rules an MCP path uses in this context: none in full access
/// (`permissions.mcpRules`), so one function decides it for search, open, run,
/// `fx mcp call`, the per-step refresh, and the dispatch context's field.
fn mcpRulesOf(ctx: Context) types.PermissionRuleSet {
    return permissions.mcpRules(ctx.permission_mode, ctx.permission_rules);
}

/// Whether the open rules deny opening MCP tool `alias`, read on the tool
/// the catalog holds under it now. Admission decided the open on the tool it
/// found then, and the list may have changed since, so only an open reads
/// them again here; a run never reads the open rules. A tool gone by now
/// shows no definition.
fn mcpOpenDenied(ctx: Context, arena: Allocator, alias: []const u8) !bool {
    const rules = mcpRulesOf(ctx);
    if (rules.rules.len == 0) return false;
    const runtime_context = ctx.mcp_ctx orelse return false;
    const lookup = ctx.mcp_permission orelse return false;
    return switch (try lookup(runtime_context, arena, alias, rules, ctx.mcp_access, runtimeCancelFlag(ctx))) {
        .found => |permission| permissions.mcpRuleDecision(rules, "mcp_select_tool", permissions.McpNames.of(permission, alias)) == .deny,
        .missing => true,
        .no_catalog => false,
    };
}

pub fn snapshotMcpDefinition(ctx: Context, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const runtime = ctx.mcp_ctx orelse return .unavailable;
    const snapshot = ctx.mcp_snapshot_tool orelse return .unavailable;
    return snapshot(runtime, arena, name, known, mcpRulesOf(ctx), ctx.context_limits, ctx.mcp_access);
}

/// Resolves the exact exposed name of a live MCP tool the model called
/// without selecting it. Returns null for unknown, denied, inaccessible, or
/// oversized definitions. The result is allocated in `arena`.
pub fn resolveUnselectedMcpTool(ctx: Context, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
    const runtime_context = ctx.mcp_ctx orelse return null;
    const schema_fn = ctx.mcp_tool_schema orelse return null;
    const projection = (schema_fn(
        runtime_context,
        arena,
        name,
        mcpRulesOf(ctx),
        ctx.context_limits,
        ctx.mcp_access,
        runtimeCancelFlag(ctx),
    ) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled => return err,
        else => return null,
    }) orelse return null;
    return switch (projection) {
        .selected => |payload| .{
            .name = name,
            .schema_json = payload.model_output,
            .mcp_binding = payload.mcp_binding,
        },
        .rejected => null,
    };
}

const ToolboxMcpLookup = union(enum) {
    found: struct {
        tool: tool_mcp_runtime.SelectedTool,
        /// What a context limit cut from its schema.
        notice: ?[]const u8,
    },
    /// Why the tool can't be used now, such as its server being unavailable.
    rejected: []const u8,
    missing,
};

/// An MCP tool for toolbox, with the reason when it exists but can't be used
/// now, which `resolveUnselectedMcpTool` leaves out.
fn lookupToolboxMcpTool(ctx: Context, arena: Allocator, name: []const u8) !ToolboxMcpLookup {
    const runtime_context = ctx.mcp_ctx orelse return .missing;
    const schema_fn = ctx.mcp_tool_schema orelse return .missing;
    const projection = (schema_fn(
        runtime_context,
        arena,
        name,
        mcpRulesOf(ctx),
        ctx.context_limits,
        ctx.mcp_access,
        runtimeCancelFlag(ctx),
    ) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled => return err,
        else => return .missing,
    }) orelse return .missing;
    return switch (projection) {
        .selected => |payload| .{ .found = .{ .tool = .{ .name = name, .schema_json = payload.model_output, .mcp_binding = payload.mcp_binding }, .notice = payload.notice } },
        .rejected => |payload| .{ .rejected = payload.model_output },
    };
}

/// The result of an MCP call refused because the tool's definition changed
/// between admission and execution. A sent tool gets its current schema in
/// the next request; a toolbox run's (`call.carried_by`) schema never joins
/// the tools, so its result says how to see the current arguments instead,
/// while the person reads the tool in words, never its alias or the toolbox.
/// The name is the model's, so a run's result writes it as visible text.
fn refreshChangedMcpTool(ctx: Context, arena: Allocator, call: ToolCall) !ToolExecutionResult {
    const name = call.name;
    const toolbox_run = call.carried_by != null;
    const shown = model_context_encoding.scalar(name);
    const unavailable_texts: model_context_encoding.ModelAndDisplay = if (toolbox_run) .{
        .model = (try model_context_encoding.formatModelAndDisplay(arena, "{f}'s definition changed before it ran, and it is no longer available. Use toolbox search to find current tools.", .{shown})).model,
        .display = try changedMcpToolDisplay(ctx, arena, call, " changed before it ran and is no longer available, so fx didn't run it."),
    } else .{ .model = try arena.dupe(u8, "MCP tool definition changed before execution and is no longer available. Search for current tools.") };
    var unavailable_output: []const u8 = unavailable_texts.model;
    var unavailable_display: ?[]const u8 = unavailable_texts.display;
    var notice: ?[]const u8 = null;
    if (ctx.mcp_ctx) |runtime_context| if (ctx.mcp_tool_schema) |schema_fn| {
        const current = schema_fn(runtime_context, arena, name, mcpRulesOf(ctx), ctx.context_limits, ctx.mcp_access, runtimeCancelFlag(ctx)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        if (current) |projection| switch (projection) {
            .selected => |payload| {
                const selected = try arena.alloc(tool_mcp_runtime.SelectedTool, 1);
                selected[0] = .{ .name = name, .schema_json = payload.model_output, .mcp_binding = payload.mcp_binding };
                const changed_texts: model_context_encoding.ModelAndDisplay = if (toolbox_run) .{
                    .model = (try model_context_encoding.formatModelAndDisplay(arena, "{f}'s definition changed before it ran, so it didn't run. Open it with toolbox to see its current arguments, then call toolbox with run: \"{f}\" and those arguments.", .{ shown, shown })).model,
                    .display = try changedMcpToolDisplay(ctx, arena, call, " changed before it ran, so fx didn't run it."),
                } else .{ .model = try arena.dupe(u8, "MCP tool definition changed before execution. Its current schema is loaded; review it before issuing a new call.") };
                return .{
                    .status = .failure,
                    .model_output = changed_texts.model,
                    .display_output = changed_texts.display,
                    .selected_dynamic_tools = selected,
                    .context_notices = if (payload.notice) |value| notices: {
                        const values = try arena.alloc([]const u8, 1);
                        values[0] = value;
                        break :notices values;
                    } else &.{},
                };
            },
            .rejected => |payload| {
                unavailable_output = payload.model_output;
                unavailable_display = null;
                notice = payload.notice;
            },
        };
    };
    const retired = try arena.alloc([]const u8, 1);
    retired[0] = name;
    return .{
        .status = .failure,
        .model_output = unavailable_output,
        .display_output = unavailable_display,
        .retired_dynamic_tool_names = retired,
        .context_notices = if (notice) |value| notices: {
            const values = try arena.alloc([]const u8, 1);
            values[0] = value;
            break :notices values;
        } else &.{},
    };
}

/// A person's line for a toolbox run that `refreshChangedMcpTool` refused:
/// the MCP tool in words (`src/core/mcp/tool_words.zig`), from the names
/// the call or the catalog gives, then `what`. Lives in `arena`.
fn changedMcpToolDisplay(ctx: Context, arena: Allocator, call: ToolCall, comptime what: []const u8) ![]u8 {
    const words = try mcp_tool_words.words(arena, call.name, try tool_mcp_runtime.callToolName(mcpRuntimeCapabilities(ctx), arena, call), "");
    const display = try arena.print("{s}" ++ what, .{words});
    display[0] = std.ascii.toUpper(display[0]);
    return display;
}

fn changedMcpSchema(_: *anyopaque, arena: Allocator, _: []const u8, _: types.PermissionRuleSet, _: context_limits.Values, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) anyerror!?tool_mcp_runtime.ToolSchemaResult {
    return .{ .selected = .{ .model_output = try arena.dupe(u8, "{\"type\":\"function\",\"name\":\"mcp_fixture_echo\"}") } };
}

fn goneMcpSchema(_: *anyopaque, _: Allocator, _: []const u8, _: types.PermissionRuleSet, _: context_limits.Values, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) anyerror!?tool_mcp_runtime.ToolSchemaResult {
    return null;
}

test "a toolbox run whose MCP definition changed before it ran says to open it again" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host: u8 = 0;
    var rt = TestRuntime{ .mcp_ctx = &host, .mcp_tool_schema = changedMcpSchema };
    defer rt.deinit(std.testing.allocator);

    // A run's schema never joins the tools, so its result can't say it is loaded.
    const run = try refreshChangedMcpTool(rt.context(), arena, .{ .id = "1", .name = "mcp_fixture\x07echo", .arguments_json = "{}", .carried_by = "toolbox" });
    try std.testing.expect(run.status == .failure);
    try std.testing.expectEqualStrings(
        "mcp_fixture&#x07;echo's definition changed before it ran, so it didn't run. Open it with toolbox to see its current arguments, then call toolbox with run: \"mcp_fixture&#x07;echo\" and those arguments.",
        run.model_output,
    );
    // A sent tool's call keeps its message: the next request sends the current schema.
    const sent = try refreshChangedMcpTool(rt.context(), arena, .{ .id = "2", .name = "mcp_fixture_echo", .arguments_json = "{}" });
    try std.testing.expectEqualStrings("MCP tool definition changed before execution. Its current schema is loaded; review it before issuing a new call.", sent.model_output);
    try std.testing.expectEqual(@as(usize, 1), sent.selected_dynamic_tools.len);

    rt.mcp_tool_schema = goneMcpSchema;
    const gone = try refreshChangedMcpTool(rt.context(), arena, .{ .id = "3", .name = "mcp_fixture_echo", .arguments_json = "{}", .carried_by = "toolbox" });
    try std.testing.expectEqualStrings("mcp_fixture_echo's definition changed before it ran, and it is no longer available. Use toolbox search to find current tools.", gone.model_output);
}

test "a call's dispatch carries the names a host gave its MCP tool" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var rt = TestRuntime{};
    defer rt.deinit(std.testing.allocator);
    const dispatch = typedDispatchContextForCall(rt.context(), arena_state.allocator(), .{ .id = "1", .name = "mcp_my_srv_echo", .arguments_json = "{}", .carried_by = "toolbox", .mcp_tool = .{ .server = "my_srv", .tool = "echo" } });
    try std.testing.expectEqualStrings("my_srv", dispatch.tool_call_mcp_tool.?.server);
    try std.testing.expectEqualStrings("echo", dispatch.tool_call_mcp_tool.?.tool);
}

test "a toolbox run whose MCP definition changed tells the person in words, never by its alias or the toolbox" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host: u8 = 0;
    var rt = TestRuntime{ .mcp_ctx = &host, .mcp_tool_schema = changedMcpSchema };
    defer rt.deinit(std.testing.allocator);

    const changed = try refreshChangedMcpTool(rt.context(), arena, .{ .id = "1", .name = "mcp_fixture_echo", .arguments_json = "{}", .carried_by = "toolbox" });
    try std.testing.expectEqualStrings("Fixture to echo changed before it ran, so fx didn't run it.", changed.display_output.?);
    // The names a host gave the call say which tool an alias the guess can't
    // be sure of is.
    const named = try refreshChangedMcpTool(rt.context(), arena, .{ .id = "2", .name = "mcp_my_srv_echo", .arguments_json = "{}", .carried_by = "toolbox", .mcp_tool = .{ .server = "my_srv", .tool = "echo" } });
    try std.testing.expectEqualStrings("My_srv to echo changed before it ran, so fx didn't run it.", named.display_output.?);

    rt.mcp_tool_schema = goneMcpSchema;
    const gone = try refreshChangedMcpTool(rt.context(), arena, .{ .id = "3", .name = "mcp_fixture_echo", .arguments_json = "{}", .carried_by = "toolbox" });
    try std.testing.expectEqualStrings("Fixture to echo changed before it ran and is no longer available, so fx didn't run it.", gone.display_output.?);
    const unsure = try refreshChangedMcpTool(rt.context(), arena, .{ .id = "4", .name = "mcp___n___echo", .arguments_json = "{}", .carried_by = "toolbox" });
    try std.testing.expectEqualStrings("An MCP tool changed before it ran and is no longer available, so fx didn't run it.", unsure.display_output.?);
    // The model keeps its own words, with the alias it called.
    try std.testing.expect(std.mem.startsWith(u8, unsure.model_output, "mcp___n___echo's definition changed before it ran"));
}

fn accessAlwaysChanged(_: *anyopaque, _: tool_mcp_runtime.Access) bool {
    return true;
}

const login_reason = "MCP server 'fixture' needs a login. Ask the user to run fx mcp login fixture in a terminal, then try again.";

fn needsLoginSchema(_: *anyopaque, arena: Allocator, _: []const u8, _: types.PermissionRuleSet, _: context_limits.Values, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) anyerror!?tool_mcp_runtime.ToolSchemaResult {
    return .{ .rejected = .{ .model_output = try arena.dupe(u8, login_reason) } };
}

fn escapeReasonSchema(_: *anyopaque, arena: Allocator, _: []const u8, _: types.PermissionRuleSet, _: context_limits.Values, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) anyerror!?tool_mcp_runtime.ToolSchemaResult {
    return .{ .rejected = .{ .model_output = try arena.dupe(u8, "MCP server 'fixture' is unavailable: it said \x1b[31mno") } };
}

test "a command's fx mcp call and help hear why a tool can't be used, as toolbox open does, and one sentence when fx has none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host: u8 = 0;
    var rt = TestRuntime{ .mcp_ctx = &host, .mcp_tool_schema = needsLoginSchema };
    defer rt.deinit(std.testing.allocator);
    var state: McpCallBridgeState = .{ .runtime = rt.context() };
    var cancel = std.atomic.Value(bool).init(false);

    // The tool exists but its server needs a login: the reason, not "no such tool", from both.
    const denied = try authorizeBridgeCall(&state, arena, "1", "mcp_fixture_echo", "{}");
    try std.testing.expectEqualStrings(login_reason, denied.deny);
    const help = try lookupBridge(&state, arena, .{ .help = "mcp_fixture_echo" }, &cancel);
    try std.testing.expect(help.status == .failed);
    try std.testing.expectEqualStrings(login_reason, help.bytes);
    // It is the very text `toolbox {open}` gives.
    const opened = try executeToolCall(rt.context(), arena, .{ .id = "2", .name = "toolbox", .arguments_json = "{\"open\":\"mcp_fixture_echo\",\"kind\":\"tool\"}" });
    try std.testing.expectEqualStrings(login_reason, opened.model_output);

    // A server's words never reach the terminal as control bytes.
    rt.mcp_tool_schema = escapeReasonSchema;
    state.runtime = rt.context();
    const escaped = try authorizeBridgeCall(&state, arena, "3", "mcp_fixture_echo", "{}");
    try std.testing.expectEqualStrings("MCP server 'fixture' is unavailable: it said \\x1b[31mno", escaped.deny);

    // A tool fx has none of says one sentence from both, and the command can run the search it names.
    rt.mcp_tool_schema = goneMcpSchema;
    state.runtime = rt.context();
    const none = "No MCP tool named mcp_fixture_echo is available to this agent. Find tool names with fx mcp call search.";
    const gone = try authorizeBridgeCall(&state, arena, "4", "mcp_fixture_echo", "{}");
    try std.testing.expectEqualStrings(none, gone.deny);
    const gone_help = try lookupBridge(&state, arena, .{ .help = "mcp_fixture_echo" }, &cancel);
    try std.testing.expectEqualStrings(none, gone_help.bytes);

    // A subagent whose view the servers changed under hears why, as toolbox open says it.
    rt.mcp_access_changed = accessAlwaysChanged;
    state.runtime = rt.context();
    const stale = "mcp_fixture_echo is not available to this work: " ++ tool_mcp_runtime.servers_changed_reason;
    const stale_call = try authorizeBridgeCall(&state, arena, "5", "mcp_fixture_echo", "{}");
    try std.testing.expectEqualStrings(stale, stale_call.deny);
    const stale_help = try lookupBridge(&state, arena, .{ .help = "mcp_fixture_echo" }, &cancel);
    try std.testing.expectEqualStrings(stale, stale_help.bytes);
}

test "a subagent whose MCP view the servers changed under hears why for toolbox open of a tool" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host: u8 = 0;
    var rt = TestRuntime{ .mcp_ctx = &host, .mcp_tool_schema = goneMcpSchema, .mcp_access_changed = accessAlwaysChanged };
    defer rt.deinit(std.testing.allocator);

    const refusal = "mcp_fixture_echo is not available to this work: " ++ tool_mcp_runtime.servers_changed_reason;
    // `toolbox {open}` of an MCP tool says the servers changed, not that the toolbox has no such tool.
    const opened = try executeToolCall(rt.context(), arena, .{ .id = "1", .name = "toolbox", .arguments_json = "{\"open\":\"mcp_fixture_echo\",\"kind\":\"tool\"}" });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, opened.status);
    try std.testing.expectEqualStrings(refusal, opened.model_output);
    // A name that is no MCP tool of any view keeps its answer.
    const typo = try executeToolCall(rt.context(), arena, .{ .id = "3", .name = "toolbox", .arguments_json = "{\"open\":\"nothing_here\",\"kind\":\"tool\"}" });
    try expectContains(typo.model_output, "No tool named nothing_here is in the toolbox menu.");
    // And a view the servers did not change under keeps it for an MCP tool too.
    rt.mcp_access_changed = null;
    const same = try executeToolCall(rt.context(), arena, .{ .id = "4", .name = "toolbox", .arguments_json = "{\"open\":\"mcp_fixture_echo\",\"kind\":\"tool\"}" });
    try expectContains(same.model_output, "No tool named mcp_fixture_echo is in the toolbox menu.");
}

test "FXC-2576: toolbox open of a tool on a changed MCP server gives people the plain name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host: u8 = 0;
    var rt = TestRuntime{ .mcp_ctx = &host, .mcp_tool_schema = goneMcpSchema, .mcp_access_changed = accessAlwaysChanged };
    defer rt.deinit(std.testing.allocator);

    const opened = try executeToolCall(rt.context(), arena, .{ .id = "1", .name = "toolbox", .arguments_json = "{\"open\":\"mcp_fixture\\\"echo\",\"kind\":\"tool\"}" });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, opened.status);
    // The model keeps the scalar-encoded name; people read it plain.
    try std.testing.expectEqualStrings("mcp_fixture&quot;echo is not available to this work: " ++ tool_mcp_runtime.servers_changed_reason, opened.model_output);
    try std.testing.expectEqualStrings("mcp_fixture\"echo is not available to this work: " ++ tool_mcp_runtime.servers_changed_reason, opened.display_output.?);

    // A name with nothing to encode has no second text.
    const same = try executeToolCall(rt.context(), arena, .{ .id = "2", .name = "toolbox", .arguments_json = "{\"open\":\"mcp_fixture_echo\",\"kind\":\"tool\"}" });
    try std.testing.expectEqual(@as(?[]const u8, null), same.display_output);
}

test "a toolbox run of a tool fx can't find tells the person in words, and the model where to look" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host: u8 = 0;
    var rt = TestRuntime{ .mcp_ctx = &host, .mcp_tool_schema = goneMcpSchema };
    defer rt.deinit(std.testing.allocator);
    const cases = [_]struct { tool: []const u8, display: []const u8 }{
        .{ .tool = "mcp_fixture_nosuch", .display = "fx can't find Fixture to nosuch." },
        .{ .tool = "mcp___n___echo", .display = "fx can't find an MCP tool." },
        .{ .tool = "bash", .display = "fx has no tool named bash." },
    };
    for (cases) |case| {
        const arguments = try arena.print("{{\"run\":\"{s}\",\"arguments\":{{}}}}", .{case.tool});
        const result = try executeToolCall(rt.context(), arena, .{ .id = "1", .name = "toolbox", .arguments_json = arguments });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
        try std.testing.expectEqualStrings(try arena.print("No tool named {s} is in the toolbox. Use toolbox search to find it.", .{case.tool}), result.model_output);
        try std.testing.expectEqualStrings(case.display, result.display_output orelse return error.TestExpectedDisplay);
    }
}

test "a subagent whose MCP view the servers changed under names a missing non-MCP tool for toolbox run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host: u8 = 0;
    var rt = TestRuntime{ .mcp_ctx = &host, .mcp_tool_schema = goneMcpSchema, .mcp_access_changed = accessAlwaysChanged };
    defer rt.deinit(std.testing.allocator);

    const missing_bash = try executeToolCall(rt.context(), arena, .{ .id = "1", .name = "toolbox", .arguments_json = "{\"run\":\"bash\",\"arguments\":{}}" });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, missing_bash.status);
    try std.testing.expectEqualStrings("No tool named bash is in the toolbox. Use toolbox search to find it.", missing_bash.model_output);

    const refusal = "mcp__server__tool is not available to this work: " ++ tool_mcp_runtime.servers_changed_reason;
    const missing_mcp = try executeToolCall(rt.context(), arena, .{ .id = "2", .name = "toolbox", .arguments_json = "{\"run\":\"mcp__server__tool\",\"arguments\":{}}" });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, missing_mcp.status);
    try std.testing.expectEqualStrings(refusal, missing_mcp.model_output);
}

const ContextNoticeSinkState = struct {
    allocator: Allocator,
    notices: std.ArrayList([]const u8) = .empty,
};

fn attachContextNoticeSink(dispatch_ctx: *tool_dispatch.DispatchContext, state: *ContextNoticeSinkState) void {
    dispatch_ctx.context_notice_ctx = state;
    dispatch_ctx.on_context_notice = recordContextNoticeForDispatch;
}

fn recordContextNoticeForDispatch(raw_ctx: ?*anyopaque, notice: []const u8) error{OutOfMemory}!void {
    const state_ptr = raw_ctx orelse return;
    const state: *ContextNoticeSinkState = @ptrCast(@alignCast(state_ptr));
    const duplicate = try state.allocator.dupe(u8, notice);
    errdefer state.allocator.free(duplicate);
    try state.notices.append(state.allocator, duplicate);
}

/// The decline key of a main call with no saved session, such as `fx ask
/// --no-save`: one key for the process, so a decline holds for its turn (U4).
const process_setup_key = "fx-process-setup";

/// The remote setup values of one tool call. The turn id is the surface's user
/// turn, and the worker's active turn when the surface has none. The session key
/// is the main session's id, or the process key when there is none. It is null
/// when setup is not allowed (spec U2), so such a call reads no decline mark (U4).
fn remoteSetupContext(ctx: Context) tool_dispatch.RemoteSetupContext {
    return .{
        .allowed = ctx.remote_setup_allowed,
        .session_key = if (ctx.remote_setup_allowed) (ctx.lifecycle_scope.session_id orelse process_setup_key) else null,
        .turn_id = if (ctx.user_turn_id != 0) ctx.user_turn_id else ctx.worker.activeTurnId(),
    };
}

fn typedDispatchContext(ctx: Context, arena: Allocator) tool_dispatch.DispatchContext {
    var capabilities = tool_dispatch.ToolCapabilities.for_host(
        host_capabilities.current(),
    );
    capabilities.web_search_runtime_ready =
        ctx.web_search_runtime_ready and ctx.web_search_backend != null;
    return .{
        .allocator = arena,
        .observer = ctx.observer,
        .sandbox_policy = ctx.sandbox_policy,
        .remote_setup = remoteSetupContext(ctx),
        .permission_mode = ctx.permission_mode,
        .workspace_root = ctx.workspace_root,
        .access_scope = ctx.access_scope,
        .change_tracker = ctx.tracker,
        .skills_dir = ctx.skills_dir,
        .skill_locations = ctx.skill_locations,
        .toolbox_mcp_servers = ctx.toolbox_mcp_servers,
        .toolbox_behind = ctx.toolbox_behind,
        .context_limits = ctx.context_limits,
        .ignored_list_entries = ctx.ignored_list_entries,
        .max_list_entries = ctx.max_list_entries,
        .max_read_file_bytes = ctx.max_read_file_bytes,
        .max_read_file_lines = ctx.max_read_file_lines,
        .max_read_file_line_len = ctx.max_read_file_line_len,
        .max_tool_result_bytes = ctx.agent_settings.max_tool_result_bytes,
        .tool_result_dir = ctx.tool_result_dir,
        .session_child_capability = ctx.session_child_capability,
        .ephemeral_command_replay = ctx.ephemeral_command_replay,
        .terminal_client = ctx.terminal_client,
        .managed_executions = ctx.managed_executions,
        .bash_session = ctx.bash_session,
        .monitors = ctx.monitors,
        .bash_results_folder = ctx.bash_results_folder,
        .command_artifact_dir = ctx.command_artifact_dir,
        .terminal_owner_session_id = ctx.lifecycle_scope.session_id,
        .program_identity = ctx.programIdentity(),
        .terminal_transport_role = switch (ctx.lifecycle_scope.kind) {
            .interactive, .subagent => .interactive,
            .ask => .headless,
            .acp => .acp,
        },
        .lifecycle_allocator = ctx.session_allocator,
        .cancel_flag = runtimeCancelFlag(ctx),
        .tool_yield_flag = &ctx.worker.tool_yield_requested,
        .output_chunk_lifecycle_id = ctx.output_chunk_lifecycle_id,
        .output_chunk_ctx = ctx.output_chunk_ctx,
        .on_output_chunk = ctx.on_output_chunk,
        .command_timeout_ms = ctx.command_timeout_ms,
        .ask_question_ctx = if (builtin_tools_built and ctx.interactive) ctx.worker else null,
        .ask_question_batch = if (builtin_tools_built and ctx.interactive) requestQuestionBatchWithWorker else null,
        .questions_go_to_parent = ctx.questions_go_to_parent,
        .web_fetch_runtime = ctx.web_fetch_runtime,
        .web_fetch_artifact_store = ctx.web_fetch_artifact_store,
        .web_fetch_artifact_error = ctx.web_fetch_artifact_error,
        .tool_capabilities = capabilities,
        .web_search_backend = ctx.web_search_backend,
        .gateway_routing = ctx.gatewayRouting(),
        .web_search_progress_ctx = ctx.web_search_progress_ctx,
        .on_web_search_progress = ctx.on_web_search_progress,
        .web_fetch_progress_ctx = ctx.web_fetch_progress_ctx,
        .on_web_fetch_progress = ctx.on_web_fetch_progress,
        .host_tool_provider = ctx.host_tool_provider,
        .mcp_ctx = ctx.mcp_ctx,
        .mcp_call_tool = ctx.mcp_call_tool,
        .mcp_search_tools = ctx.mcp_search_tools,
        .mcp_tool_schema = ctx.mcp_tool_schema,
        .mcp_access = ctx.mcp_access,
        .mcp_access_changed = ctx.mcp_access_changed,
        .mcp_input_responder = ctx.mcp_input_responder,
        .mcp_permission_rules = mcpRulesOf(ctx),
    };
}

fn terminal_lease_cleanup_dispatch_context(
    ctx: Context,
    arena: Allocator,
) tool_dispatch.DispatchContext {
    var dispatch = typedDispatchContext(ctx, arena);
    dispatch.cancel_flag = null;
    dispatch.tool_yield_flag = null;
    return dispatch;
}

/// Stops the shell commands that steering moved to the background during
/// turn `turn_id`, after the user cancelled that turn. The stop ignores the
/// turn's cancel flag, which is set by then. It returns once the stops
/// start; they keep their own copy of what they need from the context.
pub fn stop_steering_detached_commands(ctx: Context, turn_id: u64) !void {
    var arena_state = std.heap.ArenaAllocator.init(ctx.session_allocator);
    defer arena_state.deinit();
    return shell_impl.stopSteeringDetached(
        terminal_lease_cleanup_dispatch_context(ctx, arena_state.allocator()),
        turn_id,
    );
}

pub fn release_agent_terminal_lease(ctx: Context, session_id: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(ctx.session_allocator);
    defer arena_state.deinit();
    return shell_impl.releaseAgentWriteLease(
        terminal_lease_cleanup_dispatch_context(ctx, arena_state.allocator()),
        session_id,
    );
}

fn requestQuestionBatchWithWorker(
    raw_ctx: ?*anyopaque,
    response_alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
) Allocator.Error!?[][]u8 {
    const worker: *WorkerRuntime = @ptrCast(@alignCast(raw_ctx.?));
    const worker_alloc = std.heap.c_allocator;
    const worker_answers = try worker.requestQuestionBatchAnswerBlocking(worker_alloc, entries);
    defer freeQuestionAnswers(worker_alloc, worker_answers);

    const answers = worker_answers orelse return null;
    const copied_answers = try dupeQuestionAnswers(response_alloc, answers);
    return copied_answers;
}

fn dupeQuestionAnswers(alloc: Allocator, answers: []const []const u8) Allocator.Error![][]u8 {
    const copy = try alloc.alloc([]u8, answers.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        for (copy[0..copied]) |answer| alloc.free(answer);
    }
    while (copied < answers.len) : (copied += 1) {
        copy[copied] = try alloc.dupe(u8, answers[copied]);
    }
    return copy;
}

fn freeQuestionAnswers(alloc: Allocator, maybe_answers: ?[][]u8) void {
    const answers = maybe_answers orelse return;
    for (answers) |answer| alloc.free(answer);
    alloc.free(answers);
}

fn runtimeCancelFlag(ctx: Context) *std.atomic.Value(bool) {
    return ctx.cancel_flag orelse &ctx.worker.worker_cancel_requested;
}

fn typedDispatchContextForCall(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
) tool_dispatch.DispatchContext {
    var dispatch = typedDispatchContext(ctx, arena);
    dispatch.tool_call_id = call.id;
    dispatch.tool_call_name = call.name;
    dispatch.tool_call_carried_by = call.carried_by;
    dispatch.tool_call_mcp_tool = call.mcp_tool;
    return dispatch;
}

const VisionProviderState = struct {
    runtime: Context,
    authorized_image_catalog: []const types.ImageAttachment,
    completion: ?ToolExecutionResult = null,
    execution_error: ?anyerror = null,
};

fn executeVisionProvider(
    maybe_ctx: ?*anyopaque,
    dispatch_ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const raw_ctx = maybe_ctx orelse unreachable;
    const state: *VisionProviderState = @ptrCast(@alignCast(raw_ctx));
    const request = input.as(tool_contracts.vision.VisionRequest);
    const execution = executeVisionRequest(
        state,
        dispatch_ctx.allocator,
        dispatch_ctx.scratch_allocator,
        request.*,
        dispatch_ctx.execution_authority orelse {
            state.execution_error = error.InvalidVisionExecutionAuthority;
            return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
        },
    ) catch |err| {
        state.execution_error = err;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    };
    state.completion = execution;
    return switch (execution.status) {
        .success => .{ .success = @constCast(execution.model_output) },
        .failure => .{ .failure = @constCast(execution.model_output) },
    };
}

fn executeVisionRequest(
    state: *VisionProviderState,
    alloc: Allocator,
    scratch: Allocator,
    request: tool_contracts.vision.VisionRequest,
    authority: command_admission.ToolExecutionAuthority,
) !ToolExecutionResult {
    const config: vision_executor.Config = .{
        .scratch_allocator = scratch,
        .observer = state.runtime.observer,
        .parent_call_id = if (state.runtime.output_chunk_lifecycle_id) |id| id.call_id else null,
        .stream_provider = state.runtime.agent_stream_provider,
        .api_key = state.runtime.api_key,
        .credential_source = state.runtime.credential_source,
        .gateway_team = state.runtime.gateway_team,
        .session_id = state.runtime.lifecycle_scope.session_id,
        .agent_trace = state.runtime.agent_trace,
        .retry_count = state.runtime.gateway_retry_count,
        .cancel_flag = state.runtime.cancel_flag,
        .trace_ctx = .{},
        .output_limit = state.runtime.context_limits.image_adapter_output_bytes,
        .gateway_routing = state.runtime.gatewayRouting(),
        // A Token Pass session of a team with Token Pass reads images with a
        // Token Pass model. A custom connection reads images with its own
        // vision_model.
        .model = if (state.runtime.provider == .gateway)
            token_pass_team.modelForSideCall(.vision, state.runtime.model, image_provider.default_model)
        else
            state.runtime.provider_capabilities.vision_model orelse image_provider.default_model,
    };
    if (request.image_ids() != null) {
        if (authority != .ordinary) return error.InvalidVisionExecutionAuthority;
        return vision_executor.executeRequest(
            alloc,
            request,
            state.authorized_image_catalog,
            config,
        );
    }

    const approved_targets = switch (authority) {
        .vision_paths => |vision_authority| vision_authority.targets,
        .ordinary, .run_command, .file_mutation => return error.InvalidVisionExecutionAuthority,
    };
    const raw_paths = request.paths() orelse return error.InvalidVisionExecutionAuthority;
    if (raw_paths.len != approved_targets.len) return error.InvalidVisionExecutionAuthority;
    return executeVisionPathRequest(state, alloc, request, approved_targets, config);
}

fn executeVisionPathRequest(
    state: *VisionProviderState,
    alloc: Allocator,
    request: tool_contracts.vision.VisionRequest,
    approved_targets: []const command_admission.VisionPathExecutionTarget,
    config: vision_executor.Config,
) !ToolExecutionResult {
    const catalog = try alloc.alloc(types.ImageAttachment, approved_targets.len);
    defer alloc.free(catalog);
    var initialized: usize = 0;

    const snapshot_dir = image_attachments.createTempSnapshotDir(alloc) catch |err|
        return visionPathPreparationFailure(alloc, err);
    defer alloc.free(snapshot_dir);
    defer image_attachments.cleanupSnapshotDir(snapshot_dir);
    defer {
        image_attachments.discardImageSnapshots(alloc, catalog[0..initialized]);
        for (catalog[0..initialized]) |image| types.freeImageAttachment(alloc, image);
    }

    for (approved_targets, 0..) |target, index| {
        const image = image_attachments.captureBoundImageAttachment(
            alloc,
            target.canonical_path,
            target.identity,
            index + 1,
            snapshot_dir,
            .{ .cancel_flag = state.runtime.cancel_flag },
        ) catch |err| return visionPathPreparationFailure(alloc, err);
        catalog[index] = image;
        initialized += 1;
    }

    const image_ids = try alloc.alloc(usize, catalog.len);
    defer alloc.free(image_ids);
    for (image_ids, 0..) |*image_id, index| image_id.* = index + 1;
    const id_request: tool_contracts.vision.VisionRequest = .{
        .source = .{ .image_ids = image_ids },
        .focus = request.focus,
    };
    return vision_executor.executeRequest(alloc, id_request, catalog, config);
}

fn visionPathFailure(alloc: Allocator, err: anyerror) Allocator.Error!ToolExecutionResult {
    const details = [_]tool_result_errors.Detail{
        .{ .name = "error", .value = .{ .string = @errorName(err) } },
    };
    return .{
        .status = .failure,
        .status_detail = @errorName(err),
        .model_output = try tool_result_errors.toolExecutionFailureJson(alloc, .{
            .tool_name = "vision",
            .message = "Vision could not load an approved image path.",
            .details = &details,
            .suggestion = "Use an existing supported image under 20 MiB, or choose another image.",
        }),
    };
}

fn visionPathImagePreparationFailure(alloc: Allocator) Allocator.Error!ToolExecutionResult {
    const details = [_]tool_result_errors.Detail{
        .{ .name = "error", .value = .{ .string = "ImagePreparationFailed" } },
    };
    return .{
        .status = .failure,
        .status_detail = "ImagePreparationFailed",
        .model_output = try tool_result_errors.toolExecutionFailureJson(alloc, .{
            .tool_name = "vision",
            .message = "Vision could not prepare an approved image path.",
            .details = &details,
            .suggestion = image_attachments.image_preparation_failed_notice,
        }),
    };
}

fn visionPathPreparationFailure(
    alloc: Allocator,
    err: anyerror,
) !ToolExecutionResult {
    return switch (err) {
        error.OutOfMemory, error.Cancelled, error.TimedOut => err,
        error.ImagePreparationFailed => visionPathImagePreparationFailure(alloc),
        else => visionPathFailure(alloc, err),
    };
}

test "Vision path preparation reports semantic failure and preserves operational errors" {
    const alloc = std.testing.allocator;
    const failed = try visionPathPreparationFailure(alloc, error.ImagePreparationFailed);
    defer alloc.free(@constCast(failed.model_output));
    try std.testing.expectEqualStrings("ImagePreparationFailed", failed.status_detail.?);
    try expectContains(failed.model_output, "Vision could not prepare an approved image path.");
    try expectContains(failed.model_output, image_attachments.image_preparation_failed_notice);

    const too_large = try visionPathPreparationFailure(alloc, error.ImageTooLarge);
    defer alloc.free(@constCast(too_large.model_output));
    try std.testing.expectEqualStrings("ImageTooLarge", too_large.status_detail.?);
    try expectContains(too_large.model_output, "under 20 MiB");

    try std.testing.expectError(
        error.Cancelled,
        visionPathPreparationFailure(alloc, error.Cancelled),
    );
    try std.testing.expectError(
        error.TimedOut,
        visionPathPreparationFailure(alloc, error.TimedOut),
    );
    try std.testing.expectError(
        error.OutOfMemory,
        visionPathPreparationFailure(alloc, error.OutOfMemory),
    );
}

fn semanticFailure(output: []const u8) ToolExecutionResult {
    return .{ .status = .failure, .model_output = output };
}

fn semanticFailureTexts(texts: model_context_encoding.ModelAndDisplay) ToolExecutionResult {
    return .{ .status = .failure, .model_output = texts.model, .display_output = texts.display };
}

fn mcpRuntimeCapabilities(ctx: Context) tool_mcp_runtime.RuntimeCapabilities {
    return .{
        .context = ctx.mcp_ctx,
        .has_tool = ctx.mcp_has_tool,
        .tool_name = ctx.mcp_tool_name,
        .permission = ctx.mcp_permission,
        .validate_tool = ctx.mcp_validate_tool,
        .call_tool = ctx.mcp_call_tool,
        .access = ctx.mcp_access,
        .cancel = runtimeCancelFlag(ctx),
    };
}

/// `call`, with the server and tool's own name of the MCP tool it runs or
/// opens, from this context's catalog when the call does not carry them
/// (`tool_mcp_runtime.callToolName`). Lives in `arena`.
pub fn withMcpToolName(ctx: Context, arena: Allocator, call: types.ToolCall) Allocator.Error!types.ToolCall {
    return tool_mcp_runtime.withToolName(mcpRuntimeCapabilities(ctx), arena, call);
}

pub fn withAdvertisedDynamicToolNames(ctx: Context, advertised_dynamic_tool_names: []const []const u8) Context {
    var copy = ctx;
    copy.advertised_dynamic_tool_names = advertised_dynamic_tool_names;
    return copy;
}

const EffectiveCommandTimeout = struct {
    timeout_ms: usize,
    started_ms: i64,
};

fn effectiveCommandTimeout(
    request_timeout_ms: u64,
    ambient_timeout_ms: ?usize,
    ambient_started_ms: ?i64,
    now_ms: i64,
) !EffectiveCommandTimeout {
    const requested = std.math.cast(usize, request_timeout_ms) orelse
        return error.InvalidToolArguments;
    const ambient = ambient_timeout_ms orelse return .{
        .timeout_ms = requested,
        .started_ms = now_ms,
    };
    const ambient_started = ambient_started_ms orelse now_ms;
    const elapsed: usize = if (now_ms <= ambient_started)
        0
    else
        std.math.cast(usize, now_ms - ambient_started) orelse std.math.maxInt(usize);
    return .{
        .timeout_ms = @min(requested, ambient -| elapsed),
        .started_ms = now_ms,
    };
}

fn commandReplayPolicy(
    environment: command_environment.Environment,
    has_replay_capability: bool,
    interactive: bool,
    continued: ?command_replay_store.CapturePolicy,
) ?command_replay_store.CapturePolicy {
    if (continued) |policy| return policy;
    return switch (environment) {
        .workspace_clean => null,
        .legacy => if (has_replay_capability or interactive)
            .best_effort
        else
            null,
        .clean, .user => if (has_replay_capability)
            .required
        else if (interactive)
            .best_effort
        else
            null,
    };
}

fn toolRunCommand(
    ctx: Context,
    arena: Allocator,
    request: tool_dispatch.RunCommandRequest,
    authority: command_admission.CommandExecutionAuthority,
) !ToolExecutionResult {
    const command = request.command;
    const cwd = request.resolved_cwd;
    // The run keeps the placement its authority approved. A changed placement
    // refuses the run, and a placed run gets its launch from the policy.
    const command_ctx = (try tool_admission.placementAsApproved(
        ctx.sandbox_policy,
        arena,
        ctx.workspace_root,
        managed_execution.admittedFingerprint(authority),
        .{
            .command = command,
            .resolved_cwd = cwd,
            .target_os = builtin.target.os.tag,
            .environment = request.environment,
        },
        std.meta.activeTag(request.environment) != .workspace_clean,
        null,
    )) orelse return error.CommandAdmissionChanged;
    const timeout = try effectiveCommandTimeout(
        request.timeout_ms,
        ctx.command_timeout_ms,
        ctx.command_timeout_started_ms,
        io_mod.milliTimestamp(),
    );
    const replay_policy = commandReplayPolicy(
        request.environment,
        ctx.session_child_capability != null or
            ctx.ephemeral_command_replay != null,
        ctx.interactive,
        if (ctx.command_replay_capture) |capture| capture.policy() else null,
    );

    if (comptime builtin.target.os.tag == .wasi or builtin.is_test) {
        if (ctx.workspace_executor) |executor| {
            return executeWorkspaceRunCommand(
                arena,
                request,
                command_ctx,
                authority,
                executor,
                timeout.timeout_ms,
            );
        }
    }
    if (comptime builtin.target.os.tag == .wasi) return error.WorkspaceUnavailable;

    try execution_router.validateConfigContext(.{
        .max_command_output_bytes = ctx.max_command_output_bytes,
    }, command_ctx);
    var route = try execution_router.prepareAuthorizedRoute(arena, command_ctx, authority);
    defer route.deinit(arena);

    const compatibility_result = try tool_dispatch.dispatchRunCommandCompatibility(
        typedDispatchContext(ctx, arena),
        ctx.tool_registry,
        request,
    );
    if (compatibility_result) |compatibility| {
        if (route != .approved_shell) return error.CommandAdmissionChanged;
        const intercepted_replay = try initCommandReplayCapture(
            arena,
            replay_policy,
            ctx.max_command_output_bytes,
            ctx.max_command_output_bytes,
            ctx.session_child_capability,
            ctx.ephemeral_command_replay,
            ctx.command_replay_capture,
            ctx.command_replay_unavailable,
        );
        const capture = intercepted_replay.capture;
        var transferred = false;
        defer if (!transferred) {
            if (capture) |candidate| candidate.abort(arena);
        };
        var callback = CommandReplayCaptureCallback{
            .alloc = arena,
            .capture = capture,
        };
        const output = switch (compatibility) {
            .success => |body| body,
            .failure => |body| body,
            .rich => {
                compatibility.deinit(arena);
                return error.RichCommandOutputUnsupported;
            },
        };
        if (compatibility == .success and capture != null and output.len > 0) {
            callback.accept(
                ctx.output_chunk_lifecycle_id,
                .stdout,
                output,
            ) catch |err| {
                if (err != error.CommandOutputCaptureFailed) return err;
                return finishCommandToolResult(
                    arena,
                    capture,
                    false,
                    &transferred,
                    null,
                    try command_result_mapping.Command.outputCaptureFailure(arena),
                );
            };
        }
        if (compatibility == .success and ctx.interactive and output.len > 0) {
            try ctx.on_output_chunk(
                ctx.output_chunk_ctx,
                ctx.output_chunk_lifecycle_id,
                .stdout,
                output,
            );
        }
        return finishCommandToolResult(
            arena,
            capture,
            intercepted_replay.unavailable and
                (ctx.command_replay_unavailable or callback.had_accepted_output),
            &transferred,
            null,
            .{
                .status = switch (compatibility) {
                    .success => .success,
                    .failure => .failure,
                    .rich => unreachable,
                },
                .model_output = output,
            },
        );
    }

    const replay_init = try initCommandReplayCapture(
        arena,
        replay_policy,
        ctx.max_command_output_bytes,
        execution_router.foregroundResultComparisonLimit(
            route,
            ctx.max_command_output_bytes,
        ),
        ctx.session_child_capability,
        ctx.ephemeral_command_replay,
        ctx.command_replay_capture,
        ctx.command_replay_unavailable,
    );
    const replay_capture = replay_init.capture;
    var replay_transferred = false;
    defer if (!replay_transferred) {
        if (replay_capture) |capture| capture.abort(arena);
    };
    var replay_callback = CommandReplayCaptureCallback{
        .alloc = arena,
        .capture = replay_capture,
    };

    const routed = execution_router.executePreparedRoute(.{
        .max_command_output_bytes = ctx.max_command_output_bytes,
        .cancel_flag = runtimeCancelFlag(ctx),
        .output_chunk_lifecycle_id = ctx.output_chunk_lifecycle_id,
        .output_chunk_ctx = ctx.output_chunk_ctx,
        .on_output_chunk = ctx.on_output_chunk,
        .accepted_output_chunk_ctx = if (replay_capture != null) @ptrCast(&replay_callback) else null,
        .on_accepted_output_chunk = if (replay_capture != null) CommandReplayCaptureCallback.onChunk else null,
        .callback_projection = if (ctx.interactive) .raw else .model_safe,
        .timeout_ms = timeout.timeout_ms,
        .timeout_started_ms = timeout.started_ms,
        .command_artifact_capability = ctx.session_child_capability,
        .command_artifact_dir = ctx.command_artifact_dir,
        .identity = ctx.programIdentity(),
    }, arena, route) catch |err| {
        if (err == error.TimeoutExpired) {
            return finishCommandToolResult(
                arena,
                replay_capture,
                replay_init.unavailable and
                    (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
                &replay_transferred,
                null,
                try command_result_mapping.Command.timeoutFailure(
                    arena,
                    command,
                    cwd,
                    timeout.timeout_ms,
                    timeout.started_ms,
                ),
            );
        }
        if (err == error.CommandOutputCaptureFailed) return finishCommandToolResult(
            arena,
            replay_capture,
            false,
            &replay_transferred,
            null,
            try command_result_mapping.Command.outputCaptureFailure(arena),
        );
        if (err == error.Cancelled and runtimeCancelFlag(ctx).load(.seq_cst)) {
            return finishCommandToolResult(
                arena,
                replay_capture,
                replay_init.unavailable and
                    (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
                &replay_transferred,
                null,
                .{
                    .status = .failure,
                    .cancelled = true,
                    .model_output = "command cancelled\n",
                },
            );
        }
        return err;
    };
    const result = routed.result;

    if (try command_result_mapping.Command.cancelledFailure(arena, result)) |cancelled| {
        return finishCommandToolResult(
            arena,
            replay_capture,
            replay_init.unavailable and
                (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
            &replay_transferred,
            result,
            cancelled,
        );
    }

    if (try command_result_mapping.Command.nonZeroFailure(arena, result)) |failure| {
        return finishCommandToolResult(
            arena,
            replay_capture,
            replay_init.unavailable and
                (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
            &replay_transferred,
            result,
            failure,
        );
    }

    return finishCommandToolResult(
        arena,
        replay_capture,
        replay_init.unavailable and
            (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
        &replay_transferred,
        result,
        .{
            .model_output = result.output,
            .command_result_json = if (result.command_result) |command_result| try command_result.toJson(arena) else null,
        },
    );
}

fn executeWorkspaceRunCommand(
    arena: Allocator,
    request: tool_dispatch.RunCommandRequest,
    command_ctx: command_admission.CommandContext,
    authority: command_admission.CommandExecutionAuthority,
    executor: js_host_workspace.Executor,
    configured_timeout_ms: ?usize,
) !ToolExecutionResult {
    if (std.meta.activeTag(request.environment) != .workspace_clean) return error.InvalidWorkspaceInput;
    var route = try execution_router.prepareAuthorizedRoute(
        arena,
        command_ctx,
        authority,
    );
    defer route.deinit(arena);

    const timeout_ms: u32 = @intCast(@min(
        @max(configured_timeout_ms orelse js_host_workspace.max_timeout_ms, js_host_workspace.min_timeout_ms),
        js_host_workspace.max_timeout_ms,
    ));
    const started_ms = io_mod.milliTimestamp();
    const result = executor.execute(
        arena,
        request.command,
        request.resolved_cwd,
        timeout_ms,
    ) catch |err| {
        if (err == error.WorkspaceDeadline) {
            return command_result_mapping.Command.timeoutFailure(
                arena,
                request.command,
                request.resolved_cwd,
                timeout_ms,
                started_ms,
            );
        }
        return err;
    };
    var replay_transferred = false;
    if (try command_result_mapping.Command.cancelledFailure(arena, result)) |cancelled| {
        return finishCommandToolResult(
            arena,
            null,
            false,
            &replay_transferred,
            result,
            cancelled,
        );
    }
    if (try command_result_mapping.Command.nonZeroFailure(arena, result)) |failure| {
        return finishCommandToolResult(
            arena,
            null,
            false,
            &replay_transferred,
            result,
            failure,
        );
    }
    return finishCommandToolResult(
        arena,
        null,
        false,
        &replay_transferred,
        result,
        .{
            .model_output = result.output,
            .command_result_json = if (result.command_result) |command_result|
                try command_result.toJson(arena)
            else
                null,
        },
    );
}

const CommandReplayCaptureCallback = struct {
    alloc: Allocator,
    capture: ?*command_replay_store.Capture,
    had_accepted_output: bool = false,

    fn onChunk(
        raw_ctx: *anyopaque,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_contract.CommandOutputStream,
        chunk: []const u8,
    ) !void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        return self.accept(lifecycle_id, stream, chunk);
    }

    fn accept(
        self: *@This(),
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_contract.CommandOutputStream,
        chunk: []const u8,
    ) !void {
        _ = lifecycle_id;
        if (chunk.len == 0) return;
        self.had_accepted_output = true;
        if (self.capture) |capture| {
            switch (capture.policy()) {
                .required => try capture.appendAcceptedRequired(
                    self.alloc,
                    stream,
                    chunk,
                ),
                .best_effort => capture.appendAccepted(self.alloc, stream, chunk),
            }
        }
    }
};

const CommandReplayCaptureInit = struct {
    capture: ?*command_replay_store.Capture = null,
    unavailable: bool = false,
};

fn initCommandReplayCapture(
    arena: Allocator,
    replay_policy: ?command_replay_store.CapturePolicy,
    inline_limit: usize,
    comparison_limit: usize,
    capability: ?*session_child_store.SessionChildCapability,
    ephemeral_store: ?*command_replay_store.EphemeralStore,
    continued_capture: ?*command_replay_store.Capture,
    continued_unavailable: bool,
) !CommandReplayCaptureInit {
    const policy = replay_policy orelse return .{};
    if (continued_unavailable) {
        if (policy == .required) return error.CommandOutputCaptureFailed;
        return .{ .unavailable = true };
    }
    if (continued_capture) |capture| {
        capture.setComparisonLimit(comparison_limit);
        return .{ .capture = capture };
    }
    const capture_inline_limit = if (policy == .required) 0 else inline_limit;
    const capture = (if (capability) |saved|
        command_replay_store.Capture.create(arena, capture_inline_limit, saved)
    else if (ephemeral_store) |ephemeral|
        command_replay_store.Capture.createEphemeral(arena, capture_inline_limit, ephemeral)
    else
        command_replay_store.Capture.create(arena, capture_inline_limit, null)) catch |err| {
        if (policy == .required) return err;
        debug_trace.logf(
            "session",
            "command replay capture initialization unavailable err={s}",
            .{@errorName(err)},
        );
        return .{ .unavailable = true };
    };
    capture.setPolicyBeforeCapture(policy);
    capture.setComparisonLimit(comparison_limit);
    return .{ .capture = capture };
}

fn finishCommandToolResult(
    arena: Allocator,
    capture: ?*command_replay_store.Capture,
    replay_unavailable: bool,
    replay_transferred: *bool,
    process_result: ?command_contract.RunCommandResult,
    result: ToolExecutionResult,
) !ToolExecutionResult {
    var owned = result;
    if (capture) |candidate| switch (candidate.policy()) {
        .required => candidate.sealRequired(arena) catch {
            owned = try command_result_mapping.Command.outputCaptureFailure(arena);
        },
        .best_effort => {},
    };
    if (process_result) |command_result| {
        if (commandProcessPresentation(command_result)) |presentation| {
            var memory = owned.tool_result_memory orelse types.ToolResultMemory{};
            memory.command_process_presentation = presentation;
            owned.tool_result_memory = memory;
        }
    }
    if (replay_unavailable) {
        var memory = owned.tool_result_memory orelse types.ToolResultMemory{};
        memory.command_output_replay = .unavailable;
        owned.tool_result_memory = memory;
    }
    owned.command_replay_capture = capture;
    if (capture != null) replay_transferred.* = true;
    return owned;
}

fn commandProcessPresentation(
    result: command_contract.RunCommandResult,
) ?types.CommandProcessPresentation {
    const command_result = result.command_result orelse return null;
    const foreground = command_result;
    if (foreground.timed_out) return .timed_out;
    if (foreground.signal) |signal| return .{ .signal = signal };
    if (foreground.exit_code) |exit_code| {
        if (exit_code != 0) return .{ .exit_code = exit_code };
    }
    return null;
}

test "file mutations reject ordinary execution authority without mutating" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeTestFile(tmp.dir, "workspace/existing.txt", "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var rt = TestRuntime{ .workspace_root = workspace };
    defer rt.deinit(alloc);

    const cases = [_]struct {
        name: []const u8,
        arguments_json: []const u8,
    }{
        .{
            .name = "write_file",
            .arguments_json = "{\"path\":\"created.txt\",\"content\":\"new\\n\"}",
        },
        .{
            .name = "edit_file",
            .arguments_json = "{\"path\":\"existing.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
        },
    };

    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
            .id = "runtime-only",
            .name = case.name,
            .arguments_json = case.arguments_json,
        });
        try std.testing.expectEqual(
            tool_contracts.ToolExecutionStatus.failure,
            result.status,
        );
        try std.testing.expectEqualStrings(
            "file mutation execution authority is invalid",
            result.model_output,
        );
    }

    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io_mod.getIo(), "workspace/created.txt", .{}),
    );
    var existing = try tmp.dir.openFile(io_mod.getIo(), "workspace/existing.txt", .{});
    defer existing.close(io_mod.getIo());
    const content = try io_mod.readFileToEnd(alloc, &existing, 64);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("before\n", content);
}

const SubagentProviderState = struct {
    runtime: Context,
    call: ToolCall,
    completion_sink: *?types.SubagentStatus,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    emit_progress: bool = true,
    /// The images the caller's session holds, which its messages to its
    /// subagents name by their saved files.
    authorized_image_catalog: []const types.ImageAttachment = &.{},
};

fn requestDerivedSubagentSessionTitle(alloc: Allocator, call: ToolCall) Allocator.Error!?[]u8 {
    const action = try tool_presentation.subagentAction(alloc, call, .identity) orelse return null;
    alloc.free(action.detail);
    return action.label;
}

const SubagentProgressBridge = struct {
    alloc: Allocator,
    call: ToolCall,
    renderer: types.SubagentStatusRenderer,
    progress_ctx: *anyopaque,
    progress_fn: *const fn (*anyopaque, types.ToolLifecycleId, []const u8) void,
    lifecycle_id: types.ToolLifecycleId,

    fn init(alloc: Allocator, ctx: Context, call: ToolCall) ?SubagentProgressBridge {
        return .{
            .alloc = alloc,
            .call = call,
            .renderer = ctx.subagent_status_renderer orelse return null,
            .progress_ctx = ctx.tool_progress_ctx orelse return null,
            .progress_fn = ctx.on_tool_progress orelse return null,
            .lifecycle_id = ctx.output_chunk_lifecycle_id orelse return null,
        };
    }

    fn sink(self: *SubagentProgressBridge) subagent_tool_host.ProgressSink {
        return .{ .context = self, .publish_fn = publish };
    }

    fn publish(raw: *anyopaque, status: types.SubagentStatus) void {
        const self: *SubagentProgressBridge = @ptrCast(@alignCast(raw));
        var rendered_status = status;
        const session_title = requestDerivedSubagentSessionTitle(self.alloc, self.call) catch null;
        defer if (session_title) |title| self.alloc.free(title);
        rendered_status.session_title = session_title;
        var status_buf: [256]u8 = undefined;
        const status_line = self.renderer.render(&status_buf, rendered_status);
        if (status_line.len == 0) return;
        const first_line = (tool_presentation.formatSubagentPlainAction(self.alloc, self.call, .active) catch return) orelse return;
        defer self.alloc.free(first_line);
        const row = self.alloc.print("● {s}\n  {s}", .{ first_line, status_line }) catch return;
        defer self.alloc.free(row);
        self.progress_fn(self.progress_ctx, self.lifecycle_id, row);
    }
};

test "subagent progress publishes a complete two-line lifecycle row" {
    const Capture = struct {
        text: ?[]u8 = null,

        fn render(_: *anyopaque, buf: []u8, status: types.SubagentStatus) []const u8 {
            return std.mem.print(buf, "{s} · {s} · {s} · {d}k", .{ status.model, status.effort.displayLabel(), status.session_title orelse "missing", status.input_tokens / 1000 }) catch "";
        }

        fn publish(raw: *anyopaque, _: types.ToolLifecycleId, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.text = std.testing.allocator.dupe(u8, text) catch null;
        }
    };
    var capture = Capture{};
    defer if (capture.text) |text| std.testing.allocator.free(text);
    var bridge = SubagentProgressBridge{
        .alloc = std.testing.allocator,
        .call = .{ .id = "child", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"inspect auth\"}" },
        .renderer = .{ .ctx = &capture, .render_fn = Capture.render },
        .progress_ctx = &capture,
        .progress_fn = Capture.publish,
        .lifecycle_id = .{ .turn_id = 4, .call_id = "child" },
    };
    bridge.sink().publish(.{
        .model = "openai/gpt-5.5",
        .effort = types.ReasoningEffort.literal("high"),
        .input_tokens = 12_000,
        .context_window = 100_000,
    });

    try std.testing.expectEqualStrings("● reviewer working · inspect auth\n  openai/gpt-5.5 · high · reviewer · 12k", capture.text.?);
}

test "subagent session title is derived only from the current request identity" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { arguments_json: []const u8, expected: []const u8 }{
        .{ .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"inspect auth\"}", .expected = "reviewer" },
    };
    for (cases) |case| {
        const title = (try requestDerivedSubagentSessionTitle(alloc, .{
            .id = "child",
            .name = "subagent",
            .arguments_json = case.arguments_json,
        })).?;
        defer alloc.free(title);
        try std.testing.expectEqualStrings(case.expected, title);
    }
    for ([_][]const u8{ "{}", "{\"action\":\"run\",\"task\":\"inspect auth\"}" }) |arguments_json| {
        try std.testing.expect((try requestDerivedSubagentSessionTitle(alloc, .{
            .id = "child",
            .name = "subagent",
            .arguments_json = arguments_json,
        })) == null);
    }
}

fn subagentProviderRefusal(
    alloc: Allocator,
    why: subagent_refusal.Refusal,
) Allocator.Error!subagent_tool_provider.Result {
    return .{ .status = .failure, .body = try why.body(alloc) };
}

/// Checks a subagent's waiting call as main's own, for `answerApproval`
/// (`Runtime.ApprovalCheck`). It borrows the caller's tool context, which
/// this provider call keeps alive while `executeManaged` runs.
const SubagentApprovalCheck = struct {
    runtime: Context,
    /// The subagent whose request this check answers, for the card ACP shows
    /// in main's session. Empty when the answer is not for a named subagent.
    agent: []const u8 = "",

    fn check(raw: *anyopaque, arena: Allocator, call: ToolCall) anyerror!?[]const u8 {
        const self: *SubagentApprovalCheck = @ptrCast(@alignCast(raw));
        const ctx = self.runtime;
        // A name this context cannot resolve is refused, not allowed:
        // `requestPermissionOutcome` allows a name it has no contract for as
        // its not-registered default, and the child's own admission runs the
        // action, so allowing it would grant what main never saw (RULES.md
        // R4.3). An MCP tool main does not advertise is such a name, since
        // the child's profile may select servers main never did.
        if (ctx.tool_registry.lookup(call.name) == null and
            !containsName(ctx.advertised_dynamic_tool_names, call.name))
        {
            return try arena.dupe(u8, "your parent's permissions cannot check this action");
        }
        // The check answers another agent's call, not one of main's, so its
        // card gets an id of its own: main's session must not reuse a card of
        // its own with the child's id, and ACP names the agent on the card
        // from this prefix (`subagentCardAgent`).
        const check_call = types.ToolCall{
            .id = try arena.print("subagent:{s}:{s}", .{ self.agent, call.id }),
            .name = call.name,
            .arguments_json = call.arguments_json,
        };
        // No selected MCP view is passed: a dynamic tool is checked as an
        // advertised name of main's, and one it does not advertise is refused
        // above, so nothing is checked through a view this path cannot supply.
        return switch (try checkNestedCall(ctx, arena, check_call, null)) {
            .allow => null,
            .deny, .fail, .needs_person => |message| message,
        };
    }
};

/// Checks a subagent's waiting call under `ctx` as if the parent called it.
/// Used by `askUnansweredApprovals` in ACP when main's turn ends without
/// answering (`tests/tla/subagent/ParentApproval.tla` `AskClient`).
pub fn checkSubagentApprovalCall(
    ctx: Context,
    arena: Allocator,
    agent: []const u8,
    call: ToolCall,
) anyerror!?[]const u8 {
    var approval_check = SubagentApprovalCheck{
        .runtime = ctx,
        .agent = agent,
    };
    return SubagentApprovalCheck.check(&approval_check, arena, call);
}

/// A message to a subagent with each `[Image #N]` of the caller's images
/// named by its saved file, since the subagent cannot see the caller's
/// images. A message to "parent" goes up, where the images are already its
/// parent's own, and one the names would make too long keeps its text. The
/// copy borrows `request` and `arena`; the host keeps nothing of it.
fn withSavedImagesNamed(
    arena: Allocator,
    request: subagent_model_contract.Request,
    catalog: []const types.ImageAttachment,
) Allocator.Error!subagent_model_contract.Request {
    var routed = request;
    switch (routed) {
        .message => |*message| {
            if (std.mem.eql(u8, message.agent, subagent_model_contract.parent_agent)) return routed;
            const named = try image_attachments.nameSavedImages(arena, message.message, catalog);
            if (named.ptr == message.message.ptr) return routed;
            if (named.len > subagent_model_contract.max_message_bytes) {
                debug_trace.logf("subagent", "image names left out agent={s} reason=too_long bytes={d}", .{ message.agent, named.len });
                return routed;
            }
            message.message = @constCast(named);
        },
        else => {},
    }
    return routed;
}

test "a message the image names would make too long keeps its text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const catalog = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/Users/example/shot.png"),
        .media_type = @constCast("image/png"),
        .blob_path = @constCast("/Users/example/.fx/sessions/v2/s/blobs/b1"),
    }};
    // Within the limit as written, and past it once each placeholder grows
    // into its note.
    const placeholder = "[Image #1]";
    const count = subagent_model_contract.max_message_bytes / placeholder.len;
    const text = try arena.alloc(u8, count * placeholder.len);
    for (0..count) |index| @memcpy(text[index * placeholder.len ..][0..placeholder.len], placeholder);
    const routed = try withSavedImagesNamed(arena, .{ .message = .{ .agent = @constCast("polish"), .message = text } }, &catalog);
    try std.testing.expectEqual(text.ptr, routed.message.message.ptr);
    try std.testing.expectEqual(text.len, routed.message.message.len);
}

test "a message to a subagent names the caller's saved images, and one to the parent keeps its text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const catalog = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/Users/example/shot.png"),
        .media_type = @constCast("image/png"),
        .blob_path = @constCast("/Users/example/.fx/sessions/v2/s/blobs/b1"),
    }};
    const down = try withSavedImagesNamed(arena, .{ .message = .{ .agent = @constCast("polish"), .message = @constCast("Fix [Image #1].") } }, &catalog);
    try std.testing.expectEqualStrings("Fix [Image #1 (image/png) is saved at \"/Users/example/.fx/sessions/v2/s/blobs/b1\".].", down.message.message);
    const up_text = "See [Image #1].";
    const up = try withSavedImagesNamed(arena, .{ .message = .{ .agent = @constCast("parent"), .message = @constCast(up_text) } }, &catalog);
    try std.testing.expectEqual(up_text.ptr, up.message.message.ptr);
    const status = try withSavedImagesNamed(arena, .{ .status = .{} }, &catalog);
    try std.testing.expect(status == .status);
}

fn executeSubagentProvider(
    raw_context: ?*anyopaque,
    arena: Allocator,
    request: *subagent_model_contract.Request,
    invocation_id: []const u8,
) subagent_tool_provider.ExecuteError!subagent_tool_provider.Result {
    const state: *SubagentProviderState = @ptrCast(@alignCast(raw_context.?));
    const ctx = state.runtime;
    const host = ctx.subagent_host orelse
        return subagentProviderRefusal(arena, .host_unavailable);
    const caller_id = ctx.subagent_caller_id orelse
        return subagentProviderRefusal(arena, .{ .caller_unavailable = .unidentified });
    const identity_epoch = host.issueOperationIdentity(invocation_id);
    var progress_bridge = if (state.emit_progress) SubagentProgressBridge.init(arena, ctx, state.call) else null;
    // The parent's answer checks the subagent's waiting call as main's own,
    // with the permission context this call runs under.
    var approval_check = SubagentApprovalCheck{
        .runtime = ctx,
        .agent = switch (request.*) {
            .approve => |value| value.agent,
            else => "",
        },
    };
    var routed = try withSavedImagesNamed(arena, request.*, state.authorized_image_catalog);
    const output = host.executeManaged(arena, &routed, .{
        .observer = ctx.observer,
        .caller_id = caller_id,
        .invocation_id = invocation_id,
        .parent_permission_mode = ctx.permission_mode,
        .root_user_intent_context = ctx.root_user_intent_context,
        .root_user_messages = ctx.root_user_messages,
        .root_user_evidence_complete = ctx.root_user_evidence_complete,
        .defaults = .{
            .provider = ctx.provider,
            .model = ctx.model,
            .effort = ctx.agent_settings.effort,
            .fast_mode = ctx.agent_settings.fast_mode,
            .ultrafast_mode = ctx.agent_settings.ultrafast_mode,
            .conversation_language = ctx.session.languageSnapshot(),
        },
        .max_result_bytes = ctx.agent_settings.max_tool_result_bytes,
        .timestamp_ms = io_mod.milliTimestamp(),
        .identity_epoch = identity_epoch,
        .cancel_flag = state.cancel_flag orelse runtimeCancelFlag(ctx),
        .caller_worker = ctx.worker,
        .turn_messages = ctx.current_turn_messages,
        .approval_check = .{ .context = &approval_check, .check_fn = SubagentApprovalCheck.check },
        .progress = if (progress_bridge) |*bridge| bridge.sink() else null,
        .model_capability_resolver = ctx.model_capability_resolver,
        .model_override_resolver = ctx.model_override_resolver,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Cancelled) return error.Cancelled;
        debug_trace.logf("subagent", "host failure err={s}", .{@errorName(err)});
        return subagentProviderRefusal(arena, .{ .host_failure = .internal });
    };
    if (output.final_status) |status_value| {
        var status = status_value;
        status.session_title = requestDerivedSubagentSessionTitle(arena, state.call) catch null;
        state.completion_sink.* = status;
    }
    return .{
        .status = if (output.success) .success else .failure,
        .body = output.body,
        .started = output.started,
    };
}

fn noopOutput(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, _: []const u8) !void {}

const TestCapturedShellInput = struct {
    command: []u8,
    profile: ?command_environment.Profile,
    timeout_ms: u64,

    fn deinit(self: *TestCapturedShellInput, alloc: Allocator) void {
        alloc.free(self.command);
        alloc.destroy(self);
    }
};

fn decodeTestCapturedShell(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
    }
    for (parsed.value.object.keys()) |name| {
        if (!std.mem.eql(u8, name, "action") and
            !std.mem.eql(u8, name, "command") and
            !std.mem.eql(u8, name, "profile") and
            !std.mem.eql(u8, name, "timeout_ms"))
        {
            return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
        }
    }
    const action = parsed.value.object.get("action") orelse
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
    const command = parsed.value.object.get("command") orelse
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
    if (action != .string or !std.mem.eql(u8, action.string, "run") or
        command != .string)
    {
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
    }
    const profile: ?command_environment.Profile = if (parsed.value.object.get("profile")) |value| blk: {
        if (value == .null) break :blk null;
        if (value != .string) {
            return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
        }
        break :blk std.meta.stringToEnum(
            command_environment.Profile,
            value.string,
        ) orelse return .{ .failure = try ctx.allocator.dupe(
            u8,
            "invalid captured shell input",
        ) };
    } else null;
    const timeout_ms: u64 = if (parsed.value.object.get("timeout_ms")) |value| blk: {
        if (value != .integer or value.integer <= 0) {
            return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
        }
        break :blk @intCast(value.integer);
    } else 600_000;
    const input = try ctx.allocator.create(TestCapturedShellInput);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .command = try ctx.allocator.dupe(u8, command.string),
        .profile = profile,
        .timeout_ms = timeout_ms,
    };
    return .{ .input = .{
        .ptr = input,
        .deinit_fn = struct {
            fn deinit(raw: *anyopaque, alloc: Allocator) void {
                const value: *TestCapturedShellInput = @ptrCast(@alignCast(raw));
                value.deinit(alloc);
            }
        }.deinit,
    } };
}

fn validateTestCapturedShell(
    _: tool_dispatch.DispatchContext,
    _: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

fn testCapturedShellFalse(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn callTestCapturedShell(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(TestCapturedShellInput);
    const backend = ctx.run_command_backend orelse return .{
        .failure = try ctx.allocator.dupe(u8, "captured shell backend unavailable"),
    };
    var shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&shell_buffer);
    const environment = shell_resolver.environment(
        ctx.allocator,
        configured,
        input.profile,
    ) catch return .{
        .failure = try ctx.allocator.dupe(u8, "captured shell profile unavailable"),
    };
    defer switch (environment) {
        .clean, .user => |path| ctx.allocator.free(path),
        .legacy, .workspace_clean => {},
    };
    return backend.execute(ctx, .{
        .command = input.command,
        .resolved_cwd = ctx.workspace_root,
        .environment = environment,
        .timeout_ms = input.timeout_ms,
    });
}

const test_captured_shell = blk: {
    var tool = test_builtin_tools.shell;
    tool.executor_kind = .run_command;
    tool.decode = decodeTestCapturedShell;
    tool.validate = validateTestCapturedShell;
    tool.call = callTestCapturedShell;
    tool.captured_command_fn = null;
    tool.process_local_fn = null;
    tool.reads_only_fn = testCapturedShellFalse;
    tool.irreversible_fn = testCapturedShellFalse;
    break :blk tool;
};

const test_tool_registry = tool_dispatch.Registry{ .tools = &.{
    test_builtin_tools.glob_files,
    test_builtin_tools.grep_files,
    test_builtin_tools.read_file,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
    test_builtin_tools.web_fetch,
    test_builtin_tools.web_search,
    test_captured_shell,
    test_builtin_tools.install_skill,
    test_builtin_tools.subagent,
    test_builtin_tools.toolbox,
    test_builtin_tools.ask_user_question,
    test_builtin_tools.read_tool_result,
} };

fn matchesTestRunCommandCompatibility(command: []const u8) bool {
    return std.mem.startsWith(u8, command, "fx-compatibility-probe");
}

fn executeTestRunCommandCompatibility(
    ctx: tool_dispatch.DispatchContext,
    _: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .success = try ctx.allocator.dupe(u8, "registered compatibility\n") };
}

const test_compatible_tool = blk: {
    var tool = test_builtin_tools.install_skill;
    tool.run_command_compatibility = .{
        .matches = matchesTestRunCommandCompatibility,
        .execute = executeTestRunCommandCompatibility,
    };
    break :blk tool;
};

fn executeFailingRunCommandCompatibility(
    ctx: tool_dispatch.DispatchContext,
    _: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .failure = try tool_result_errors.formatToolExecutionErrorJson(
        ctx.allocator,
        "shell",
        error.SkillInstallFailed,
    ) };
}

const test_failing_compatible_tool = blk: {
    var tool = test_builtin_tools.install_skill;
    tool.run_command_compatibility = .{
        .matches = matchesTestRunCommandCompatibility,
        .execute = executeFailingRunCommandCompatibility,
    };
    break :blk tool;
};

const test_compatibility_registry = tool_dispatch.Registry{ .tools = &.{
    test_captured_shell,
    test_compatible_tool,
} };

const test_failing_compatibility_registry = tool_dispatch.Registry{ .tools = &.{
    test_captured_shell,
    test_failing_compatible_tool,
} };

fn gatherNoopTestContext(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendNoopTestStaticContext(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

fn appendNoopTestTransientContext(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

const test_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.tool_runtime_context",
    .gather_project_context_fn = gatherNoopTestContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendNoopTestStaticContext,
    .append_transient_fn = appendNoopTestTransientContext,
} };

const test_review_calls = [_]ToolCall{
    .{ .id = "test-review", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf test\",\"timeout_ms\":600000}" },
};
const test_review_root_messages = [_][]const u8{"test root request"};

fn testReviewTurn() permission_auto_classifier.ReviewTurnContext {
    return .{
        .model = "openai/gpt-5",
        .pending_assistant = .{ .role = .assistant, .tool_calls = &test_review_calls },
        .target_call_id = "test-review",
        .origin = .root,
        .trusted_root_context = test_review_root_messages[0],
    };
}

const shell_snapshot = @import("../terminal/shell_snapshot.zig");

const TestRuntime = struct {
    observer: ?*observation.Observer = null,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    tool_registry: tool_dispatch.Registry = test_tool_registry,
    nested_tool_registry: ?tool_dispatch.Registry = null,
    worker: WorkerRuntime = .{},
    session: SessionRuntime = .{ .max_history_turns = 8 },
    subagent_host: ?*subagent_tool_host.Runtime = null,
    subagent_caller_id: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    user_turn_id: u64 = 0,
    model: []const u8 = "",
    reviewer_model: []const u8 = "",
    session_allocator: Allocator = std.testing.allocator,
    workspace_root: []const u8 = "/tmp",
    ignored_list_entries: []const []const u8 = &.{},
    skills_dir: []const u8 = "",
    skill_locations: ?*const skill_contract.Locations = null,
    lifecycle_scope_kind: hooks.ScopeKind = .ask,
    user_hooks: ?*runtime_lifecycle.UserHooksRuntime = null,
    hook_trust_required: bool = true,
    profile_allows_skill: bool = true,
    tracker: ?*change_tracker.ChangeTracker = null,
    permission_rules: types.PermissionRuleSet = .{},
    permission_grants: []const PermissionGrant = &.{},
    session_grants: []const PermissionGrant = &.{},
    cancel_flag: ?*std.atomic.Value(bool) = null,
    permission_mode: PermissionMode = .ask,
    max_command_output_bytes: usize = 64 * 1024,
    max_tool_result_bytes: usize = 64 * 1024,
    api_key: []const u8 = "",
    provider: model_provider.ProviderId = .gateway,
    provider_capabilities: provider_set.Bundle.Capabilities = .{
        .fx_search = true,
        .vision_fallback = true,
    },
    gateway_team: ?[]const u8 = null,
    gateway_retry_count: usize = 0,
    gateway_chat_url: []const u8 = "",
    context_limits: context_limits.Values = .{},
    command_artifact_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    command_timeout_ms: ?usize = null,
    interactive: bool = true,
    host_tool_provider: ?tool_dispatch.HostToolProvider = null,
    mcp_ctx: ?*anyopaque = null,
    mcp_has_tool: ?tool_mcp_runtime.HasToolFn = null,
    mcp_validate_tool: ?tool_mcp_runtime.ValidateToolFn = null,
    mcp_call_tool: ?tool_mcp_runtime.CallToolFn = null,
    mcp_search_tools: ?tool_mcp_runtime.SearchToolsFn = null,
    mcp_tool_schema: ?tool_mcp_runtime.ToolSchemaFn = null,
    mcp_access_changed: ?tool_mcp_runtime.AccessChangedFn = null,
    mcp_snapshot_tool: ?tool_mcp_runtime.SnapshotToolFn = null,
    mcp_input_responder: ?tool_mcp_runtime.InputResponder = null,
    advertised_dynamic_tool_names: []const []const u8 = &.{},
    auto_classifier: permission_auto_classifier.Classifier = .disabled(),
    web_search_runtime_ready: bool = false,
    web_search_backend: ?tool_dispatch.WebSearchBackend = null,
    web_search_progress_ctx: ?*anyopaque = null,
    on_web_search_progress: ?tool_dispatch.WebSearchProgressFn = null,
    web_fetch_runtime: ?*web_fetch_runtime.Runtime = null,
    web_fetch_artifact_store: ?*web_fetch_artifacts.Store = null,
    web_fetch_artifact_error: ?anyerror = null,
    web_fetch_progress_ctx: ?*anyopaque = null,
    on_web_fetch_progress: ?tool_dispatch.WebFetchProgressFn = null,
    workspace_executor: ?js_host_workspace.Executor = null,
    host_sandbox_default: tool_admission.HostSandboxDefault = .none,
    profile_allows_edit_file: bool = true,
    profile_allows_write_file: bool = true,
    profile_allows_web_fetch: bool = true,
    profile_allows_web_search: bool = true,
    profile_allows_read_file: bool = true,
    profile_allows_ask_user_question: bool = true,
    profile_allows_shell: bool = true,

    fn deinit(self: *TestRuntime, alloc: Allocator) void {
        self.worker.deinit(alloc);
        self.session.deinit(alloc);
        shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    }

    fn context(self: *TestRuntime) Context {
        return .{
            .workspace_root = self.workspace_root,
            .ignored_list_entries = self.ignored_list_entries,
            .max_list_entries = 100,
            .max_read_file_bytes = 64 * 1024,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = self.max_command_output_bytes,
            .agent_settings = .{ .max_tool_result_bytes = self.max_tool_result_bytes, .review_model = self.reviewer_model },
            .api_key = self.api_key,
            .agent_stream_provider = self.agent_stream_provider,
            .observer = self.observer,
            .gateway_team = self.gateway_team,
            .provider = self.provider,
            .provider_capabilities = self.provider_capabilities,
            .model = self.model,
            .gateway_retry_count = self.gateway_retry_count,
            .gateway_chat_url = self.gateway_chat_url,
            .agent_step_limit = 0,
            .permission_mode = self.permission_mode,
            .permission_grants = self.permission_grants,
            .session_grants = self.session_grants,
            .permission_rules = self.permission_rules,
            .tool_registry = self.tool_registry,
            .nested_tool_registry = self.nested_tool_registry,
            .subagent_host = self.subagent_host,
            .subagent_caller_id = self.subagent_caller_id,
            .user_turn_id = self.user_turn_id,
            .worker = &self.worker,
            .permission_prompter = if (self.interactive)
                tool_admission.workerPrompter(&self.worker)
            else
                null,
            .cancel_flag = self.cancel_flag,
            .session = &self.session,
            .session_allocator = self.session_allocator,
            .skills_dir = self.skills_dir,
            .skill_locations = self.skill_locations,
            .lifecycle_scope = .{ .kind = self.lifecycle_scope_kind, .workspace_root = self.workspace_root, .session_id = self.session_id },
            .user_hooks = self.user_hooks,
            .hook_trust_required = self.hook_trust_required,
            .profile_allows_skill = self.profile_allows_skill,
            .profile_allows_edit_file = self.profile_allows_edit_file,
            .profile_allows_write_file = self.profile_allows_write_file,
            .profile_allows_web_fetch = self.profile_allows_web_fetch,
            .profile_allows_web_search = self.profile_allows_web_search,
            .profile_allows_read_file = self.profile_allows_read_file,
            .profile_allows_ask_user_question = self.profile_allows_ask_user_question,
            .profile_allows_shell = self.profile_allows_shell,
            .context_registry = test_context_registry,
            .context_limits = self.context_limits,
            .output_chunk_ctx = undefined,
            .on_output_chunk = noopOutput,
            .command_artifact_dir = self.command_artifact_dir,
            .session_child_capability = self.session_child_capability,
            .ephemeral_command_replay = self.ephemeral_command_replay,
            .command_timeout_ms = self.command_timeout_ms,
            .tracker = self.tracker,
            .host_tool_provider = self.host_tool_provider,
            .mcp_ctx = self.mcp_ctx,
            .mcp_has_tool = self.mcp_has_tool,
            .mcp_validate_tool = self.mcp_validate_tool,
            .mcp_call_tool = self.mcp_call_tool,
            .mcp_search_tools = self.mcp_search_tools,
            .mcp_tool_schema = self.mcp_tool_schema,
            .mcp_access_changed = self.mcp_access_changed,
            .mcp_snapshot_tool = self.mcp_snapshot_tool,
            .mcp_input_responder = self.mcp_input_responder,
            .advertised_dynamic_tool_names = self.advertised_dynamic_tool_names,
            .auto_classifier = self.auto_classifier,
            .permission_review_turn = testReviewTurn(),
            .web_fetch_runtime = self.web_fetch_runtime,
            .web_fetch_artifact_store = self.web_fetch_artifact_store,
            .web_fetch_artifact_error = self.web_fetch_artifact_error,
            .web_search_runtime_ready = self.web_search_runtime_ready,
            .web_search_backend = self.web_search_backend,
            .web_search_progress_ctx = self.web_search_progress_ctx,
            .on_web_search_progress = self.on_web_search_progress,
            .web_fetch_progress_ctx = self.web_fetch_progress_ctx,
            .on_web_fetch_progress = self.on_web_fetch_progress,
            .workspace_executor = self.workspace_executor,
            .host_sandbox_default = self.host_sandbox_default,
            .interactive = self.interactive,
        };
    }
};

const CancelTestCommandOnOutput = struct {
    flag: *std.atomic.Value(bool),
    needle: []const u8,
    seen: bool = false,

    fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, chunk: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, chunk, self.needle) == null) return;
        self.seen = true;
        self.flag.store(true, .seq_cst);
    }
};

fn runCommandArgsForTest(alloc: Allocator, command: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"action\":\"run\",\"command\":");
    try text_utils.writeJsonCompact(command, &out.writer);
    try out.writer.writeAll(",\"timeout_ms\":600000}");
    return out.toOwnedSlice();
}

fn executeTestRunCommand(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
) !ToolExecutionResult {
    const terminal_call = try terminalExecCallForTest(arena, call);
    const command_ctx = try tool_admission.runCommandContext(ctx.admissionInput(), arena, terminal_call);
    return executeToolCallAuthorized(ctx, .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = terminal_call,
        .authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .configured_rule,
        } } },
        .session_grants = ctx.session_grants,
        .advertised_dynamic_tool_names = ctx.advertised_dynamic_tool_names,
        .agent_settings = ctx.agent_settings,
    });
}

fn terminalExecCallForTest(arena: Allocator, call: ToolCall) !ToolCall {
    if (std.mem.eql(u8, call.name, "shell")) return call;
    if (!std.mem.eql(u8, call.name, "run_command")) return call;
    var args = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        call.arguments_json,
        .{ .allocate = .alloc_always },
    );
    if (args != .object) return error.InvalidToolArguments;
    try args.object.put(arena, "action", .{ .string = "run" });
    try args.object.put(arena, "timeout_ms", .{ .integer = 600_000 });
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    try text_utils.writeJsonCompact(args, &out.writer);
    var migrated = call;
    migrated.name = "shell";
    migrated.arguments_json = try out.toOwnedSlice();
    return migrated;
}

test "registered terminal exec preserves invalid execution authority error" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var rt = TestRuntime{};
    defer rt.deinit(std.testing.allocator);
    var ctx = rt.context();
    ctx.lifecycle_scope = .{ .kind = .subagent, .workspace_root = rt.workspace_root, .subagent_id = 8 };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = ToolCall{
        .id = "invalid-authority",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf should-not-run\",\"timeout_ms\":600000}",
    };

    try std.testing.expectError(
        error.InvalidRunCommandExecutionAuthority,
        executeToolCallAuthorized(ctx, .{
            .call_allocator = arena,
            .result_allocator = arena,
            .call = call,
            .authority = .ordinary,
            .session_grants = &.{},
            .advertised_dynamic_tool_names = &.{},
            .agent_settings = .{ .max_tool_result_bytes = rt.max_tool_result_bytes },
        }),
    );
    var metrics: [1]diagnostics.ToolCallMetric = undefined;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.snapshotToolCalls(&metrics));
    try std.testing.expectEqual(@as(u64, 8), metrics[0].subagent_id);
    try std.testing.expectEqual(diagnostics.ToolCallOutcome.runtime_failed, metrics[0].outcome);
}

test "captured command compatibility bypasses compound commands" {
    var rt = TestRuntime{ .tool_registry = test_compatibility_registry };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect((try tool_dispatch.dispatchRunCommandCompatibility(typedDispatchContext(rt.context(), arena), rt.tool_registry, .{
        .command = "fx-compatibility-probe; printf shell-fallback",
        .resolved_cwd = "/tmp",
        .environment = .legacy,
        .timeout_ms = 600_000,
    })) == null);

    for ([_]command_environment.Environment{
        .{ .clean = "/bin/zsh" },
        .{ .user = "/bin/zsh" },
    }) |environment| {
        try std.testing.expect((try tool_dispatch.dispatchRunCommandCompatibility(
            typedDispatchContext(rt.context(), arena),
            rt.tool_registry,
            .{
                .command = "fx-compatibility-probe",
                .resolved_cwd = "/tmp",
                .environment = environment,
                .timeout_ms = 600_000,
            },
        )) == null);
    }
}

test "run command compatibility returns installer failure without shell fallback" {
    var rt = TestRuntime{
        .tool_registry = test_failing_compatibility_registry,
        .interactive = false,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const result = (try tool_dispatch.dispatchRunCommandCompatibility(
        typedDispatchContext(rt.context(), arena_state.allocator()),
        rt.tool_registry,
        .{
            .command = "fx-compatibility-probe",
            .resolved_cwd = "/tmp",
            .environment = .legacy,
            .timeout_ms = 600_000,
        },
    )) orelse return error.TestExpectedEqual;

    const failure = result.failure;
    try expectToolErrorField(failure, "type", "tool_execution_failed");
    try expectToolErrorField(failure, "tool_name", "shell");
    try expectToolErrorDetailString(failure, "error", "SkillInstallFailed");
}

fn unexpectedTestPrompt(
    _: *anyopaque,
    _: Allocator,
    _: permission_request.PermissionRequest,
    _: ToolCall,
    _: ?*const diff_mod.FileReview,
    _: ?[]const types.PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    return error.TestUnexpectedPrompt;
}

const TestAutoReview = struct {
    calls: usize = 0,
    decision: permission_auto_classifier.Decision = .clear,
    risk: permission_auto_classifier.Risk = .low,
    rationale: []const u8 = "test automatic review",
    action_tag: ?std.meta.Tag(permission_auto_classifier.Action) = null,
    exact_command: ?[]const u8 = null,
    exact_arguments_json: ?[]const u8 = null,
    file_display_path: ?[]const u8 = null,
    file_additions: usize = 0,
    file_deletions: usize = 0,
    file_review_rows: usize = 0,
    target_path: ?[]const u8 = null,

    fn review(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        request: permission_auto_classifier.ReviewRequest,
    ) anyerror!permission_auto_classifier.ParseOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        self.target_path = if (request.targets.len > 0)
            request.targets[0].path
        else
            null;
        self.action_tag = std.meta.activeTag(request.action);
        switch (request.action) {
            .shell_input => |shell_input| self.exact_arguments_json = shell_input.arguments_json,
            .command => |command| self.exact_command = command.command,
            .file_mutation => |file| {
                self.file_display_path = file.display_path;
                self.file_additions = file.additions;
                self.file_deletions = file.deletions;
                self.file_review_rows = file.review.rowCount();
            },
            .tool => |tool| {
                self.exact_arguments_json = tool.arguments_json;
            },
        }
        return .{ .valid = .{
            .risk = self.risk,
            .decision = self.decision,
            .rationale = try alloc.dupe(u8, self.rationale),
        } };
    }

    fn classifier(self: *@This()) permission_auto_classifier.Classifier {
        return .withOverride(self, review);
    }
};

test "admission input represents prompt capability directly" {
    var rt = TestRuntime{ .interactive = false };
    defer rt.deinit(std.testing.allocator);
    var ctx = rt.context();

    try std.testing.expect(ctx.admissionInput().permission_prompter == null);

    ctx.permission_prompter = .{ .context = &rt, .request_fn = unexpectedTestPrompt };
    const admission = ctx.admissionInput();
    try std.testing.expect(admission.permission_prompter != null);
}

fn unexpectedTestReview(
    _: ?*anyopaque,
    _: Allocator,
    _: permission_auto_classifier.ProviderInput,
    _: permission_auto_classifier.ReviewRequest,
) anyerror!permission_auto_classifier.ParseOutcome {
    return error.TestUnexpectedReview;
}

test "a safety review never gets a sign-in its provider does not take" {
    var rt = TestRuntime{};
    defer rt.deinit(std.testing.allocator);
    var ctx = rt.context();
    ctx.permission_reviewer_provider = .{ .review_fn = unexpectedTestReview };
    ctx.credential_source = .chatgpt_subscription;

    // A ChatGPT token never goes to AI Gateway's reviewer.
    ctx.provider = .gateway;
    try std.testing.expect(ctx.admissionInput().auto_classifier.provider.?.review_fn != unexpectedTestReview);
    // That review is unavailable, so it never approves (R4.2).
    const refused = try ctx.admissionInput().auto_classifier.review(std.testing.allocator, undefined);
    try std.testing.expectEqual(permission_auto_classifier.ParseOutcome{ .invalid = .provider_context_missing }, refused);

    // Codex's reviewer takes it.
    ctx.provider = .codex;
    try std.testing.expect(ctx.admissionInput().auto_classifier.provider.?.review_fn == unexpectedTestReview);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, haystack, needle) != null);
}

fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, haystack, needle) == null);
}

fn expectCommandResultField(json: []const u8, field: []const u8, expected: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .string);
    try std.testing.expectEqualStrings(expected, value.string);
}

fn expectCommandResultBool(json: []const u8, field: []const u8, expected: bool) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .bool);
    try std.testing.expectEqual(expected, value.bool);
}

fn expectCommandResultInt(json: []const u8, field: []const u8, expected: anytype) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .integer);
    try std.testing.expectEqual(@as(i64, @intCast(expected)), value.integer);
}

fn expectCommandResultNull(json: []const u8, field: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .null);
}

fn expectCommandResultStringPrefix(json: []const u8, field: []const u8, prefix: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .string);
    try std.testing.expect(std.mem.startsWith(u8, value.string, prefix));
}

fn expectToolErrorField(json: []const u8, field: []const u8, expected: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const error_obj = parsed.value.object.get("error").?.object;
    const value = error_obj.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .string);
    try std.testing.expectEqualStrings(expected, value.string);
}

fn expectToolErrorDetailString(json: []const u8, field: []const u8, expected: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const details = parsed.value.object.get("error").?.object.get("details").?.object;
    const value = details.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .string);
    try std.testing.expectEqualStrings(expected, value.string);
}

fn expectToolErrorDetailInt(json: []const u8, field: []const u8, expected: i64) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const details = parsed.value.object.get("error").?.object.get("details").?.object;
    const value = details.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .integer);
    try std.testing.expectEqual(expected, value.integer);
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, content: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| {
        try dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try dir.createFile(std.testing.io, path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

fn writeLargeTestFile(dir: std.Io.Dir, path: []const u8, prefix: []const u8, fill_len: usize) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| {
        try dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try dir.createFile(std.testing.io, path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), prefix);

    var chunk: [4096]u8 = undefined;
    @memset(&chunk, 'x');
    var remaining = fill_len;
    while (remaining > 0) {
        const n = @min(remaining, chunk.len);
        try file.writeStreamingAll(io_mod.getIo(), chunk[0..n]);
        remaining -= n;
    }
}

fn readTraceFileForTest(alloc: Allocator, trace_path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(io_mod.getIo());
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(std.testing.io, &read_buf);
    return reader.interface.allocRemaining(alloc, std.Io.Limit.limited(64 * 1024));
}

const WebSearchBackendFixture = struct {
    calls: usize = 0,

    fn search(
        raw_ctx: *anyopaque,
        ctx: tool_dispatch.DispatchContext,
        request: web_search_contract.Request,
    ) anyerror!web_search_contract.ExecutionOutput {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        if (ctx.on_web_search_progress) |on_progress| {
            on_progress(ctx.web_search_progress_ctx.?, ctx.tool_call_id, .{ .query_started = request.query });
            on_progress(ctx.web_search_progress_ctx.?, ctx.tool_call_id, .{ .results_received = .{
                .query = request.query,
                .result_count = 3,
            } });
        }
        return .{
            .output = .{
                .query = request.query,
                .results = &.{},
                .duration_ms = 17,
                .web_search_requests = 2,
            },
            .inner_usage = .{ .input_tokens = 12, .output_tokens = 34, .web_search_requests = 2 },
        };
    }
};

const WebSearchProgressCapture = struct {
    searching_count: usize = 0,
    found_count: usize = 0,
    call_id: []const u8 = "",
    query_buf: [128]u8 = undefined,
    query_len: usize = 0,
    result_count: usize = 0,

    fn onProgress(raw_ctx: *anyopaque, call_id: []const u8, progress: types.WebSearchProgress) void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        self.call_id = call_id;
        switch (progress) {
            .query_started => |query| {
                self.searching_count += 1;
                self.setQuery(query);
            },
            .results_received => |update| {
                self.found_count += 1;
                self.setQuery(update.query);
                self.result_count = update.result_count;
            },
        }
    }

    fn setQuery(self: *@This(), query: []const u8) void {
        self.query_len = @min(self.query_buf.len, query.len);
        @memcpy(self.query_buf[0..self.query_len], query[0..self.query_len]);
    }

    fn queryView(self: *const @This()) []const u8 {
        return self.query_buf[0..self.query_len];
    }
};

fn expectToolOutput(ctx: Context, tool_name: []const u8, args_json: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = try executeToolCall(ctx, arena, .{
        .id = "1",
        .name = tool_name,
        .arguments_json = args_json,
    });
    try std.testing.expectEqualStrings(expected, result.model_output);
    if (result.diff_entry) |payload| {
        diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    }
}

fn absolutePathExists(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

fn setTestHome(home: ?[]const u8) !void {
    const map = try std.heap.c_allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(std.heap.c_allocator);
    if (home) |value| try map.put("HOME", value);
    io_mod.setEnvironMap(map);
}

test "tool runtime explicit cancellation source overrides worker fallback" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var rt = TestRuntime{ .cancel_flag = &cancel_flag };
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    try std.testing.expect(typedDispatchContext(rt.context(), arena_state.allocator()).cancel_flag.? == &cancel_flag);
}

test "agent terminal lease cleanup ignores preexisting turn cancellation" {
    var cancel_flag = std.atomic.Value(bool).init(true);
    var rt = TestRuntime{ .cancel_flag = &cancel_flag };
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const cleanup = terminal_lease_cleanup_dispatch_context(
        rt.context(),
        arena_state.allocator(),
    );
    try std.testing.expect(cleanup.cancel_flag == null);
}

test "read-only local runtime tools are registered in built-in registry" {
    const cases = [_]struct {
        name: []const u8,
        kind: tool_specs.ExecutorKind,
    }{
        .{ .name = "glob_files", .kind = .glob_files },
        .{ .name = "grep_files", .kind = .grep_files },
        .{ .name = "read_file", .kind = .read_file },
        .{ .name = "read_tool_result", .kind = .read_tool_result },
    };

    var rt = TestRuntime{};
    defer rt.deinit(std.testing.allocator);
    const registry = rt.context().tool_registry;
    for (cases) |case| {
        const found = registry.lookup(case.name) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(case.kind, found.executor_kind);
    }
    const terminal_tool = test_builtin_tools.registry.lookup("shell") orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(tool_specs.ExecutorKind.terminal, terminal_tool.executor_kind);
    try std.testing.expect(registry.lookup("run_command") == null);
}

test "tool runtime validates and executes only tools from supplied registry" {
    const alloc = std.testing.allocator;
    var empty_rt = TestRuntime{ .tool_registry = .{} };
    defer empty_rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const call = ToolCall{
        .id = "read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    };
    try std.testing.expectEqual(
        tool_contracts.ToolCallValidationResult.not_registered,
        (try validateToolCallTexts(empty_rt.context(), arena, call)).result,
    );

    const missing = try executeToolCall(empty_rt.context(), arena, call);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, missing.status);
    try std.testing.expectEqualStrings("Unsupported tool: read_file", missing.model_output);

    const read_only_registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.read_file} };
    var read_rt = TestRuntime{ .tool_registry = read_only_registry };
    defer read_rt.deinit(alloc);
    try std.testing.expect(((try validateToolCallTexts(read_rt.context(), arena, call)).result) == .valid);
}

test "removed tool names are not callable" {
    var rt = TestRuntime{};
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "memory", "skill_search", "mcp_search_tools" }) |name| {
        const result = try executeToolCall(rt.context(), arena, .{
            .id = "removed-tool",
            .name = name,
            .arguments_json = "{\"query\":\"review runtime\"}",
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
        const expected = try arena.print("Unsupported tool: {s}", .{name});
        try std.testing.expectEqualStrings(expected, result.model_output);
    }
}

test "a call of a tool fx does not know names it as visible text in the result the model reads" {
    var rt = TestRuntime{};
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { name: []const u8, shown: []const u8 }{
        .{ .name = "missing_tool", .shown = "Unsupported tool: missing_tool" },
        .{ .name = "", .shown = "Unsupported tool: " },
        .{ .name = "x\x1b]0;owned\x07y", .shown = "Unsupported tool: x&#x1b;]0;owned&#x07;y" },
        .{ .name = "a\x00b\r\nc", .shown = "Unsupported tool: a&#x00;b&#x0d;&#x0a;c" },
    };
    for (cases) |case| {
        const call: ToolCall = .{ .id = "odd-tool", .name = case.name, .arguments_json = "{}" };
        // The same text through the way a native call is run and the way a
        // wasi host runs a workspace call.
        const executed = try executeToolCall(rt.context(), arena, call);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, executed.status);
        try std.testing.expectEqualStrings(case.shown, executed.model_output);
        const workspace = try executeWorkspaceToolCallInner(rt.context(), arena, call, .ordinary, true);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, workspace.status);
        try std.testing.expectEqualStrings(case.shown, workspace.model_output);
    }
}

test "a workspace call of a tool that is not the one shell tool answers as an unsupported tool" {
    var rt = TestRuntime{};
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `read_file` is registered, but a workspace call runs only a registry
    // of the shell tool alone.
    const result = try executeWorkspaceToolCallInner(rt.context(), arena, .{
        .id = "other-tool",
        .name = "read_file",
        .arguments_json = "{}",
    }, .ordinary, true);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expectEqualStrings("Unsupported tool: read_file", result.model_output);
}

test "a workspace call of unsupported bash hints the visible shell tool unless bash is registered or no shell exists" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var workspace_rt = TestRuntime{ .tool_registry = test_browser_workspace_tools.registry };
    defer workspace_rt.deinit(std.testing.allocator);
    const hinted = try executeWorkspaceToolCallInner(workspace_rt.context(), arena, .{
        .id = "bash-ws",
        .name = "bash",
        .arguments_json = "{}",
    }, .ordinary, true);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, hinted.status);
    try std.testing.expectEqualStrings("Unsupported tool: bash. Use shell instead.", hinted.model_output);

    var no_shell_rt = TestRuntime{ .tool_registry = .{ .tools = &.{test_builtin_tools.read_file} } };
    defer no_shell_rt.deinit(std.testing.allocator);
    const no_shell = try executeWorkspaceToolCallInner(no_shell_rt.context(), arena, .{
        .id = "bash-no-shell",
        .name = "bash",
        .arguments_json = "{}",
    }, .ordinary, true);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, no_shell.status);
    try std.testing.expectEqualStrings("Unsupported tool: bash", no_shell.model_output);

    var bash_tool = test_builtin_tools.read_file;
    bash_tool.name = "bash";
    bash_tool.model_schema.name = "bash";
    const with_bash_tools = [_]tool_dispatch.Tool{ test_builtin_tools.shell, bash_tool };
    var with_bash_rt = TestRuntime{ .tool_registry = .{ .tools = &with_bash_tools } };
    defer with_bash_rt.deinit(std.testing.allocator);
    const registered_bash = try executeWorkspaceToolCallInner(with_bash_rt.context(), arena, .{
        .id = "bash-registered",
        .name = "bash",
        .arguments_json = "{}",
    }, .ordinary, true);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, registered_bash.status);
    try std.testing.expectEqualStrings("Unsupported tool: bash", registered_bash.model_output);
}

test "context-off dispatch hints shell for unknown bash and reports unknown foo while keeping unselected MCP in toolbox" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var mcp_fixture: u8 = 0;
    const mcp_ops = struct {
        fn callTool(
            _: *anyopaque,
            alloc: Allocator,
            _: []const u8,
            _: []const u8,
            _: usize,
            _: tool_mcp_runtime.CallOptions,
        ) anyerror!?tool_mcp_runtime.CallResult {
            return .{ .model_output = try alloc.dupe(u8, "mcp ok") };
        }
    };
    var install_tool = test_builtin_tools.install_skill;
    install_tool.call = registryOwnedInstallSkillCall;
    const tools = [_]tool_dispatch.Tool{ test_builtin_tools.shell, install_tool };
    var rt = TestRuntime{
        .tool_registry = .{ .tools = &tools },
        .mcp_ctx = @ptrCast(&mcp_fixture),
        .mcp_call_tool = mcp_ops.callTool,
    };
    defer rt.deinit(std.testing.allocator);

    const bash_result = try executeToolCallAuthorized(rt.context(), .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{ .id = "bash-call", .name = "bash", .arguments_json = "{\"command\":\"echo hi\"}" },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = 64 * 1024 },
        .classification_complete = false,
        .toolbox_behind = &.{"install_skill"},
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, bash_result.status);
    try std.testing.expectEqualStrings("Unsupported tool: bash. Use shell instead.", bash_result.model_output);

    const foo_result = try executeToolCallAuthorized(rt.context(), .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{ .id = "foo-call", .name = "foo", .arguments_json = "{}" },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = 64 * 1024 },
        .classification_complete = false,
        .toolbox_behind = &.{"install_skill"},
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, foo_result.status);
    try std.testing.expectEqualStrings("Unsupported tool: foo", foo_result.model_output);

    const mcp_result = try executeToolCallAuthorized(rt.context(), .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{ .id = "mcp-call", .name = "mcp_other", .arguments_json = "{}" },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = 64 * 1024 },
        .classification_complete = false,
        .toolbox_behind = &.{"install_skill"},
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, mcp_result.status);
    try expectContains(mcp_result.model_output, "mcp_other is not one of the tools in this request. Open it with toolbox");

    const behind_result = try executeToolCallAuthorized(rt.context(), .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{ .id = "behind-call", .name = "install_skill", .arguments_json = "{\"source\":\"/tmp/skills\",\"skill\":\"workflow\"}" },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = 64 * 1024 },
        .classification_complete = false,
        .toolbox_behind = &.{"install_skill"},
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, behind_result.status);
    try std.testing.expectEqualStrings("registry-owned install_skill", behind_result.model_output);
}

fn registryOwnedWebFetchCall(
    ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    _ = input;
    return .{ .success = try ctx.allocator.dupe(u8, "registry-owned web_fetch") };
}

fn registryOwnedWebSearchCall(
    ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    _ = input;
    return .{ .success = try ctx.allocator.dupe(u8, "registry-owned web_search") };
}

fn registryOwnedTerminalExecCall(
    ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    _ = input;
    return .{ .success = try ctx.allocator.dupe(u8, "registry-owned terminal exec") };
}

fn registryOwnedAskQuestionCall(
    ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    _ = input;
    if (ctx.ask_question_ctx == null or ctx.ask_question_batch == null) {
        return error.InvalidToolArguments;
    }
    return .{ .success = try ctx.allocator.dupe(u8, "registry-owned ask_user_question") };
}

fn registryOwnedInstallSkillCall(
    ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    _ = input;
    return .{ .success = try ctx.allocator.dupe(u8, "registry-owned install_skill") };
}

const QuestionBridgeThreadState = struct {
    worker: *WorkerRuntime,
    entries: []const types.QuestionBatchEntry,
    answers: ?[][]u8 = null,
    err: ?Allocator.Error = null,
};

fn runQuestionBridge(state: *QuestionBridgeThreadState) void {
    state.answers = requestQuestionBatchWithWorker(
        state.worker,
        std.testing.allocator,
        state.entries,
    ) catch |err| {
        state.err = err;
        return;
    };
}

fn waitForQuestionBridgeSnapshot(worker: *WorkerRuntime) !worker_runtime.PendingQuestionBatchSnapshot {
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        if (try worker.snapshotPendingQuestionBatch(std.testing.allocator)) |snapshot| return snapshot;
        io_mod.sleep(std.time.ns_per_ms);
    }
    return error.TestExpectedEqual;
}

test "ask_user_question worker bridge preserves allocator ownership" {
    const worker_alloc = std.heap.c_allocator;
    const options = [_]types.QuestionOption{
        .{ .label = "Inspect repo state", .description = "Review local files first." },
        .{ .label = "Run tests", .description = "Start with verification." },
    };
    const entries = [_]types.QuestionBatchEntry{.{
        .question = "Choose next step?",
        .options = &options,
    }};

    var worker = WorkerRuntime{};
    defer worker.deinit(worker_alloc);
    var state = QuestionBridgeThreadState{
        .worker = &worker,
        .entries = &entries,
    };
    const thread = try std.Thread.spawn(.{}, runQuestionBridge, .{&state});
    var thread_joined = false;
    defer if (!thread_joined) {
        worker.requestStop();
        thread.join();
    };

    var snapshot = try waitForQuestionBridgeSnapshot(&worker);
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Choose next step?", snapshot.entries[0].question);
    try worker.submitQuestionBatchAnswer(worker_alloc, &.{"Run tests"}, null);
    thread.join();
    thread_joined = true;
    defer freeQuestionAnswers(std.testing.allocator, state.answers);

    try std.testing.expect(state.err == null);
    try std.testing.expectEqual(@as(usize, 1), state.answers.?.len);
    try std.testing.expectEqualStrings("Run tests", state.answers.?[0]);
}

const FullQuestionBatchExecution = struct {
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    max_tool_result_bytes: usize,
    result: ?ToolExecutionResult = null,
    err: ?anyerror = null,

    fn run(self: *FullQuestionBatchExecution) void {
        self.result = executeToolCallAuthorized(self.ctx, .{
            .call_allocator = self.arena,
            .result_allocator = self.arena,
            .call = self.call,
            .authority = .ordinary,
            .session_grants = &.{},
            .advertised_dynamic_tool_names = &.{},
            .agent_settings = .{ .max_tool_result_bytes = self.max_tool_result_bytes },
        }) catch |err| {
            self.err = err;
            return;
        };
    }
};

test "ask_user_question carries a full batch from model arguments through the worker prompt to the model result" {
    const question_answer = @import("../agent/question_answer.zig");
    const question_prompt = @import("../agent/question_prompt.zig");
    const alloc = std.testing.allocator;
    const batch_len = question_answer.max_questions;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var args: std.Io.Writer.Allocating = .init(arena);
    try args.writer.writeAll("{\"questions\":[");
    for (0..batch_len) |question| {
        if (question > 0) try args.writer.writeByte(',');
        try args.writer.print(
            "{{\"question\":\"Batch question {d}?\",\"options\":[{{\"label\":\"Keep {d}\"}},{{\"label\":\"Change {d}\",\"description\":\"Apply the change.\"}}]}}",
            .{ question + 1, question + 1, question + 1 },
        );
    }
    try args.writer.writeAll("]}");

    const tools = [_]tool_dispatch.Tool{test_builtin_tools.ask_user_question};
    var rt = TestRuntime{ .tool_registry = .{ .tools = tools[0..] } };
    // The worker side of the question bridge allocates with `c_allocator`.
    defer {
        rt.worker.deinit(std.heap.c_allocator);
        rt.session.deinit(alloc);
    }
    var execution = FullQuestionBatchExecution{
        .ctx = rt.context(),
        .arena = arena,
        .call = .{ .id = "ask-full-batch", .name = "ask_user_question", .arguments_json = args.written() },
        .max_tool_result_bytes = rt.max_tool_result_bytes,
    };
    const thread = try std.Thread.spawn(.{}, FullQuestionBatchExecution.run, .{&execution});
    var thread_joined = false;
    defer if (!thread_joined) {
        rt.worker.requestStop();
        thread.join();
    };

    // The interactive side receives the whole batch as one prompt.
    var snapshot = try waitForQuestionBridgeSnapshot(&rt.worker);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(usize, batch_len), snapshot.entries.len);
    var prompt: question_prompt.QuestionPrompt = .{};
    defer prompt.deinit(alloc);
    try prompt.syncFrom(alloc, snapshot.entries);

    // Even pages keep their first option and odd pages take the second.
    for (0..batch_len) |page| {
        const projection = prompt.projection().?;
        try std.testing.expectEqual(page, projection.current_index);
        var question_buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(
            try std.mem.print(&question_buf, "Batch question {d}?", .{page + 1}),
            projection.current_entry.?.question,
        );
        const event = try prompt.apply(alloc, .{ .select_ordinal = @intCast(page % 2) });
        if (page + 1 < batch_len) {
            try std.testing.expectEqual(question_prompt.QuestionInputEvent{ .decision = @intCast(page) }, event);
        } else {
            try std.testing.expectEqual(question_prompt.QuestionInputEvent.all_decided, event);
        }
    }
    var labels: [batch_len][]const u8 = undefined;
    for (&labels, prompt.entries.items) |*label, entry| label.* = entry.answer.?;
    try rt.worker.submitQuestionBatchAnswer(std.heap.c_allocator, &labels, null);
    thread.join();
    thread_joined = true;

    if (execution.err) |err| return err;
    const result = execution.result.?;
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    const answers = (try question_answer.decodeJson(arena, result.model_output)).?;
    try std.testing.expectEqual(@as(usize, batch_len), answers.len);
    for (answers, 0..) |pair, page| {
        var question_buf: [32]u8 = undefined;
        var answer_buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(
            try std.mem.print(&question_buf, "Batch question {d}?", .{page + 1}),
            pair.question,
        );
        try std.testing.expectEqualStrings(
            try std.mem.print(&answer_buf, "{s} {d}", .{ if (page % 2 == 0) "Keep" else "Change", page + 1 }),
            pair.answer,
        );
    }
    try std.testing.expect(try rt.worker.snapshotPendingQuestionBatch(alloc) == null);
}

test "ask_user_question execution uses supplied registry entry and interactive host capability" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var registered_ask_question = test_builtin_tools.ask_user_question;
    registered_ask_question.call = registryOwnedAskQuestionCall;
    const tools = [_]tool_dispatch.Tool{registered_ask_question};
    const registry = tool_dispatch.Registry{ .tools = tools[0..] };
    const call = ToolCall{
        .id = "ask-question-registry",
        .name = "ask_user_question",
        .arguments_json = "not-json",
    };

    var rt = TestRuntime{ .tool_registry = registry };
    defer rt.deinit(alloc);
    const result = try executeToolCallAuthorized(rt.context(), .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = call,
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = rt.max_tool_result_bytes },
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqualStrings("registry-owned ask_user_question", result.model_output);

    rt.worker.requestCancel();
    try std.testing.expectError(error.Cancelled, executeToolCallAuthorized(rt.context(), .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = call,
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = rt.max_tool_result_bytes },
    }));
}

test "web_fetch execution uses supplied registry entry" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var registered_web_fetch = test_builtin_tools.web_fetch;
    registered_web_fetch.call = registryOwnedWebFetchCall;
    const tools = [_]tool_dispatch.Tool{registered_web_fetch};
    const registry = tool_dispatch.Registry{ .tools = tools[0..] };
    const call = ToolCall{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    };

    var rt = TestRuntime{ .tool_registry = registry };
    defer rt.deinit(alloc);
    const direct = try executeToolCall(rt.context(), arena, call);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, direct.status);
    try std.testing.expectEqualStrings("registry-owned web_fetch", direct.model_output);
}

test "web_search execution uses supplied registry entry" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var registered_web_search = test_builtin_tools.web_search;
    registered_web_search.call = registryOwnedWebSearchCall;
    const tools = [_]tool_dispatch.Tool{registered_web_search};
    const registry = tool_dispatch.Registry{ .tools = tools[0..] };
    var backend = WebSearchBackendFixture{};
    var rt = TestRuntime{
        .tool_registry = registry,
        .web_search_runtime_ready = true,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
    };
    defer rt.deinit(alloc);

    const result = try executeToolCall(rt.context(), arena, .{
        .id = "web-search-registry",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current news\"}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqualStrings("registry-owned web_search", result.model_output);
    try std.testing.expectEqual(@as(usize, 0), backend.calls);
}

test "terminal exec execution uses supplied registry entry" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var registered_run_command = test_builtin_tools.shell;
    registered_run_command.call = registryOwnedTerminalExecCall;
    const tools = [_]tool_dispatch.Tool{registered_run_command};
    const registry = tool_dispatch.Registry{ .tools = tools[0..] };
    const call = ToolCall{
        .id = "run-command-registry",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf bypassed\",\"timeout_ms\":600000}",
    };

    var rt = TestRuntime{ .tool_registry = registry };
    defer rt.deinit(alloc);
    const ctx = rt.context();
    const command_ctx = try tool_admission.runCommandContext(ctx.admissionInput(), arena, call);
    const result = try executeToolCallAuthorized(ctx, .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = call,
        .authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .configured_rule,
        } } },
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = rt.max_tool_result_bytes },
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqualStrings("registry-owned terminal exec", result.model_output);
}

test "stateful install_skill execution uses its supplied registry entry" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var registered_install_skill = test_builtin_tools.install_skill;
    registered_install_skill.call = registryOwnedInstallSkillCall;

    const tools = [_]tool_dispatch.Tool{registered_install_skill};
    const registry = tool_dispatch.Registry{ .tools = tools[0..] };

    var rt = TestRuntime{ .tool_registry = registry };
    defer rt.deinit(alloc);

    const cases = [_]struct {
        name: []const u8,
        args: []const u8,
        expected: []const u8,
    }{
        .{ .name = "install_skill", .args = "{\"source\":\"/tmp/skills\",\"skill\":\"workflow\"}", .expected = "registry-owned install_skill" },
    };

    for (cases) |case| {
        const result = try executeToolCall(rt.context(), arena, .{
            .id = "stateful",
            .name = case.name,
            .arguments_json = case.args,
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
        try std.testing.expectEqualStrings(case.expected, result.model_output);
    }
}

test "validateToolCallTexts rejects malformed registered input without claiming unknown calls" {
    const alloc = std.testing.allocator;
    var rt = TestRuntime{};
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const invalid = (try validateToolCallTexts(rt.context(), arena, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":1}",
    })).result;
    try std.testing.expectEqualStrings("web_fetch field \"url\" must be a string", invalid.failure);

    try std.testing.expectEqual(tool_contracts.ToolCallValidationResult.not_registered, (try validateToolCallTexts(rt.context(), arena, .{
        .id = "dynamic",
        .name = "dynamic_tool",
        .arguments_json = "{}",
    })).result);
}

test "validateToolCallTexts preserves the registered captured command host" {
    var rt = TestRuntime{ .tool_registry = test_browser_workspace_tools.registry };
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    try std.testing.expect(((try validateToolCallTexts(rt.context(), arena_state.allocator(), .{
        .id = "workspace-terminal",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf ok\"}",
    })).result) == .valid);
}

test "validateToolCallTexts rejects selected MCP arguments through runtime capability" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var fixture = McpFixture.CountingContext{};
    const advertised = [_][]const u8{"mcp_fs_read"};
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&fixture),
        .mcp_validate_tool = McpFixture.validateArguments,
        .advertised_dynamic_tool_names = &advertised,
    };
    defer rt.deinit(alloc);

    const invalid = (try validateToolCallTexts(rt.context(), arena_state.allocator(), .{
        .id = "mcp-invalid",
        .name = "mcp_fs_read",
        .arguments_json = "{\"path\":7}",
    })).result;
    try std.testing.expect(invalid == .failure);
    try std.testing.expectEqualStrings("path must be a string", invalid.failure);

    const valid = (try validateToolCallTexts(rt.context(), arena_state.allocator(), .{
        .id = "mcp-valid",
        .name = "mcp_fs_read",
        .arguments_json = "{\"path\":\"README.md\"}",
    })).result;
    switch (valid) {
        .valid => |witness| try std.testing.expectEqual(
            @as(?u64, 41),
            witness.mcp_runtime_generation,
        ),
        .not_registered, .failure => return error.TestUnexpectedResult,
    }
}

test "checkToolAvailability rejects missing web_search runtime without catalog or network work" {
    const alloc = std.testing.allocator;
    var rt = TestRuntime{};
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const reason = try checkToolAvailability(rt.context(), arena_state.allocator(), .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current news\"}",
    }) orelse return error.TestExpectedEqual;

    try std.testing.expectEqualStrings(tool_dispatch.web_search_unavailable_message, reason);
}

test "validateToolCallTexts rejects invalid private web_search before backend invocation" {
    const alloc = std.testing.allocator;
    var backend = WebSearchBackendFixture{};
    var rt = TestRuntime{
        .web_search_runtime_ready = true,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const invalid = (try validateToolCallTexts(rt.context(), arena_state.allocator(), .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    })).result;

    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", invalid.failure);
    try std.testing.expectEqual(@as(usize, 0), backend.calls);
}

test "executeToolCall invokes injected private web_search backend" {
    const alloc = std.testing.allocator;
    var backend = WebSearchBackendFixture{};
    var rt = TestRuntime{
        .web_search_runtime_ready = true,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current news\"}",
    });

    try std.testing.expectEqual(@as(usize, 1), backend.calls);
    try expectContains(result.model_output, "Web search results for query: current news");
    try std.testing.expectEqual(@as(u32, 2), result.inner_usage.?.web_search_requests);
}

test "valid allowed web_search emits searching query status" {
    const alloc = std.testing.allocator;
    var backend = WebSearchBackendFixture{};
    var progress = WebSearchProgressCapture{};
    var rt = TestRuntime{
        .web_search_runtime_ready = true,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
        .web_search_progress_ctx = @ptrCast(&progress),
        .on_web_search_progress = WebSearchProgressCapture.onProgress,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    _ = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "call_search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current news\"}",
    });

    try std.testing.expectEqual(@as(usize, 1), progress.searching_count);
    try std.testing.expectEqualStrings("call_search", progress.call_id);
    try std.testing.expectEqualStrings("current news", progress.queryView());
}

test "invalid web_search emits no searching status" {
    const alloc = std.testing.allocator;
    var backend = WebSearchBackendFixture{};
    var progress = WebSearchProgressCapture{};
    var rt = TestRuntime{
        .web_search_runtime_ready = true,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
        .web_search_progress_ctx = @ptrCast(&progress),
        .on_web_search_progress = WebSearchProgressCapture.onProgress,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const invalid = (try validateToolCallTexts(rt.context(), arena_state.allocator(), .{
        .id = "call_search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    })).result;

    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", invalid.failure);
    try std.testing.expectEqual(@as(usize, 0), progress.searching_count);
    try std.testing.expectEqual(@as(usize, 0), backend.calls);
}

test "web_search emits found result count status" {
    const alloc = std.testing.allocator;
    var backend = WebSearchBackendFixture{};
    var progress = WebSearchProgressCapture{};
    var rt = TestRuntime{
        .web_search_runtime_ready = true,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
        .web_search_progress_ctx = @ptrCast(&progress),
        .on_web_search_progress = WebSearchProgressCapture.onProgress,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    _ = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "call_search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current news\"}",
    });

    try std.testing.expectEqual(@as(usize, 1), progress.found_count);
    try std.testing.expectEqual(@as(usize, 3), progress.result_count);
}

test "web_search completion includes searches and duration" {
    const alloc = std.testing.allocator;
    var backend = WebSearchBackendFixture{};
    var rt = TestRuntime{
        .web_search_runtime_ready = true,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "call_search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current news\"}",
    });

    const completion = result.web_search_completion orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u32, 2), completion.searches);
    try std.testing.expectEqual(@as(u64, 17), completion.duration_ms);
}

test "web_fetch uses the configured shared runtime" {
    const alloc = std.testing.allocator;
    var fetch_runtime = web_fetch_runtime.Runtime.init(.{ .allocator = alloc });
    defer fetch_runtime.deinit(alloc);
    try fetch_runtime.insert(alloc, .{
        .submitted_url = "https://example.com/file.bin",
        .final_url = "https://example.com/file.bin",
        .status = .ok,
        .mime_type = "application/octet-stream",
        .content_kind = .binary,
    });

    const builtin_tools = @import("../../builtins/tools.zig");
    var rt = TestRuntime{ .tool_registry = builtin_tools.registry, .web_fetch_runtime = &fetch_runtime };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const ctx = rt.context();
    try std.testing.expect(ctx.web_fetch_runtime.? == &fetch_runtime);
    try std.testing.expect(ctx.web_fetch_artifact_store == null);

    const call = ToolCall{ .id = "fetch", .name = "web_fetch", .arguments_json = "{\"url\":\"https://example.com/file.bin\"}" };
    const direct = try executeToolCall(ctx, arena_state.allocator(), call);
    try std.testing.expect(direct.web_fetch_completion.?.cache_hit);
    try std.testing.expectEqualStrings("https://example.com/file.bin", direct.web_fetch_completion.?.url());
}

test "parent web_fetch tool-call metric omits URL and fetched result content" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    var fetch_runtime = web_fetch_runtime.Runtime.init(.{ .allocator = alloc });
    defer fetch_runtime.deinit(alloc);
    try fetch_runtime.insert(alloc, .{
        .submitted_url = "https://example.com/docs",
        .final_url = "https://example.com/docs",
        .status = .ok,
        .mime_type = "text/plain",
        .content_kind = .text,
        .converted_content = "FETCHED_PAGE_SECRET_RAW",
    });

    const builtin_tools = @import("../../builtins/tools.zig");
    var rt = TestRuntime{ .tool_registry = builtin_tools.registry, .web_fetch_runtime = &fetch_runtime };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    });
    try expectContains(result.model_output, "FETCHED_PAGE_SECRET_RAW");

    var buf: [diagnostics.tool_call_ring_capacity]diagnostics.ToolCallMetric = undefined;
    const n = diagnostics.snapshotToolCalls(&buf);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("web_fetch", buf[0].name());
    try std.testing.expectEqual(diagnostics.ToolCallOutcome.succeeded, buf[0].outcome);
    try std.testing.expectEqualStrings("", buf[0].args());
    try std.testing.expectEqualStrings("", buf[0].result());
    try std.testing.expectEqual(@as(u32, 0), buf[0].args_total_bytes);
    try std.testing.expectEqual(@as(u32, 0), buf[0].result_total_bytes);
    try expectNotContains(buf[0].result(), "FETCHED_PAGE_SECRET_RAW");
}

test "a call reads the startup files only when admission resolves it to a user-profile run" {
    const builtin_tools = @import("../../builtins/tools.zig");
    var rt = TestRuntime{ .tool_registry = builtin_tools.registry };
    defer rt.deinit(std.testing.allocator);
    const cases = [_]struct { arguments_json: []const u8, reads: bool }{
        .{ .arguments_json = "{\"action\":\"run\",\"command\":\"ls -d missing .\"}", .reads = true },
        .{ .arguments_json = "{\"action\":\"run\",\"command\":\"ls -d missing .\",\"profile\":\"user\"}", .reads = true },
        .{ .arguments_json = "{\"action\":\"run\",\"command\":\"ls -d missing .\",\"profile\":\"clean\"}", .reads = false },
        // A clean start skips the startup files of any shell.
        .{
            .arguments_json = "{\"action\":\"run\",\"tty\":true,\"command\":\"ls\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/sh\",\"clean_start\":true}}",
            .reads = false,
        },
        // `interact` types into a session, here one that does not exist, and
        // `stop` ends one; neither starts a command.
        .{ .arguments_json = "{\"action\":\"interact\",\"session_id\":\"missing\",\"chars\":\"ls -d /missing; exit 3\\n\"}", .reads = false },
        .{ .arguments_json = "{\"action\":\"stop\",\"session_id\":\"missing\",\"force\":true}", .reads = false },
        // The orchestrator adds the action a call leaves out before the call
        // is stored, so a stored call without one never ran.
        .{ .arguments_json = "{\"command\":\"ls\"}", .reads = false },
        .{ .arguments_json = "not json", .reads = false },
    };
    for (cases) |case| {
        const call: ToolCall = .{ .id = "case", .name = "shell", .arguments_json = case.arguments_json };
        std.testing.expectEqual(case.reads, callReadsStartupFiles(rt.context(), std.testing.allocator, call)) catch |err| {
            std.debug.print("arguments: {s}\n", .{case.arguments_json});
            return err;
        };
    }
    const read: ToolCall = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"missing.txt\"}" };
    try std.testing.expect(!callReadsStartupFiles(rt.context(), std.testing.allocator, read));

    // A tty run reads the snapshot's startup files only in the login shell
    // the snapshot captured; another shell reads its own.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var login_buffer: [4096]u8 = undefined;
    const login = switch (try shell_resolver.environment(arena, shell_resolver.configuredLoginShellInto(&login_buffer), null)) {
        .user => |path| path,
        else => return error.TestUnexpectedResult,
    };
    const other: []const u8 = if (std.mem.endsWith(u8, login, "/zsh")) "/bin/bash" else "/bin/zsh";
    const tty_cases = [_]struct { shell: ?[]const u8, reads: bool }{
        .{ .shell = null, .reads = true },
        .{ .shell = login, .reads = true },
        .{ .shell = other, .reads = false },
    };
    for (tty_cases) |case| {
        const shell_field = if (case.shell) |path|
            try arena.print(",\"shell\":{{\"kind\":\"executable\",\"path\":\"{s}\"}}", .{path})
        else
            "";
        const arguments_json = try arena.print("{{\"action\":\"run\",\"tty\":true,\"command\":\"ls -d missing .\"{s}}}", .{shell_field});
        const call: ToolCall = .{ .id = "tty", .name = "shell", .arguments_json = arguments_json };
        std.testing.expectEqual(case.reads, callReadsStartupFiles(rt.context(), std.testing.allocator, call)) catch |err| {
            std.debug.print("login {s}, arguments: {s}\n", .{ login, arguments_json });
            return err;
        };
    }
    // Two spellings of one file name one shell; a path that does not resolve
    // matches only itself.
    try std.testing.expect(sameShellPath(arena, "/bin/../bin/sh", "/bin/sh"));
    try std.testing.expect(sameShellPath(arena, "/missing/zsh", "/missing/zsh"));
    try std.testing.expect(!sameShellPath(arena, "/missing/zsh", "/missing/../missing/zsh"));
}

test "trace keeps a user-profile run cancelled before it starts as reading no startup files" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    // Set before the call, so the runner stops before it starts a shell.
    var cancel = std.atomic.Value(bool).init(true);
    const builtin_tools = @import("../../builtins/tools.zig");
    var rt = TestRuntime{ .tool_registry = builtin_tools.registry, .cancel_flag = &cancel };
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    // The shell tool reports the cancel as a failed result with no command
    // result; a cancel the runner raises instead ends as an error.
    if (executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "cancelled_run",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"ls -d missing .\"}",
    })) |result| {
        try std.testing.expect(result.cancelled);
        try std.testing.expect(result.command_result_json == null);
    } else |err| try std.testing.expectEqual(error.Cancelled, err);
    var kept: [1]diagnostics.FailedToolCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.snapshotFailedToolCalls(&kept));
    try std.testing.expectEqualStrings("cancelled_run", kept[0].callId());
    try std.testing.expect(kept[0].outcome != .succeeded and kept[0].outcome != .command_failed);
    // The trace writes `redefined` only for a call marked as reading them.
    try std.testing.expect(!kept[0].reads_startup_files);
}

test "the startup-file check of a failed run leaves nothing in the call's allocator" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var rt = TestRuntime{};
    defer rt.deinit(std.testing.allocator);
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const result_arena = result_arena_state.allocator();
    const ctx = rt.context();
    const call: ToolCall = .{ .id = "failed_run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"ls -d missing .\"}" };
    const command_ctx = try tool_admission.runCommandContext(ctx.admissionInput(), result_arena, call);
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    // The agent loop passes its turn's arena as a shell call's allocator.
    const result = try executeToolCallAuthorized(ctx, .{
        .call_allocator = turn.allocator(),
        .result_allocator = result_arena,
        .call = call,
        .authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .configured_rule,
        } } },
        .session_grants = ctx.session_grants,
        .advertised_dynamic_tool_names = ctx.advertised_dynamic_tool_names,
        .agent_settings = ctx.agent_settings,
    });
    defer if (result.command_replay_capture) |capture| capture.abort(result_arena);
    // The command ran and failed, so the check ran and found the user profile.
    try std.testing.expect(result.command_result_json != null);
    var kept: [1]diagnostics.FailedToolCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.snapshotFailedToolCalls(&kept));
    try std.testing.expect(kept[0].reads_startup_files);
    try std.testing.expectEqual(@as(usize, 0), turn.requested_bytes);
}

test "tool-call metrics retain caller identity across returned results" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "note.txt", "caller attribution");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const callers = [_]?u64{ null, 3, 7, null };
    for (callers, 0..) |caller, index| {
        var ctx = rt.context();
        ctx.lifecycle_scope = .{ .kind = if (caller == null) .interactive else .subagent, .workspace_root = root, .subagent_id = caller };
        const result = try executeToolCall(ctx, arena.allocator(), .{
            .id = "attribution",
            .name = if (index == 2) "unknown_tool" else "read_file",
            .arguments_json = "{\"path\":\"note.txt\"}",
        });
        try std.testing.expectEqual(if (index == 2) tool_contracts.ToolExecutionStatus.failure else .success, result.status);
    }
    var metrics: [4]diagnostics.ToolCallMetric = undefined;
    try std.testing.expectEqual(@as(usize, 4), diagnostics.snapshotToolCalls(&metrics));
    for (metrics, callers, 0..) |metric, caller, index| {
        try std.testing.expectEqual(caller orelse 0, metric.subagent_id);
        try std.testing.expectEqual(if (index == 2) diagnostics.ToolCallOutcome.tool_failed else .succeeded, metric.outcome);
    }
}

test "non-web_fetch tool-call metrics retain bounded args and result" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    diagnostics.recordToolCallResult(.{
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
        .model_output = "<path>README.md</path>\n<content>\n# fx\nnormal result\n</content>",
        .outcome = .succeeded,
        .started_at_ms = 1000,
    });

    var buf: [diagnostics.tool_call_ring_capacity]diagnostics.ToolCallMetric = undefined;
    const n = diagnostics.snapshotToolCalls(&buf);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("read_file", buf[0].name());
    try expectContains(buf[0].args(), "README.md");
    try expectContains(buf[0].result(), "# fx");
    try expectContains(buf[0].result(), "normal result");
}

test "request tool permission keeps safe defaults while local writes bypass review" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{
        .workspace_root = root,
        .permission_mode = .auto,
        .interactive = false,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "1",
        .name = "write_file",
        .arguments_json = "{\"path\":\"fx-permission-test.txt\",\"content\":\"hello\"}",
    }, .auto, &.{})).decision);

    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "1",
        .name = "glob_files",
        .arguments_json = "{\"pattern\":\"*\"}",
    }, .ask, &.{})).decision);

    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "1",
        .name = "ask_user_question",
        .arguments_json = "{}",
    }, .ask, &.{})).decision);
}

test "run_command default user profile requires configured or reviewed shell authority" {
    const alloc = std.testing.allocator;
    var reviewer = TestAutoReview{};
    var rt = TestRuntime{
        .workspace_root = "/tmp/workspace",
        .interactive = false,
        .auto_classifier = reviewer.classifier(),
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const direct = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "direct",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    }, .ask, &.{}));
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, direct.decision);
    try std.testing.expect(direct.execution_authority == null);

    const blocked = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "blocked",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch blocked.txt\"}",
    }, .ask, &.{}));
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, blocked.decision);
    try std.testing.expect(blocked.execution_authority == null);

    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("touch *"), .action = .allow },
    };
    rt.permission_rules = .{ .rules = &rules };
    const configured = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "configured",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    }, .ask, &.{}));
    switch ((configured.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(command_admission.ShellAuthorizationSource.configured_rule, authority.source),
    }
    try std.testing.expectEqual(@as(usize, 0), reviewer.calls);

    rt.permission_rules = .{};
    const automatic = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "automatic",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch automatic.txt\"}",
    }, .auto, &.{}));
    switch ((automatic.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(command_admission.ShellAuthorizationSource.auto_classifier, authority.source),
    }
    try std.testing.expectEqual(@as(usize, 1), reviewer.calls);
    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.Action).command,
        reviewer.action_tag.?,
    );
    try std.testing.expectEqualStrings("touch automatic.txt", reviewer.exact_command.?);
}

test "tool context projects immutable session permission state into admission" {
    const alloc = std.testing.allocator;
    var rt = TestRuntime{ .workspace_root = "/tmp/workspace", .interactive = false };
    defer rt.deinit(alloc);
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .allow,
    }};
    rt.permission_rules = .{ .rules = &rules };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = ToolCall{
        .id = "runtime-session-deny",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    };
    const key = try tool_admission.permissionStateKeyForCall(
        rt.context().admissionInput(),
        arena,
        call,
    );
    try std.testing.expectEqual(
        session_permission_state.ApplyStatus.applied,
        try rt.session.applyPermissionEvent(alloc, .{ .set = .{
            .key = key,
            .display_identity = "touch configured.txt",
            .decision = .deny,
            .expected_generation = null,
        } }),
    );

    const outcome = try tool_admission.requestPermissionOutcome(
        rt.context().admissionInput(),
        arena,
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
    try std.testing.expect(outcome.execution_authority == null);
}

test "local file mutations bypass review while external mutations use exact review" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/x");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var reviewer = TestAutoReview{};
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .auto,
        .interactive = false,
        .auto_classifier = reviewer.classifier(),
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const targets = [_][]const u8{
        try std.Io.Dir.path.join(arena, &.{ workspace, "approved-local.txt" }),
        try std.Io.Dir.path.join(arena, &.{ external, "approved-external.txt" }),
    };
    for (targets, 0..) |target, index| {
        const args = try arena.print(
            "{{\"path\":\"{s}\",\"content\":\"alpha\\nbeta\\n\"}}",
            .{target},
        );
        const call: ToolCall = .{
            .id = if (index == 0) "approved-local-write" else "approved-external-write",
            .name = "write_file",
            .arguments_json = args,
        };
        const outcome = try tool_admission.requestPermissionOutcome(
            rt.context().admissionInput(),
            arena,
            call,
            .auto,
            &.{},
        );
        try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
        const authority = switch (outcome.execution_authority orelse
            return error.TestExpectedEqual) {
            .file_mutation => |value| value,
            else => return error.UnexpectedExecutionAuthority,
        };
        const prepared = authority.prepared orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(usize, 2), prepared.review.additions);
        try std.testing.expectEqual(@as(usize, 0), prepared.review.deletions);
        try std.testing.expectEqual(@as(usize, 0), reviewer.calls);
        try std.testing.expect(rt.worker.pending_permission_request_shared == null);
        try std.testing.expect(!absolutePathExists(target));
    }
}

test "main file mutation producer rejects wildcard-bearing grant roots before prompt publication" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");
    const Scope = enum { workspace, external };

    for ([_]u8{ '*', '?' }) |wildcard| {
        for ([_]Scope{ .workspace, .external }) |scope| {
            const prefix = if (scope == .workspace) "workspace" else "external";
            const dir_name = try arena.print(
                "{s}{c}literal",
                .{ prefix, wildcard },
            );
            try tmp.dir.createDirPath(io_mod.getIo(), dir_name);
            const literal_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, dir_name);
            const edit_path = try std.Io.Dir.path.join(arena, &.{ dir_name, "edit.txt" });
            {
                var file = try tmp.dir.createFile(
                    io_mod.getIo(),
                    edit_path,
                    .{ .truncate = true },
                );
                defer file.close(io_mod.getIo());
                try file.writeStreamingAll(io_mod.getIo(), "before\n");
            }

            for ([_]file_mutation_contract.Kind{ .write, .edit }) |kind| {
                const basename = if (kind == .write) "write.txt" else "edit.txt";
                const target_path = try std.Io.Dir.path.join(
                    arena,
                    &.{ literal_root, basename },
                );
                const preflight = try tool_admission.preflightFileMutation(
                    arena,
                    .{
                        .id = "wildcard-main",
                        .name = if (kind == .write) "write_file" else "edit_file",
                        .arguments_json = try testFileMutationArgs(
                            arena,
                            kind,
                            target_path,
                        ),
                    },
                    .{
                        .tool_registry = test_tool_registry,
                        .workspace_root = if (scope == .workspace)
                            literal_root
                        else
                            workspace,
                        .permission_rules = .{},
                        .permission_mode = .ask,
                        .can_prompt = true,
                    },
                );
                switch (preflight) {
                    .tool_failure => |reason| try std.testing.expectEqualStrings(
                        "file mutation permission scope could not be represented safely",
                        reason,
                    ),
                    else => return error.TestExpectedToolFailure,
                }
            }
        }
    }
}

test "main file mutation prompts project producer-backed workspace and external scopes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "workspace/edit.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "before\n");
    }
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "external/edit.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "before\n");
    }
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "workspace/max-edit.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "before\n");
    }

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace_write = try std.Io.Dir.path.join(
        arena,
        &.{ workspace, "write.txt" },
    );
    const workspace_edit = try std.Io.Dir.path.join(
        arena,
        &.{ workspace, "edit.txt" },
    );
    const external_write = try std.Io.Dir.path.join(
        arena,
        &.{ external, "write.txt" },
    );
    const external_edit = try std.Io.Dir.path.join(
        arena,
        &.{ external, "edit.txt" },
    );
    const max_write_path = try testMaxAdmittedLexicalPath(
        arena,
        "max-write.txt",
    );
    const max_edit_path = try testMaxAdmittedLexicalPath(
        arena,
        "max-edit.txt",
    );
    try std.testing.expectEqual(
        std.Io.Dir.max_path_bytes,
        max_write_path.len,
    );
    try std.testing.expectEqual(
        std.Io.Dir.max_path_bytes,
        max_edit_path.len,
    );
    const workspace_pattern = try arena.print(
        "{s}/**",
        .{workspace},
    );
    const external_pattern = try arena.print(
        "{s}/**",
        .{external},
    );

    const cases = [_]struct {
        call: ToolCall,
        kind: file_mutation_contract.Kind,
        external_scope: ?[]const u8,
        grant_target: []const u8,
        basename: []const u8,
    }{
        .{
            .call = .{
                .id = "workspace-write",
                .name = "write_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .write,
                    workspace_write,
                ),
            },
            .kind = .write,
            .external_scope = null,
            .grant_target = workspace_pattern,
            .basename = "write.txt",
        },
        .{
            .call = .{
                .id = "workspace-edit",
                .name = "edit_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .edit,
                    workspace_edit,
                ),
            },
            .kind = .edit,
            .external_scope = null,
            .grant_target = workspace_pattern,
            .basename = "edit.txt",
        },
        .{
            .call = .{
                .id = "external-write",
                .name = "write_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .write,
                    external_write,
                ),
            },
            .kind = .write,
            .external_scope = external,
            .grant_target = external_pattern,
            .basename = "write.txt",
        },
        .{
            .call = .{
                .id = "external-edit",
                .name = "edit_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .edit,
                    external_edit,
                ),
            },
            .kind = .edit,
            .external_scope = external,
            .grant_target = external_pattern,
            .basename = "edit.txt",
        },
        .{
            .call = .{
                .id = "max-workspace-write",
                .name = "write_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .write,
                    max_write_path,
                ),
            },
            .kind = .write,
            .external_scope = null,
            .grant_target = workspace_pattern,
            .basename = "max-write.txt",
        },
        .{
            .call = .{
                .id = "max-workspace-edit",
                .name = "edit_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .edit,
                    max_edit_path,
                ),
            },
            .kind = .edit,
            .external_scope = null,
            .grant_target = workspace_pattern,
            .basename = "max-edit.txt",
        },
    };

    for (cases) |case| {
        var rt = TestRuntime{
            .workspace_root = workspace,
            .permission_mode = .ask,
        };
        defer rt.deinit(alloc);
        rt.worker.worker_processing = true;

        var state: FilePermissionThreadState = .{
            .expected_grant_target = case.grant_target,
            .expected_workspace_offer = case.external_scope == null,
        };
        const thread = try std.Thread.spawn(
            .{},
            runFilePermissionOutcome,
            .{ &state, rt.context(), case.call, PermissionMode.ask },
        );
        var thread_joined = false;
        defer if (!thread_joined) {
            rt.worker.requestShutdown();
            thread.join();
        };

        const request_id = try waitForPermissionPrompt(
            &rt.worker,
            "file_mutation",
        );
        var snapshot = try rt.worker.snapshotState(alloc);
        defer snapshot.deinit(alloc);
        const request = snapshot.pending_permission_request orelse
            return error.TestExpectedEqual;
        const file_request = request.file orelse
            return error.TestExpectedEqual;
        try std.testing.expectEqualStrings("file_mutation", request.label);
        try std.testing.expectEqual(case.kind, file_request.kind);
        try std.testing.expectEqual(
            file_mutation_contract.FileApprovalIntent.mutation,
            file_request.intent,
        );
        if (case.external_scope) |expected_root| {
            switch (file_request.scope) {
                .workspace_files => return error.TestExpectedExternalScope,
                .external_tree => |root| try std.testing.expectEqualStrings(
                    expected_root,
                    root,
                ),
            }
        } else {
            try std.testing.expect(file_request.scope == .workspace_files);
        }
        try std.testing.expect(
            std.mem.find(u8, request.label, file_request.preview.path) == null,
        );
        try std.testing.expectEqualStrings(
            case.basename,
            file_request.preview.path[file_request.preview.path_basename_start..],
        );

        try std.testing.expectEqual(
            worker_runtime.PermissionSubmissionResult.accepted,
            rt.worker.submitPermissionResponse(
                request_id,
                permission_request.OwnedPermissionResponse.init(std.testing.allocator, .once, null),
            ),
        );
        thread.join();
        thread_joined = true;
        try std.testing.expect(state.err == null);
        try std.testing.expect(state.file_authority);
        try std.testing.expect(state.prepared);
        try std.testing.expect(state.frozen_offer_matches);
    }
}

test "file mutation lifecycle decodes each call at most once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "workspace/same.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "same\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    var call_arena_live = true;
    defer if (call_arena_live) call_arena_state.deinit();
    const call_arena = call_arena_state.allocator();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const result_arena = result_arena_state.allocator();

    var deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .deny,
    }};
    const prompted_target = try std.Io.Dir.path.join(
        call_arena,
        &.{ external, "prompted.txt" },
    );
    const prompted_args = try call_arena.print(
        "{{\"path\":\"{s}\",\"content\":\"prompted\"}}",
        .{prompted_target},
    );
    const PreflightTag = std.meta.Tag(tool_admission.FileMutationPreflight);
    const cases = [_]struct {
        call: ToolCall,
        rules: types.PermissionRuleSet = .{},
        can_prompt: bool = false,
        expected: PreflightTag,
    }{
        .{
            .call = .{ .id = "malformed", .name = "write_file", .arguments_json = "{" },
            .expected = .tool_failure,
        },
        .{
            .call = .{
                .id = "denied",
                .name = "write_file",
                .arguments_json = "{\"path\":\"denied.txt\",\"content\":\"blocked\"}",
            },
            .rules = .{ .rules = &deny_rules },
            .expected = .policy_denied,
        },
        .{
            .call = .{
                .id = "prompted",
                .name = "write_file",
                .arguments_json = prompted_args,
            },
            .can_prompt = true,
            .expected = .prompt,
        },
        .{
            .call = .{
                .id = "no-op",
                .name = "write_file",
                .arguments_json = "{\"path\":\"same.txt\",\"content\":\"same\\n\"}",
            },
            .expected = .allowed,
        },
        .{
            .call = .{
                .id = "allowed",
                .name = "write_file",
                .arguments_json = "{\"path\":\"allowed.txt\",\"content\":\"allowed\"}",
            },
            .expected = .permission_required,
        },
    };
    for (cases) |case| {
        const outcome = try tool_admission.preflightFileMutation(call_arena, case.call, .{
            .tool_registry = test_tool_registry,
            .workspace_root = workspace,
            .permission_rules = case.rules,
            .permission_mode = .auto,
            .can_prompt = case.can_prompt,
        });
        try std.testing.expectEqual(case.expected, std.meta.activeTag(outcome));
    }
    try std.testing.expect(!absolutePathExists(prompted_target));

    const committed_call: ToolCall = .{
        .id = "committed",
        .name = "write_file",
        .arguments_json = "{\"path\":\"committed.txt\",\"content\":\"committed\\n\"}",
    };
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};
    const committed_authorization = switch (try tool_admission.preflightFileMutation(
        call_arena,
        committed_call,
        .{
            .tool_registry = test_tool_registry,
            .workspace_root = workspace,
            .permission_rules = .{ .rules = &allow_rules },
            .permission_mode = .auto,
            .can_prompt = false,
        },
    )) {
        .allowed => |authorization| authorization,
        else => return error.TestExpectedAllowed,
    };

    var cancel_flag = std.atomic.Value(bool).init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .auto,
        .cancel_flag = &cancel_flag,
    };
    defer rt.deinit(alloc);
    const applied = try executeToolCallAuthorized(rt.context(), .{
        .call_allocator = call_arena,
        .result_allocator = result_arena,
        .call = committed_call,
        .authority = .{ .file_mutation = committed_authorization },
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = 64 * 1024 },
    });
    try std.testing.expectEqual(
        tool_contracts.ToolExecutionStatus.success,
        applied.status,
    );
    try std.testing.expect(applied.committed_file_handoff != null);
    try std.testing.expect(applied.tool_result_memory_prepared);
    try std.testing.expect(applied.tool_result_memory != null);
    call_arena_state.deinit();
    call_arena_live = false;
    try std.testing.expectEqualStrings(
        "wrote committed.txt (10 bytes)",
        applied.model_output,
    );
    try std.testing.expectEqualStrings(
        "committed.txt",
        applied.committed_file_handoff.?.preview.path,
    );
    var committed_file = try tmp.dir.openFile(
        io_mod.getIo(),
        "workspace/committed.txt",
        .{},
    );
    defer committed_file.close(io_mod.getIo());
    const committed_content = try io_mod.readFileToEnd(
        result_arena,
        &committed_file,
        64,
    );
    try std.testing.expectEqualStrings("committed\n", committed_content);
}

test "file mutation preflight separates edit approval from equality disclosure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "workspace/same.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "same\n");
    }
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "external/private.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "private\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const private_target = try std.Io.Dir.path.join(
        arena,
        &.{ external, "private.txt" },
    );
    const private_pattern = try arena.print(
        "{s}/**",
        .{external},
    );
    var equality_rules = [_]types.PermissionRule{
        .{
            .permission = @constCast("read"),
            .pattern = private_pattern,
            .action = .deny,
        },
        .{
            .permission = @constCast("edit"),
            .pattern = private_pattern,
            .action = .allow,
        },
    };
    const private_noop_args = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"private\\n\"}}",
        .{private_target},
    );
    const private_changed_args = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"changed\\n\"}}",
        .{private_target},
    );
    const PreflightTag = std.meta.Tag(tool_admission.FileMutationPreflight);
    const cases = [_]struct {
        call: ToolCall,
        rules: types.PermissionRuleSet = .{},
        permission_mode: PermissionMode,
        can_prompt: bool,
        expected: PreflightTag,
    }{
        .{
            .call = .{
                .id = "authorized-no-op",
                .name = "write_file",
                .arguments_json = "{\"path\":\"same.txt\",\"content\":\"same\\n\"}",
            },
            .permission_mode = .ask,
            .can_prompt = true,
            .expected = .allowed,
        },
        .{
            .call = .{
                .id = "read-denied-no-op",
                .name = "write_file",
                .arguments_json = private_noop_args,
            },
            .rules = .{ .rules = &equality_rules },
            .permission_mode = .auto,
            .can_prompt = true,
            .expected = .prompt,
        },
        .{
            .call = .{
                .id = "read-denied-no-op-noninteractive",
                .name = "write_file",
                .arguments_json = private_noop_args,
            },
            .rules = .{ .rules = &equality_rules },
            .permission_mode = .auto,
            .can_prompt = false,
            .expected = .permission_required,
        },
        .{
            .call = .{
                .id = "read-denied-changed",
                .name = "write_file",
                .arguments_json = private_changed_args,
            },
            .rules = .{ .rules = &equality_rules },
            .permission_mode = .auto,
            .can_prompt = false,
            .expected = .allowed,
        },
    };

    for (cases) |case| {
        const outcome = try tool_admission.preflightFileMutation(arena, case.call, .{
            .tool_registry = test_tool_registry,
            .workspace_root = workspace,
            .permission_rules = case.rules,
            .permission_mode = case.permission_mode,
            .can_prompt = case.can_prompt,
        });
        try std.testing.expectEqual(case.expected, std.meta.activeTag(outcome));
        const authorization = switch (outcome) {
            .allowed => |value| value,
            .prompt => |value| value,
            .permission_required => |value| value,
            .policy_denied, .tool_failure => return error.TestExpectedAuthorization,
        };
        try std.testing.expect(authorization.prepared != null);
    }
}

test "disabled automatic reviewer returns a recoverable denial without a human prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var rt = TestRuntime{ .workspace_root = root, .interactive = false };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target = try std.Io.Dir.path.join(arena, &.{ external, "created.txt" });
    {
        var existing = try tmp.dir.createFile(
            io_mod.getIo(),
            "external/created.txt",
            .{ .truncate = true },
        );
        defer existing.close(io_mod.getIo());
        try existing.writeStreamingAll(io_mod.getIo(), "before");
    }
    const args = try arena.print("{{\"path\":\"{s}\",\"content\":\"hello\"}}", .{target});

    const outcome = try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "external-write",
        .name = "write_file",
        .arguments_json = args,
    }, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, outcome.denial_reason.?);
    try std.testing.expect(outcome.requirement == null);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expect(outcome.auto_review_result == null);
    try std.testing.expect(rt.worker.pending_permission_request_shared == null);
}

test "web_fetch permits valid public hosts by default" {
    var rt = TestRuntime{ .workspace_root = "/tmp/workspace", .permission_mode = .auto, .interactive = false };
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://docs.vercel.com/frameworks/nextjs\"}",
    }, .auto, &.{})).decision);
}

test "web_fetch exact session grant authorizes only matching canonical domain" {
    var rt = TestRuntime{ .workspace_root = "/tmp/workspace", .permission_mode = .auto, .interactive = false };
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const grants = [_]PermissionGrant{
        .{ .tool_name = @constCast("web_fetch"), .target_path = @constCast("domain:example.com"), .shell_epoch = 0 },
    };
    var ask_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com"), .action = .ask },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.org"), .action = .ask },
    };
    rt.permission_rules = .{ .rules = &ask_rules };

    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    }, .auto, &grants)).decision);

    try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "fetch_other",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.org/docs\"}",
    }, .auto, &grants)).decision);
}

test "request tool permission honors configured deny and allow rules" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/src");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "workspace/src/app.zig", .{ .truncate = true });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "pub fn main() void {}\n");
    }
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{
        .workspace_root = root,
        .permission_mode = .auto,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var deny_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("grep"), .pattern = @constCast("src"), .action = .deny },
    };
    rt.permission_rules = .{ .rules = &deny_rules };
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "1",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"TODO\",\"path\":\"src\"}",
    }, .ask, &.{})).decision);

    var allow_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("*"), .pattern = @constCast("*"), .action = .ask },
        .{ .permission = @constCast("read"), .pattern = @constCast("src/app.zig"), .action = .allow },
    };
    rt.permission_rules = .{ .rules = &allow_rules };
    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/app.zig\"}",
    }, .ask, &.{})).decision);
}

test "executeToolCall rejects overlong glob pattern with failure status" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    const pattern = try alloc.alloc(u8, glob_pattern.max_pattern_bytes + 1);
    defer alloc.free(pattern);
    @memset(pattern, 'a');

    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try arena.print("{{\"pattern\":\"{s}\"}}", .{pattern});

    const result = try executeToolCall(rt.context(), arena, .{
        .id = "glob",
        .name = "glob_files",
        .arguments_json = args,
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    const expected = try arena.print("glob_files field \"pattern\" must be at most {d} bytes", .{glob_pattern.max_pattern_bytes});
    try std.testing.expectEqualStrings(expected, result.model_output);
}

test "executeToolCall glob_files finds match beyond former traversal cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var i: usize = 0;
    while (i < 2050) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.mem.print(&name_buf, "workspace/many/file-{d:0>4}.txt", .{i});
        try writeTestFile(tmp.dir, name, "not here\n");
    }
    try writeTestFile(tmp.dir, "workspace/zzzz/target.zig", "target\n");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "glob",
        .name = "glob_files",
        .arguments_json = "{\"pattern\":\"**/*.zig\"}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "zzzz/target.zig");
    try std.testing.expect(std.mem.find(u8, result.model_output, "traversal cap") == null);
}

test "executeToolCall carries authoritative read coverage metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeTestFile(tmp.dir, "workspace/notes.txt", "one\ntwo\n");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full = try executeToolCall(rt.context(), arena, .{
        .id = "full",
        .name = "read_file",
        .arguments_json = "{\"path\":\"notes.txt\"}",
    });
    try std.testing.expect(
        full.tool_result_memory.?.model_view_covers_full_file.?,
    );

    const partial = try executeToolCall(rt.context(), arena, .{
        .id = "partial",
        .name = "read_file",
        .arguments_json = "{\"path\":\"notes.txt\",\"start_line\":2,\"line_count\":1}",
    });
    try std.testing.expect(
        !partial.tool_result_memory.?.model_view_covers_full_file.?,
    );
}

test "executeToolCall traces non-text grep skips in normal runtime" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "workspace/binaryish/blob.bin", "binary\x00needle\x01\n");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "grep",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"needle\",\"path\":\"binaryish\"}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqualStrings("[grep] no matches for needle\n", result.model_output);

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try expectContains(trace, "grep_files skipped non-text file path=");
    try expectContains(trace, "binaryish/blob.bin");
}

test "executeToolCall searches large files in normal runtime" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeLargeTestFile(tmp.dir, "workspace/oversized/huge.txt", "needle hidden\n", 260 * 1024);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "grep",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"needle\",\"path\":\"oversized\"}",
    });

    // A 260 KiB file, its second line one long run, is searched in full.
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\n - oversized/huge.txt:1: needle hidden\n", result.model_output);

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "grep_files skipped") == null);
}

test "executeToolCall returns failure status for missing grep path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "grep",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"needle\",\"path\":\"missing/nope.txt\"}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "Unable to resolve grep search root: missing/nope.txt (FileNotFound)");
}

test "executeToolCall returns friendly failure for missing read_file path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"missing/nope.txt\"}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expect(!result.finish_turn);
    try expectToolErrorField(result.model_output, "type", "tool_execution_failed");
    try expectToolErrorField(result.model_output, "tool_name", "read_file");
    try expectToolErrorDetailString(result.model_output, "field", "path");
    try expectToolErrorDetailString(result.model_output, "path", "missing/nope.txt");
    try expectToolErrorDetailString(result.model_output, "error", "FileNotFound");
    try expectContains(result.model_output, "glob_files");
    try expectNotContains(result.model_output, "Tool read_file failed: FileNotFound");
}

test "executeToolCall preserves explicit ignored directory grep roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "workspace/node_modules/pkg/index.js", "needle module\n");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{ .workspace_root = root };
    rt.ignored_list_entries = &.{"node_modules"};
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "grep",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"needle\",\"path\":\"node_modules\"}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "node_modules/pkg/index.js:1: needle module");
}

test "effective command timeout uses the earlier remaining budget" {
    try std.testing.expectEqual(
        EffectiveCommandTimeout{ .timeout_ms = 5000, .started_ms = 700 },
        try effectiveCommandTimeout(5000, null, null, 700),
    );
    try std.testing.expectEqual(
        EffectiveCommandTimeout{ .timeout_ms = 700, .started_ms = 400 },
        try effectiveCommandTimeout(5000, 1000, 100, 400),
    );
    try std.testing.expectEqual(
        EffectiveCommandTimeout{ .timeout_ms = 100, .started_ms = 400 },
        try effectiveCommandTimeout(100, 5000, 100, 400),
    );
    try std.testing.expectEqual(
        EffectiveCommandTimeout{ .timeout_ms = 0, .started_ms = 1200 },
        try effectiveCommandTimeout(5000, 1000, 100, 1200),
    );
}

test "command replay policy is decided once from typed execution context" {
    const Case = struct {
        environment: command_environment.Environment,
        has_replay_capability: bool,
        interactive: bool,
        continued: ?command_replay_store.CapturePolicy = null,
        expected: ?command_replay_store.CapturePolicy,
    };
    const cases = [_]Case{
        .{
            .environment = .{ .clean = "/bin/zsh" },
            .has_replay_capability = true,
            .interactive = false,
            .expected = .required,
        },
        .{
            .environment = .{ .user = "/bin/zsh" },
            .has_replay_capability = false,
            .interactive = true,
            .expected = .best_effort,
        },
        .{
            .environment = .{ .clean = "/bin/zsh" },
            .has_replay_capability = false,
            .interactive = false,
            .expected = null,
        },
        .{
            .environment = .legacy,
            .has_replay_capability = true,
            .interactive = false,
            .expected = .best_effort,
        },
        .{
            .environment = .workspace_clean,
            .has_replay_capability = true,
            .interactive = true,
            .expected = null,
        },
        .{
            .environment = .{ .clean = "/bin/zsh" },
            .has_replay_capability = true,
            .interactive = false,
            .continued = .best_effort,
            .expected = .best_effort,
        },
    };

    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected,
            commandReplayPolicy(
                case.environment,
                case.has_replay_capability,
                case.interactive,
                case.continued,
            ),
        );
    }
}

test "terminal exec request timeout reaches execution without an ambient timeout" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var rt = TestRuntime{};
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = try executeTestRunCommand(rt.context(), arena, .{
        .id = "request-timeout",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 1\",\"profile\":\"clean\",\"timeout_ms\":25}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "timeout=true\n");
    try expectContains(result.model_output, "timeout_ms=25\n");
    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultBool(structured, "timed_out", true);
}

test "saved noninteractive terminal exec captures replay by capability" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var rt = TestRuntime{
        .interactive = false,
        .session_child_capability = &capability,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "saved-noninteractive",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf replay\",\"profile\":\"clean\",\"timeout_ms\":600000}",
    });
    defer if (result.command_replay_capture) |capture| {
        capture.abort(arena_state.allocator());
    };

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqual(
        command_replay_store.CapturePolicy.required,
        result.command_replay_capture.?.policy(),
    );
}

test "registered read_tool_result restores an omitted stored-result suffix" {
    const result_store = @import("../session/result_store.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "integration-call",
        "web_fetch",
        "integration suffix needle",
    );
    defer alloc.free(handle);
    try std.testing.expect(std.mem.endsWith(u8, handle, ".txt"));
    const suffixless_handle = handle[0 .. handle.len - ".txt".len];

    var rt = TestRuntime{ .session_child_capability = &capability };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const arguments_json = try arena.print(
        "{{\"handle\":\"{s}\",\"query\":\"suffix needle\"}}",
        .{suffixless_handle},
    );

    const result = try executeToolCall(rt.context(), arena, .{
        .id = "suffixless-result-read",
        .name = "read_tool_result",
        .arguments_json = arguments_json,
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "integration suffix needle");
    try expectContains(result.model_output, handle);
}

test "the decline mark uses the surface's user turn, and the worker's active turn only when there is none" {
    var rt = TestRuntime{ .session_id = "session-main", .user_turn_id = 9 };
    rt.worker.active_turn_id = 7;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(@as(u64, 9), typedDispatchContext(rt.context(), arena).remote_setup.turn_id);
    rt.user_turn_id = 0;
    try std.testing.expectEqual(@as(u64, 7), typedDispatchContext(rt.context(), arena).remote_setup.turn_id);
}

test "a main call with no saved session still has a session key, so its declines hold in the process" {
    var rt = TestRuntime{};
    rt.worker.active_turn_id = 3;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const main_call = typedDispatchContext(rt.context(), arena).remote_setup;
    try std.testing.expect(main_call.allowed);
    try std.testing.expect(main_call.session_key != null);
}

test "typedDispatchContext copies the remote setup values: the flag, the session key and the active turn" {
    var rt = TestRuntime{ .session_id = "session-main" };
    rt.worker.active_turn_id = 7;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const main_call = typedDispatchContext(rt.context(), arena).remote_setup;
    try std.testing.expect(main_call.allowed);
    try std.testing.expectEqualStrings("session-main", main_call.session_key.?);
    try std.testing.expectEqual(@as(u64, 7), main_call.turn_id);

    var sub_context = rt.context();
    sub_context.remote_setup_allowed = false;
    const sub_call = typedDispatchContext(sub_context, arena).remote_setup;
    try std.testing.expect(!sub_call.allowed);
    try std.testing.expect(sub_call.session_key == null);
    try std.testing.expectEqual(@as(u64, 7), sub_call.turn_id);
}

test "no-save terminal exec publishes one readable ephemeral replay" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const runtime_execution_memory = @import("../agent/runtime/execution_memory.zig");
    const read_tool_result = @import("../../tools/session/read_tool_result.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = command_replay_store.EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var rt = TestRuntime{
        .interactive = false,
        .ephemeral_command_replay = &store,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool_call = ToolCall{
        .id = "no-save-replay",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf ephemeral-needle\",\"profile\":\"clean\",\"timeout_ms\":600000}",
    };

    const result = try executeTestRunCommand(rt.context(), arena, tool_call);
    const capture = result.command_replay_capture orelse return error.TestExpectedReplay;
    var handed_off = false;
    defer if (!handed_off) capture.discard(arena);
    var cancel = std.atomic.Value(bool).init(false);
    var prepared = try runtime_execution_memory.prepareCapturedToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .ephemeral_command_replay = &store,
        },
        tool_result_limits.default_max_tool_result_bytes,
        tool_call,
        result.model_output,
        capture,
    );
    try std.testing.expect(prepared.memory.output_handle == null);
    try runtime_execution_memory.finalizeCommandReplay(
        arena,
        tool_call,
        &prepared,
        null,
        capture,
    );
    const replay = prepared.memory.command_output_replay orelse
        return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expect(std.mem.find(u8, prepared.model_output, descriptor.handle) != null);
    const read_arguments = try arena.print(
        "{{\"handle\":\"{s}\",\"start_byte\":1,\"byte_count\":4096}}",
        .{descriptor.handle},
    );
    const read_ctx = tool_dispatch.DispatchContext{
        .allocator = arena,
        .ephemeral_command_replay = &store,
    };
    const decoded = try read_tool_result.decode(read_ctx, read_arguments);
    const read_input = switch (decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer read_input.deinit(arena);
    const read_result = try read_tool_result.call(read_ctx, read_input);
    defer read_result.deinit(arena);
    switch (read_result) {
        .rich => return error.TestUnexpectedRichResult,
        .success => |page| try expectContains(page, "ephemeral-needle"),
        .failure => return error.TestExpectedReplay,
    }
    capture.releaseRetained(arena);
    handed_off = true;

    var inspect_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), temp_path, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer inspect_dir.close(io_mod.getIo());
    var entries = inspect_dir.iterate();
    try std.testing.expect(try entries.next(io_mod.getIo()) == null);
}

test "required replay spill failure returns recoverable capture failure" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var store = command_replay_store.EphemeralStore.initForTesting(
        alloc,
        "/definitely/missing/fx-replay-dir",
    );
    defer store.deinit();
    var rt = TestRuntime{
        .interactive = false,
        .ephemeral_command_replay = &store,
        .max_command_output_bytes = 1,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "capture-failure",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf xx\",\"profile\":\"clean\",\"timeout_ms\":600000}",
    });
    defer if (result.command_replay_capture) |capture| {
        capture.abort(arena_state.allocator());
    };

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "\"output_capture_failed\":true");
}

test "run_command timeout returns model-visible failure" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var rt = TestRuntime{
        .command_timeout_ms = 1000,
        .session_child_capability = &capability,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool_call: ToolCall = .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf 'PRE-TIMEOUT-OUT\\n'; printf 'PRE-TIMEOUT-ERR\\n' >&2; sleep 5\",\"profile\":\"clean\",\"timeout_ms\":5000}",
    };

    const result = try executeTestRunCommand(rt.context(), arena, tool_call);

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "timeout=true\n");
    try expectContains(result.model_output, "timeout_ms=1000\n");
    try expectContains(
        result.model_output,
        "cleanup_scope=process_group_and_tracked_descendants\n",
    );
    try expectContains(result.model_output, "cleanup_guarantee=best_effort\n");
    try expectContains(result.model_output, "fully detached descendants may remain\n");
    try expectNotContains(result.model_output, "command timed out and was terminated");
    try expectNotContains(result.model_output, "PRE-TIMEOUT-OUT");
    try expectNotContains(result.model_output, "PRE-TIMEOUT-ERR");
    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(structured, "kind", "command");
    try expectCommandResultField(
        structured,
        "command",
        "printf 'PRE-TIMEOUT-OUT\n'; printf 'PRE-TIMEOUT-ERR\n' >&2; sleep 5",
    );
    try expectCommandResultBool(structured, "timed_out", true);
    try expectCommandResultInt(structured, "stdout_bytes", 0);
    try expectCommandResultInt(structured, "stderr_bytes", 0);

    const capture = result.command_replay_capture orelse
        return error.TestExpectedReplay;
    var canonical = (try capture.canonicalizeForComparison(
        arena_state.allocator(),
    )) orelse return error.TestExpectedReplay;
    defer canonical.deinit(arena_state.allocator());
    var saw_stdout = false;
    var saw_stderr = false;
    for (canonical.records.items) |record| {
        if (record.stream == .stdout and
            std.mem.eql(u8, record.text.items, "PRE-TIMEOUT-OUT")) saw_stdout = true;
        if (record.stream == .stderr and
            std.mem.eql(u8, record.text.items, "PRE-TIMEOUT-ERR")) saw_stderr = true;
    }
    try std.testing.expect(saw_stdout);
    try std.testing.expect(saw_stderr);

    const runtime_execution_memory = @import("../agent/runtime/execution_memory.zig");
    const runtime_config = @import("../agent/runtime/config.zig");
    const session_codec = @import("../session/session_codec.zig");

    var cancel = std.atomic.Value(bool).init(false);
    const config = runtime_config.Config{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .session_child_capability = &capability,
    };
    var prepared = try runtime_execution_memory.prepareCapturedToolModelOutput(
        arena,
        config,
        tool_result_limits.default_max_tool_result_bytes,
        tool_call,
        result.model_output,
        capture,
    );
    runtime_execution_memory.applyToolResultMemory(
        &prepared.memory,
        result.tool_result_memory,
    );
    var replay_finalized = false;
    defer if (!replay_finalized) capture.abort(arena);
    try runtime_execution_memory.finalizeCommandReplay(
        arena,
        tool_call,
        &prepared,
        &capability,
        capture,
    );
    replay_finalized = true;

    const terminal_replay = prepared.memory.command_output_replay orelse
        return error.TestExpectedReplay;
    const terminal_descriptor = switch (terminal_replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    var terminal_reader = try command_replay_store.Reader.open(
        alloc,
        &capability,
        terminal_descriptor,
    );
    defer terminal_reader.deinit();
    var terminal_stdout: std.ArrayList(u8) = .empty;
    defer terminal_stdout.deinit(alloc);
    var terminal_stderr: std.ArrayList(u8) = .empty;
    defer terminal_stderr.deinit(alloc);
    while (try terminal_reader.next(alloc)) |frame| {
        defer alloc.free(frame.payload);
        switch (frame.stream) {
            .stdout => try terminal_stdout.appendSlice(alloc, frame.payload),
            .stderr => try terminal_stderr.appendSlice(alloc, frame.payload),
        }
    }
    try expectContains(terminal_stdout.items, "PRE-TIMEOUT-OUT\n");
    try expectContains(terminal_stderr.items, "PRE-TIMEOUT-ERR\n");

    const persisted = try execution_memory.makePersistedToolResult(
        alloc,
        tool_call.id,
        tool_call.name,
        .failure,
        prepared.model_output,
        prepared.memory,
    );
    defer execution_memory.freeTransientPersistedToolResult(alloc, persisted);
    var calls = [_]types.ToolCall{tool_call};
    var results = [_]types.PersistedToolResult{persisted};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("run the timeout fixture") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps[0..] },
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try session_codec.writeHistoryTurn(&encoded.writer, turn);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded.written(),
        .{},
    );
    defer parsed.deinit();
    const decoded = try session_codec.parseHistoryTurn(alloc, parsed.value);
    defer session_runtime.freeHistoryTurn(alloc, decoded);
    const decoded_result = decoded.assistant.execution.tool_steps[0].tool_results[0];
    try expectNotContains(decoded_result.output, "PRE-TIMEOUT-OUT");
    try expectNotContains(decoded_result.output, "PRE-TIMEOUT-ERR");
    const decoded_replay = decoded_result.command_output_replay orelse
        return error.TestExpectedReplay;
    const decoded_descriptor = switch (decoded_replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    var resumed_reader = try command_replay_store.Reader.open(
        alloc,
        &capability,
        decoded_descriptor,
    );
    defer resumed_reader.deinit();
    var resumed_stdout: std.ArrayList(u8) = .empty;
    defer resumed_stdout.deinit(alloc);
    var resumed_stderr: std.ArrayList(u8) = .empty;
    defer resumed_stderr.deinit(alloc);
    while (try resumed_reader.next(alloc)) |frame| {
        defer alloc.free(frame.payload);
        switch (frame.stream) {
            .stdout => try resumed_stdout.appendSlice(alloc, frame.payload),
            .stderr => try resumed_stderr.appendSlice(alloc, frame.payload),
        }
    }
    try std.testing.expectEqualStrings(terminal_stdout.items, resumed_stdout.items);
    try std.testing.expectEqualStrings(terminal_stderr.items, resumed_stderr.items);
}

test "interactive command replay capture allocation fails open" {
    var failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );
    const init = try initCommandReplayCapture(
        failing.allocator(),
        .best_effort,
        64 * 1024,
        64 * 1024,
        null,
        null,
        null,
        false,
    );
    try std.testing.expect(init.capture == null);
    try std.testing.expect(init.unavailable);

    var callback = CommandReplayCaptureCallback{
        .alloc = std.testing.allocator,
        .capture = null,
    };
    try CommandReplayCaptureCallback.onChunk(
        @ptrCast(&callback),
        null,
        .stdout,
        "accepted output\n",
    );
    try std.testing.expect(callback.had_accepted_output);

    var transferred = false;
    const result = try finishCommandToolResult(
        std.testing.allocator,
        null,
        init.unavailable and callback.had_accepted_output,
        &transferred,
        null,
        .{ .model_output = "exit_code=0\n(no output)\n" },
    );
    try std.testing.expect(!transferred);
    switch (result.tool_result_memory.?.command_output_replay.?) {
        .unavailable => {},
        .available => return error.TestExpectedUnavailableReplay,
    }
}

test "required replay finalizer overrides every recoverable command result" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const initial_results = [_]ToolExecutionResult{
        .{ .status = .success, .model_output = "compatibility success\n" },
        .{ .status = .failure, .model_output = "timeout\n" },
        .{ .status = .failure, .cancelled = true, .model_output = "cancelled\n" },
        .{ .status = .failure, .model_output = "nonzero\n" },
        .{ .status = .success, .model_output = "success\n" },
    };

    for (initial_results) |initial| {
        const capture = try command_replay_store.Capture.create(arena, 0, null);
        defer capture.abort(arena);
        capture.setPolicyBeforeCapture(.required);
        try std.testing.expectError(
            error.CommandOutputCaptureFailed,
            capture.appendAcceptedRequired(arena, .stdout, "accepted\n"),
        );
        var transferred = false;
        const result = try finishCommandToolResult(
            arena,
            capture,
            false,
            &transferred,
            null,
            initial,
        );
        try std.testing.expect(transferred);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
        try expectContains(result.model_output, "\"output_capture_failed\":true");
    }
}

test "run_command post-spawn cancellation returns structured evidence in every mode" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "artifacts");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const artifact_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "artifacts");
    defer alloc.free(artifact_dir);

    var cancel = std.atomic.Value(bool).init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .cancel_flag = &cancel,
        .permission_mode = .auto,
        .command_artifact_dir = artifact_dir,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const interactive_marker = try std.Io.Dir.path.join(arena, &.{ workspace, "interactive-ready" });
    const interactive_command = try arena.print(
        "trap 'exit 0' TERM; printf ready > '{s}'; printf 'RUNTIME-READY\\n'; while :; do :; done",
        .{interactive_marker},
    );
    const interactive_args = try runCommandArgsForTest(arena, interactive_command);
    var interactive_trigger = CancelTestCommandOnOutput{
        .flag = &cancel,
        .needle = "RUNTIME-READY",
    };
    var interactive_ctx = rt.context();
    interactive_ctx.output_chunk_ctx = @ptrCast(&interactive_trigger);
    interactive_ctx.on_output_chunk = CancelTestCommandOnOutput.onChunk;
    const interactive = try executeTestRunCommand(interactive_ctx, arena, .{
        .id = "cancel-interactive",
        .name = "shell",
        .arguments_json = interactive_args,
    });

    try std.testing.expect(interactive_trigger.seen);
    try std.testing.expect(absolutePathExists(interactive_marker));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, interactive.status);
    try std.testing.expect(interactive.cancelled);
    try std.testing.expectEqualStrings("command cancelled\n", interactive.model_output);
    const structured = interactive.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(structured, "kind", "command");
    try expectCommandResultBool(structured, "truncated", false);
    try expectCommandResultStringPrefix(structured, "output_file", artifact_dir);

    cancel.store(false, .seq_cst);
    rt.interactive = false;
    const headless_marker = try std.Io.Dir.path.join(arena, &.{ workspace, "headless-ready" });
    const headless_command = try arena.print(
        "trap 'exit 0' TERM; printf ready > '{s}'; printf 'HEADLESS-READY\\n'; while :; do :; done",
        .{headless_marker},
    );
    const headless_args = try runCommandArgsForTest(arena, headless_command);
    var headless_trigger = CancelTestCommandOnOutput{
        .flag = &cancel,
        .needle = "HEADLESS-READY",
    };
    var headless_ctx = rt.context();
    headless_ctx.output_chunk_ctx = @ptrCast(&headless_trigger);
    headless_ctx.on_output_chunk = CancelTestCommandOnOutput.onChunk;
    const headless = try executeTestRunCommand(headless_ctx, arena, .{
        .id = "cancel-headless",
        .name = "shell",
        .arguments_json = headless_args,
    });
    try std.testing.expect(headless_trigger.seen);
    try std.testing.expect(absolutePathExists(headless_marker));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, headless.status);
    try std.testing.expect(headless.cancelled);
    try std.testing.expectEqualStrings("command cancelled\n", headless.model_output);
    const headless_structured = headless.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(headless_structured, "kind", "command");
    try expectCommandResultField(headless_structured, "command", headless_command);
    try expectCommandResultBool(headless_structured, "truncated", false);
    try expectCommandResultStringPrefix(headless_structured, "output_file", artifact_dir);

    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    cancel.store(false, .seq_cst);
    headless_trigger.seen = false;
    var retry_ctx = rt.context();
    retry_ctx.output_chunk_ctx = @ptrCast(&headless_trigger);
    retry_ctx.on_output_chunk = CancelTestCommandOnOutput.onChunk;
    const command_ctx = try tool_admission.runCommandContext(
        retry_ctx.admissionInput(),
        arena,
        .{
            .id = "cancel-broader-retry",
            .name = "shell",
            .arguments_json = headless_args,
        },
    );
    const retry = try executeToolCallAuthorized(retry_ctx, .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{
            .id = "cancel-broader-retry",
            .name = "shell",
            .arguments_json = headless_args,
        },
        .authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .auto_classifier,
        } } },
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = rt.max_tool_result_bytes },
    });
    try std.testing.expect(headless_trigger.seen);
    try std.testing.expect(retry.cancelled);
    var metrics: [1]diagnostics.ToolCallMetric = undefined;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.snapshotToolCalls(&metrics));
}

test "run_command success exposes structured foreground metadata" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    var rt = TestRuntime{
        .permission_mode = .auto,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const result = try executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf '\\\\150\\\\145\\\\154\\\\154\\\\157'\",\"timeout_ms\":600000}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(structured, "kind", "command");
    try expectCommandResultField(structured, "command", "printf '\\150\\145\\154\\154\\157'");
    try expectCommandResultField(structured, "cwd", "/tmp");
    try expectCommandResultInt(structured, "exit_code", 0);
    try expectCommandResultNull(structured, "signal");
    try expectCommandResultBool(structured, "timed_out", false);
    try expectCommandResultInt(structured, "stdout_bytes", 5);
    try expectCommandResultInt(structured, "stderr_bytes", 0);
    try expectCommandResultBool(structured, "truncated", false);
    try std.testing.expect(std.mem.find(u8, structured, "hello") == null);
}

fn fakeWorkspaceNonzero(
    alloc: Allocator,
    command: []const u8,
    cwd: []const u8,
    timeout_ms: u32,
) js_host_workspace.ExecuteError!command_contract.RunCommandResult {
    if (timeout_ms != js_host_workspace.max_timeout_ms) return error.InvalidWorkspaceResult;
    return command_contract.formatCommandResult(alloc, .{
        .command = command,
        .cwd = cwd,
        .status = .{ .exit_code = 7 },
        .stdout_display = "partial",
        .stderr_display = "failed",
        .stdout_bytes = 7,
        .stderr_bytes = 6,
        .duration_ms = 12,
    });
}

fn fakeWorkspaceTruncated(
    alloc: Allocator,
    command: []const u8,
    cwd: []const u8,
    _: u32,
) js_host_workspace.ExecuteError!command_contract.RunCommandResult {
    var result = try command_contract.formatCommandResult(alloc, .{
        .command = command,
        .cwd = cwd,
        .status = .{ .exit_code = 0 },
        .stdout_display = "preview",
        .stderr_display = "",
        .stdout_bytes = 70_000,
        .stderr_bytes = 0,
        .duration_ms = 4,
    });
    var metadata = result.command_result.?;
    metadata.truncated = true;
    result.command_result = metadata;
    return result;
}

fn fakeWorkspaceCancelled(
    _: Allocator,
    command: []const u8,
    cwd: []const u8,
    _: u32,
) js_host_workspace.ExecuteError!command_contract.RunCommandResult {
    return .{
        .output = "",
        .cancelled = true,
        .command_result = .{
            .command = command,
            .cwd = cwd,
            .duration_ms = 3,
        },
    };
}

fn fakeWorkspaceDeadline(
    _: Allocator,
    _: []const u8,
    _: []const u8,
    timeout_ms: u32,
) js_host_workspace.ExecuteError!command_contract.RunCommandResult {
    if (timeout_ms != js_host_workspace.max_timeout_ms) return error.InvalidWorkspaceResult;
    return error.WorkspaceDeadline;
}

test "browser run_command uses only the admitted host executor for nonzero and truncated results" {
    var rt = TestRuntime{
        .workspace_root = "/virtual/workspace",
        .tool_registry = test_browser_workspace_tools.registry,
        .workspace_executor = .{ .execute_fn = fakeWorkspaceNonzero },
    };
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const failed = try executeTestRunCommand(rt.context(), arena, .{
        .id = "browser-failed",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"exit 7\"}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, failed.status);
    try expectToolErrorDetailInt(failed.model_output, "exit_code", 7);
    const failed_json = failed.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(failed_json, "cwd", "/virtual/workspace");
    try expectCommandResultNull(failed_json, "signal");
    try expectCommandResultNull(failed_json, "output_file");

    rt.workspace_executor = .{ .execute_fn = fakeWorkspaceTruncated };
    const truncated = try executeTestRunCommand(rt.context(), arena, .{
        .id = "browser-truncated",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"generate output\"}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, truncated.status);
    const truncated_json = truncated.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultBool(truncated_json, "truncated", true);
    try expectCommandResultInt(truncated_json, "stdout_bytes", 70_000);
    try expectCommandResultNull(truncated_json, "output_file");
}

test "browser run_command maps host cancellation and deadline without signal or fallback" {
    var rt = TestRuntime{
        .workspace_root = "/virtual/workspace",
        .tool_registry = test_browser_workspace_tools.registry,
        .workspace_executor = .{ .execute_fn = fakeWorkspaceCancelled },
    };
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cancelled = try executeTestRunCommand(rt.context(), arena, .{
        .id = "browser-cancelled",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"long command\"}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, cancelled.status);
    try std.testing.expect(cancelled.cancelled);
    const cancelled_json = cancelled.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultNull(cancelled_json, "signal");
    try expectCommandResultBool(cancelled_json, "timed_out", false);

    rt.workspace_executor = .{ .execute_fn = fakeWorkspaceDeadline };
    const timed_out = try executeTestRunCommand(rt.context(), arena, .{
        .id = "browser-timeout",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"long command\"}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, timed_out.status);
    try expectContains(timed_out.model_output, "timeout=true\n");
    try expectContains(timed_out.model_output, "timeout_ms=30000\n");
    const timeout_json = timed_out.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultBool(timeout_json, "timed_out", true);
    try expectCommandResultNull(timeout_json, "signal");
}

test "run_command preserves result when presentation callback fails" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const FailOutput = struct {
        calls: usize = 0,

        fn write(raw_ctx: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, _: []const u8) error{Unexpected}!void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            return error.Unexpected;
        }
    };

    var rt = TestRuntime{
        .permission_mode = .auto,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var presentation = FailOutput{};
    var ctx = rt.context();
    ctx.output_chunk_ctx = @ptrCast(&presentation);
    ctx.on_output_chunk = FailOutput.write;
    const result = try executeTestRunCommand(ctx, arena_state.allocator(), .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf 'handoff\\\\nsecond\\\\n'\",\"timeout_ms\":600000}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqual(@as(usize, 1), presentation.calls);
    try expectContains(result.model_output, "handoff\nsecond");
    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultInt(structured, "exit_code", 0);
}

test "run_command returns model output and structured metadata" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    var rt = TestRuntime{
        .permission_mode = .auto,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const result = try executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf 'quiet-stdout\\\\n'; printf 'quiet-stderr\\\\n' >&2\",\"timeout_ms\":600000}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "exit_code=0\n");
    try expectContains(result.model_output, "<stdout>\nquiet-stdout\n</stdout>\n");
    try expectContains(result.model_output, "<stderr>\nquiet-stderr\n</stderr>\n");

    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(structured, "kind", "command");
    try expectCommandResultInt(structured, "exit_code", 0);
    try expectCommandResultInt(structured, "stdout_bytes", 13);
    try expectCommandResultInt(structured, "stderr_bytes", 13);
    try expectCommandResultBool(structured, "timed_out", false);
    try expectCommandResultBool(structured, "truncated", false);
}

test "run_command nonzero exit returns structured masked failure" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    var rt = TestRuntime{
        .permission_mode = .auto,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const result = try executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf 'bad AKIA0123456789ABCDEF\\\\n' >&2; exit 7\",\"timeout_ms\":600000}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectToolErrorField(result.model_output, "type", "tool_execution_failed");
    try expectToolErrorField(result.model_output, "tool_name", "shell");
    try expectToolErrorDetailString(result.model_output, "command", "printf 'bad [redacted]\\n' >&2; exit 7");
    try expectToolErrorDetailString(result.model_output, "cwd", "/tmp");
    try expectToolErrorDetailInt(result.model_output, "exit_code", 7);
    try expectToolErrorDetailString(result.model_output, "stderr", "bad [redacted]");
    try expectContains(result.model_output, "Inspect stderr");
    try expectNotContains(result.model_output, "AKIA0123456789ABCDEF");
    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(structured, "kind", "command");
    try expectCommandResultInt(structured, "exit_code", 7);
    try expectCommandResultInt(structured, "stdout_bytes", 0);
    try expectCommandResultInt(structured, "stderr_bytes", 25);
    try std.testing.expect(std.mem.find(u8, structured, "\"stdout\":") == null);
    try std.testing.expect(std.mem.find(u8, structured, "\"stderr\":") == null);
    try std.testing.expectEqual(
        types.CommandProcessPresentation{ .exit_code = 7 },
        result.tool_result_memory.?.command_process_presentation.?,
    );
}

test "run_command huge output exposes truncation and artifact paths without stdout body" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "session/logs/commands");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const artifact_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session/logs/commands");
    defer alloc.free(artifact_dir);

    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .auto,
    };
    rt.max_command_output_bytes = 16;
    rt.command_artifact_dir = artifact_dir;
    defer rt.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf %026d 0\",\"timeout_ms\":600000}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultBool(structured, "truncated", true);
    try expectCommandResultInt(structured, "stdout_bytes", 26);
    try expectCommandResultInt(structured, "stderr_bytes", 0);
    try expectCommandResultStringPrefix(structured, "output_file", artifact_dir);
    try expectCommandResultStringPrefix(structured, "stdout_file", artifact_dir);
    try expectCommandResultStringPrefix(structured, "stderr_file", artifact_dir);
    try std.testing.expect(std.mem.find(u8, structured, "00000000000000000000000000") == null);
}

test "shell run rejects legacy background input without creating state" {
    var rt = TestRuntime{ .tool_registry = test_builtin_tools.registry };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf row07-headless-bg\",\"background\":true}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "\"code\":\"invalid_shell_request\"");
    try expectContains(result.model_output, "\"background is not accepted for run.\"");
    try std.testing.expect(std.mem.find(u8, result.model_output, "retry_with") == null);
}

const PermissionThreadState = struct {
    decision: ?ToolPermissionDecision = null,
    err: ?anyerror = null,
};

const FilePermissionThreadState = struct {
    decision: ?ToolPermissionDecision = null,
    file_authority: bool = false,
    prepared: bool = false,
    additions: usize = 0,
    expected_grant_target: []const u8 = "",
    expected_workspace_offer: bool = false,
    frozen_offer_matches: bool = false,
    err: ?anyerror = null,
};

fn runFilePermissionOutcome(
    state: *FilePermissionThreadState,
    req_ctx: Context,
    call: ToolCall,
    mode: PermissionMode,
) void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const outcome = tool_admission.requestPermissionOutcome(
        req_ctx.admissionInput(),
        arena_state.allocator(),
        call,
        mode,
        &.{},
    ) catch |err| {
        state.err = err;
        return;
    };
    if (outcome.tool_failure != null) {
        state.err = error.UnexpectedToolFailure;
        return;
    }
    state.decision = outcome.decision;
    const authority = outcome.execution_authority orelse return;
    switch (authority) {
        .file_mutation => |file_authority| {
            state.file_authority = true;
            state.prepared = file_authority.prepared != null;
            if (file_authority.prepared) |prepared| {
                state.additions = prepared.preview.additions;
            }
            if (file_authority.grant_offer) |offer| {
                state.frozen_offer_matches = fileGrantOfferMatchesExpectation(
                    offer,
                    state.expected_grant_target,
                    state.expected_workspace_offer,
                );
            }
        },
        else => state.err = error.UnexpectedExecutionAuthority,
    }
}

fn fileGrantOfferMatchesExpectation(
    offer: file_mutation_contract.FileGrantOffer,
    expected_target: []const u8,
    expected_workspace: bool,
) bool {
    const workspace_permissions = [_][]const u8{ "edit", "read", "glob", "grep" };
    for (offer.grants) |grant| {
        if (!std.mem.eql(u8, grant.target_path, expected_target)) return false;
    }
    if (expected_workspace) {
        if (offer.scope != .workspace_files) return false;
        if (offer.grants.len != workspace_permissions.len) return false;
        for (workspace_permissions) |permission| {
            var found = false;
            for (offer.grants) |grant| {
                found = found or std.mem.eql(
                    u8,
                    grant.tool_name,
                    permission,
                );
            }
            if (!found) return false;
        }
        return true;
    }
    return switch (offer.scope) {
        .workspace_files => false,
        .external_tree => |root| offer.grants.len == 1 and
            std.mem.eql(u8, offer.grants[0].tool_name, "edit") and
            std.mem.eql(
                u8,
                root,
                expected_target[0 .. expected_target.len - "/**".len],
            ),
    };
}

fn testFileMutationArgs(
    alloc: Allocator,
    kind: file_mutation_contract.Kind,
    path: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"path\":");
    try text_utils.writeJsonCompact(path, &out.writer);
    switch (kind) {
        .write => {
            try out.writer.writeAll(",\"content\":\"after\\n\"}");
        },
        .edit => {
            try out.writer.writeAll(
                ",\"old_string\":\"before\\n\",\"new_string\":\"after\\n\"}",
            );
        },
    }
    return try out.toOwnedSlice();
}

fn testMaxAdmittedLexicalPath(
    alloc: Allocator,
    basename: []const u8,
) ![]u8 {
    if (basename.len > std.Io.Dir.max_path_bytes) {
        return error.NameTooLong;
    }
    const path = try alloc.alloc(u8, std.Io.Dir.max_path_bytes);
    var cursor: usize = 0;
    var remaining = path.len - basename.len;
    if (remaining % 2 != 0) {
        if (remaining < "x/../".len) return error.NameTooLong;
        @memcpy(path[cursor..][0.."x/../".len], "x/../");
        cursor += "x/../".len;
        remaining -= "x/../".len;
    }
    while (remaining > 0) : (remaining -= 2) {
        @memcpy(path[cursor..][0..2], "./");
        cursor += 2;
    }
    @memcpy(path[cursor..][0..basename.len], basename);
    return path;
}

fn runPermissionRequest(state: *PermissionThreadState, req_ctx: Context, call: ToolCall, mode: PermissionMode) void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const outcome = tool_admission.requestPermissionOutcome(req_ctx.admissionInput(), arena_state.allocator(), call, mode, &.{}) catch |err| {
        state.err = err;
        return;
    };
    state.decision = outcome.decision;
}

fn waitForPermissionPrompt(worker: *WorkerRuntime, expected: []const u8) !u64 {
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        var snapshot = try worker.snapshotState(std.testing.allocator);
        defer snapshot.deinit(std.testing.allocator);
        if (snapshot.pending_permission_request) |request| {
            try expectContains(request.label, expected);
            return request.id;
        }
        io_mod.sleep(1 * std.time.ns_per_ms);
    }
    return error.TestExpectedEqual;
}

test "configured ask rule prompts the worker" {
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("glob"), .pattern = @constCast("."), .action = .ask },
    };
    var rt = TestRuntime{
        .workspace_root = "/tmp/workspace",
        .permission_rules = .{ .rules = &rules },
        .permission_mode = .auto,
    };
    defer rt.deinit(std.testing.allocator);

    var state = PermissionThreadState{};
    const thread = try std.Thread.spawn(.{}, runPermissionRequest, .{ &state, rt.context(), ToolCall{ .id = "1", .name = "glob_files", .arguments_json = "{\"pattern\":\"*\"}" }, PermissionMode.auto });
    var thread_joined = false;
    defer if (!thread_joined) {
        rt.worker.requestShutdown();
        thread.join();
    };

    rt.worker.worker_processing = true;
    const request_id = try waitForPermissionPrompt(&rt.worker, "glob_files");
    try std.testing.expectEqual(
        worker_runtime.PermissionSubmissionResult.accepted,
        rt.worker.submitPermissionResponse(
            request_id,
            permission_request.OwnedPermissionResponse.init(std.testing.allocator, .once, null),
        ),
    );
    thread.join();
    thread_joined = true;
    try std.testing.expect(state.err == null);
    try std.testing.expectEqual(ToolPermissionDecision.once, state.decision.?);
}

const McpFixture = struct {
    const CountingContext = struct {
        calls: usize = 0,
        runtime_generation: u64 = 41,
    };

    const PermissionContext = struct {
        search_rule_count: usize = 0,
        schema_rule_count: usize = 0,
        snapshot_rule_count: usize = 0,
    };

    const ScopedCallContext = struct {
        calls: usize = 0,
        captured: ?*const mcp_access_policy.View = null,
        expected_runtime_generation: ?u64 = null,
    };

    fn hasTrue(_: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) bool {
        return true;
    }

    fn hasFalse(_: *anyopaque, _: []const u8) bool {
        return false;
    }

    fn validateArguments(raw_ctx: *anyopaque, arena: Allocator, _: []const u8, arguments_json: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) anyerror!tool_mcp_runtime.ValidationResult {
        if (std.mem.eql(u8, arguments_json, "{\"path\":7}")) {
            return .{ .invalid = try arena.dupe(u8, "path must be a string") };
        }
        const ctx: *CountingContext = @ptrCast(@alignCast(raw_ctx));
        return .{ .valid = ctx.runtime_generation };
    }

    fn callOk(_: *anyopaque, arena: Allocator, _: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        return .{ .model_output = try arena.dupe(u8, "mcp ok") };
    }

    fn callCounting(raw_ctx: *anyopaque, arena: Allocator, _: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        const ctx: *CountingContext = @ptrCast(@alignCast(raw_ctx));
        ctx.calls += 1;
        return .{ .model_output = try arena.dupe(u8, "mcp ok") };
    }

    fn callRecordingScope(raw_ctx: *anyopaque, arena: Allocator, _: []const u8, _: []const u8, _: usize, options: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        const ctx: *ScopedCallContext = @ptrCast(@alignCast(raw_ctx));
        const scope = switch (options.access) {
            .scoped => |value| value,
            else => return error.McpScopedAccessExpected,
        };
        ctx.calls += 1;
        ctx.captured = scope.captured;
        ctx.expected_runtime_generation = options.expected_runtime_generation;
        return .{ .model_output = try arena.dupe(u8, "mcp ok") };
    }

    /// A server that has no room for its first `full_sends` sends.
    const FullContext = struct {
        full_sends: usize,
        sends: usize = 0,
    };

    fn callWhenRoom(raw_ctx: *anyopaque, arena: Allocator, _: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        const ctx: *FullContext = @ptrCast(@alignCast(raw_ctx));
        ctx.sends += 1;
        if (ctx.sends <= ctx.full_sends) return error.ServerFull;
        return .{ .model_output = try arena.dupe(u8, "mcp ok") };
    }

    fn callRecordingView(raw_ctx: *anyopaque, arena: Allocator, _: []const u8, _: []const u8, _: usize, options: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        const seen: *?tool_mcp_runtime.ResultView = @ptrCast(@alignCast(raw_ctx));
        seen.* = options.view;
        return .{ .model_output = try arena.dupe(u8, "mcp ok") };
    }

    fn callNull(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        return null;
    }

    fn callFailure(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        return error.McpFixtureFailure;
    }

    fn search(_: *anyopaque, arena: Allocator, request: capability_retrieval.Request, _: types.PermissionRuleSet, _: context_limits.Values) anyerror!tool_mcp_runtime.SearchResult {
        return .{ .model_output = try arena.print("{{\"query\":\"{s}\",\"tools\":[{{\"name\":\"mcp_fs_read\",\"server\":\"fs\",\"description\":\"Read\",\"input_schema\":{{\"type\":\"object\"}},\"tags\":[\"fs\",\"read\"]}}],\"count\":1}}", .{request.query.raw}) };
    }

    fn schema(_: *anyopaque, arena: Allocator, name: []const u8, _: types.PermissionRuleSet, _: context_limits.Values, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) anyerror!?tool_mcp_runtime.ToolSchemaResult {
        if (!std.mem.eql(u8, name, "mcp_fs_read")) return null;
        return .{ .selected = .{ .model_output = try arena.dupe(u8, "{\"type\":\"function\",\"name\":\"mcp_fs_read\",\"description\":\"Read <context_limit action='literal' />\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"context_limit_rejection\":{\"type\":\"string\"}}}}") } };
    }

    fn schemaRecordingRules(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, permission_rules: types.PermissionRuleSet, limits: context_limits.Values, access: tool_mcp_runtime.Access, cancel: ?*std.atomic.Value(bool)) anyerror!?tool_mcp_runtime.ToolSchemaResult {
        const ctx: *PermissionContext = @ptrCast(@alignCast(raw_ctx));
        ctx.schema_rule_count = permission_rules.rules.len;
        return schema(raw_ctx, arena, name, permission_rules, limits, access, cancel);
    }

    fn snapshotRecordingRules(raw_ctx: *anyopaque, _: Allocator, _: []const u8, _: tool_mcp_runtime.Binding, permission_rules: types.PermissionRuleSet, _: context_limits.Values, _: tool_mcp_runtime.Access) anyerror!tool_mcp_runtime.DefinitionSnapshot {
        const ctx: *PermissionContext = @ptrCast(@alignCast(raw_ctx));
        ctx.snapshot_rule_count = permission_rules.rules.len;
        return .current;
    }

    fn searchRecordingRules(raw_ctx: *anyopaque, arena: Allocator, request: capability_retrieval.Request, permission_rules: types.PermissionRuleSet, limits: context_limits.Values, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) anyerror!tool_mcp_runtime.SearchResult {
        const ctx: *PermissionContext = @ptrCast(@alignCast(raw_ctx));
        ctx.search_rule_count = permission_rules.rules.len;
        return search(raw_ctx, arena, request, permission_rules, limits);
    }
};

test "toolbox search forwards permission rules to MCP search" {
    var permission_context = McpFixture.PermissionContext{};
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_other"), .pattern = @constCast("*"), .action = .deny },
    };
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&permission_context),
        .mcp_search_tools = McpFixture.searchRecordingRules,
        .permission_rules = .{ .rules = &rules },
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try executeToolCall(rt.context(), arena, .{
        .id = "search",
        .name = "toolbox",
        .arguments_json = "{\"search\":\"read\",\"server\":\"fixture\"}",
    });

    try std.testing.expectEqual(@as(usize, 1), permission_context.search_rule_count);

    rt.permission_mode = .yolo;
    permission_context = .{};
    _ = try executeToolCall(rt.context(), arena, .{
        .id = "yolo-search",
        .name = "toolbox",
        .arguments_json = "{\"search\":\"read\",\"server\":\"fixture\"}",
    });

    try std.testing.expectEqual(@as(usize, 0), permission_context.search_rule_count);
}

// Full access ignores deny rules on every MCP path, so each reader of the
// rules takes them from `permissions.mcpRules` with the mode of its context
// (tests/tla/mcp_host/McpRules.tla). The six readers are the dispatch field
// (toolbox search reads it), the bridge's list and search (`lookupBridge`), a
// toolbox run or the bridge (`resolveUnselectedMcpTool`), an open of a tool, the
// refresh of a tool whose definition changed (`refreshChangedMcpTool`), and the
// per-step snapshot (`snapshotMcpDefinition`). In ask and auto each reads the
// host's rules.
test "every MCP reader takes the host's rules outside full access and none in it" {
    var permission_context = McpFixture.PermissionContext{};
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_fs_read"), .pattern = @constCast("*"), .action = .deny },
    };
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&permission_context),
        .mcp_tool_schema = McpFixture.schemaRecordingRules,
        .mcp_search_tools = McpFixture.searchRecordingRules,
        .mcp_snapshot_tool = McpFixture.snapshotRecordingRules,
        .permission_rules = .{ .rules = &rules },
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const binding: tool_mcp_runtime.Binding = .{ .runtime_generation = 1, .connection_generation = 1, .catalog_generation = 1, .auth_generation = 1 };
    var cancel: std.atomic.Value(bool) = .init(false);

    for ([_]struct { mode: types.PermissionMode, rules: usize }{
        .{ .mode = .ask, .rules = 1 },
        .{ .mode = .auto, .rules = 1 },
        .{ .mode = .yolo, .rules = 0 },
    }) |case| {
        rt.permission_mode = case.mode;
        const context = rt.context();

        try std.testing.expectEqual(case.rules, typedDispatchContext(context, arena).mcp_permission_rules.rules.len);

        permission_context.schema_rule_count = 99;
        _ = try resolveUnselectedMcpTool(context, arena, "mcp_fs_read");
        try std.testing.expectEqual(case.rules, permission_context.schema_rule_count);

        permission_context.schema_rule_count = 99;
        _ = try lookupToolboxMcpTool(context, arena, "mcp_fs_read");
        try std.testing.expectEqual(case.rules, permission_context.schema_rule_count);

        permission_context.schema_rule_count = 99;
        _ = try refreshChangedMcpTool(context, arena, .{ .id = "refresh", .name = "mcp_fs_read", .arguments_json = "{}" });
        try std.testing.expectEqual(case.rules, permission_context.schema_rule_count);

        permission_context.snapshot_rule_count = 99;
        _ = try snapshotMcpDefinition(context, arena, "mcp_fs_read", binding);
        try std.testing.expectEqual(case.rules, permission_context.snapshot_rule_count);

        permission_context.search_rule_count = 99;
        var bridge = McpCallBridgeState{ .runtime = context };
        _ = try lookupBridge(@ptrCast(&bridge), arena, .{ .search = "read" }, &cancel);
        try std.testing.expectEqual(case.rules, permission_context.search_rule_count);
    }
}

/// A search whose every page names one tool and a next page, and that sets
/// the lookup's cancel once it has given `cancel_after` pages.
const PagingSearch = struct {
    pages: usize = 0,
    cancel_after: usize,

    fn search(raw_ctx: *anyopaque, arena: Allocator, _: capability_retrieval.Request, _: types.PermissionRuleSet, _: context_limits.Values, _: tool_mcp_runtime.Access, cancel: ?*std.atomic.Value(bool)) anyerror!tool_mcp_runtime.SearchResult {
        const self: *PagingSearch = @ptrCast(@alignCast(raw_ctx));
        self.pages += 1;
        if (self.pages == self.cancel_after) cancel.?.store(true, .release);
        return .{ .model_output = try arena.print("{{\"tools\":[{{\"name\":\"mcp_fs_read\",\"server\":\"fs\",\"description\":\"Read\",\"input_schema\":{{\"type\":\"object\"}},\"tags\":[\"fs\",\"read\"]}}],\"count\":1,\"next_cursor\":\"c{d}\"}}", .{self.pages}) };
    }
};

test "a bridge lookup cancelled before it starts reads nothing, and one cancelled between pages reads no more" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paging: PagingSearch = .{ .cancel_after = 1 };
    var rt = TestRuntime{ .mcp_ctx = @ptrCast(&paging), .mcp_search_tools = PagingSearch.search };
    defer rt.deinit(std.testing.allocator);
    var bridge = McpCallBridgeState{ .runtime = rt.context() };

    var cancel: std.atomic.Value(bool) = .init(true);
    const before = try lookupBridge(@ptrCast(&bridge), arena, .{ .list = "fs" }, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, before.status);
    try std.testing.expectEqual(@as(usize, 0), paging.pages);

    cancel.store(false, .release);
    const between = try lookupBridge(@ptrCast(&bridge), arena, .{ .list = "fs" }, &cancel);
    try std.testing.expectEqual(mcp_call_capability.CallStatus.failed, between.status);
    try std.testing.expectEqual(@as(usize, 1), paging.pages);
}

test "MCP dynamic tool cannot execute before it is advertised" {
    var counting = McpFixture.CountingContext{};
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&counting),
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_call_tool = McpFixture.callCounting,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = try executeToolCall(rt.context(), arena, .{
        .id = "dynamic",
        .name = "mcp_fs_read",
        .arguments_json = "{}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "is not one of the tools in this request");
    try std.testing.expectEqual(@as(usize, 0), counting.calls);
}

test "MCP unadvertised dynamic names stay unsupported without a runtime call" {
    var marker: u8 = 0;

    var null_rt = TestRuntime{
        .mcp_ctx = @ptrCast(&marker),
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_call_tool = McpFixture.callNull,
    };
    defer null_rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = try executeToolCall(null_rt.context(), arena, .{
        .id = "dynamic",
        .name = "mcp_unknown",
        .arguments_json = "{}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "is not one of the tools in this request");

    var no_rt = TestRuntime{};
    defer no_rt.deinit(std.testing.allocator);
    try expectToolOutput(no_rt.context(), "mcp_unknown", "{}", "Unsupported tool: mcp_unknown");
}

test "a toolbox run of an MCP tool the server removed says it is no longer available" {
    var marker: u8 = 0;
    const advertised = [_][]const u8{ "mcp_fixture\x07echo", "mcp_fixture_echo" };
    // The host no longer has an admitted tool, so its call comes back empty.
    var gone_rt = TestRuntime{
        .mcp_ctx = @ptrCast(&marker),
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_call_tool = McpFixture.callNull,
        .advertised_dynamic_tool_names = &advertised,
    };
    defer gone_rt.deinit(std.testing.allocator);
    // Without an MCP runtime the call is unsupported before it dispatches.
    var no_rt = TestRuntime{};
    defer no_rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const run_message = "mcp_fixture&#x07;echo is no longer available. Use toolbox search to find current tools.";
    const cases = [_]struct { rt: *TestRuntime, name: []const u8, carried_by: ?[]const u8, message: []const u8 }{
        .{ .rt = &gone_rt, .name = "mcp_fixture\x07echo", .carried_by = "toolbox", .message = run_message },
        .{ .rt = &no_rt, .name = "mcp_fixture\x07echo", .carried_by = "toolbox", .message = run_message },
        // A direct call of the same tool keeps the generic message on both paths.
        .{ .rt = &gone_rt, .name = "mcp_fixture_echo", .carried_by = null, .message = "Unsupported tool: mcp_fixture_echo" },
        .{ .rt = &no_rt, .name = "mcp_fixture_echo", .carried_by = null, .message = "Unsupported tool: mcp_fixture_echo" },
    };
    for (cases) |case| {
        const result = try executeToolCall(case.rt.context(), arena, .{
            .id = "1",
            .name = case.name,
            .arguments_json = "{}",
            .carried_by = case.carried_by,
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
        try std.testing.expectEqualStrings(case.message, result.model_output);
    }
}

test "MCP dynamic tool executes after its schema was advertised" {
    var counting = McpFixture.CountingContext{};
    const advertised = [_][]const u8{"mcp_fs_read"};
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&counting),
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_call_tool = McpFixture.callCounting,
        .advertised_dynamic_tool_names = &advertised,
    };
    defer rt.deinit(std.testing.allocator);

    try expectToolOutput(rt.context(), "mcp_fs_read", "{}", "mcp ok");
    try std.testing.expectEqual(@as(usize, 1), counting.calls);

    // A name the request did not advertise is refused and reaches no server.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const refused = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "other",
        .name = "mcp_other",
        .arguments_json = "{}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, refused.status);
    try expectContains(refused.model_output, "is not one of the tools in this request");
    try std.testing.expectEqual(@as(usize, 1), counting.calls);
}

test "an MCP call that finishes after a cancel is not a cancelled command" {
    const CancelDuringCall = struct {
        fn call(raw: *anyopaque, arena: Allocator, _: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
            const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(raw));
            flag.store(true, .seq_cst);
            return .{ .model_output = try arena.dupe(u8, "mcp ok") };
        }
    };
    var cancel_flag = std.atomic.Value(bool).init(false);
    const advertised = [_][]const u8{"mcp_fs_read"};
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&cancel_flag),
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_call_tool = CancelDuringCall.call,
        .advertised_dynamic_tool_names = &advertised,
        .cancel_flag = &cancel_flag,
    };
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "dynamic",
        .name = "mcp_fs_read",
        .arguments_json = "{}",
    });
    try std.testing.expectEqualStrings("mcp ok", result.model_output);
    try std.testing.expectEqual(false, result.cancelled);
}

test "a host tool that answers as the user cancels keeps its result" {
    const host_tool_runtime = @import("host_tool_runtime.zig");
    const CancelDuringCall = struct {
        fn call(
            raw: *anyopaque,
            alloc: Allocator,
            _: []const u8,
            _: []const u8,
            _: []const u8,
            _: usize,
            _: ?*std.atomic.Value(bool),
        ) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
            const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(raw));
            flag.store(true, .seq_cst);
            return .{ .success = try alloc.dupe(u8, "host ok") };
        }
    };
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        \\[{"name":"lookup","description":"Look up a value","inputSchema":{"type":"object"}}]
    ,
        .{},
    );
    defer parsed.deinit();
    var host_tools = try host_tool_runtime.Runtime.init(alloc, parsed.value);
    defer host_tools.deinit();
    const host_tool = host_tools.toolSet().registry.lookup("lookup") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(types.ToolActivityKind.command, host_tool.activity_kind);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var rt = TestRuntime{
        .tool_registry = host_tools.toolSet().registry,
        .host_tool_provider = .{ .context = @ptrCast(&cancel_flag), .call_fn = CancelDuringCall.call },
        .cancel_flag = &cancel_flag,
        .permission_mode = .yolo,
        .interactive = false,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "host",
        .name = "lookup",
        .arguments_json = "{}",
    });
    try std.testing.expectEqualStrings("host ok", result.model_output);
    try std.testing.expectEqual(false, result.cancelled);
}

test "a tool call reads the turn's settings its request brings, not the context's" {
    const host_tool_runtime = @import("host_tool_runtime.zig");
    const RecordLimit = struct {
        fn call(
            raw: *anyopaque,
            alloc: Allocator,
            _: []const u8,
            _: []const u8,
            _: []const u8,
            max_result_bytes: usize,
            _: ?*std.atomic.Value(bool),
        ) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
            const seen: *usize = @ptrCast(@alignCast(raw));
            seen.* = max_result_bytes;
            return .{ .success = try alloc.dupe(u8, "host ok") };
        }
    };
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        \\[{"name":"lookup","description":"Look up a value","inputSchema":{"type":"object"}}]
    ,
        .{},
    );
    defer parsed.deinit();
    var host_tools = try host_tool_runtime.Runtime.init(alloc, parsed.value);
    defer host_tools.deinit();

    var seen: usize = 0;
    var rt = TestRuntime{
        .tool_registry = host_tools.toolSet().registry,
        .host_tool_provider = .{ .context = @ptrCast(&seen), .call_fn = RecordLimit.call },
        .permission_mode = .yolo,
        .interactive = false,
    };
    defer rt.deinit(alloc);
    const ctx = rt.context();
    try std.testing.expectEqual(@as(usize, 64 * 1024), ctx.agent_settings.max_tool_result_bytes);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try executeToolCallAuthorized(ctx, .{
        .call_allocator = arena_state.allocator(),
        .result_allocator = arena_state.allocator(),
        .call = .{ .id = "host", .name = "lookup", .arguments_json = "{}" },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = 2048 },
    });
    try std.testing.expectEqualStrings("host ok", result.model_output);
    try std.testing.expectEqual(@as(usize, 2048), seen);
}

test "a cancel that lands during a call still cancels a command, and keeps an MCP call" {
    try std.testing.expect(tool_dispatch.cancelMakesCommandCancelled(test_tool_registry, "shell"));
    try std.testing.expect(tool_dispatch.cancelMakesCommandCancelled(test_tool_registry, "not_a_tool"));
    try std.testing.expect(!tool_dispatch.cancelMakesCommandCancelled(test_tool_registry, "mcp_fs_read"));
}

test "MCP execution gives the transport the child's view and the expected generation, once" {
    const alloc = std.testing.allocator;
    var captured = mcp_access_policy.View{
        .runtime_generation = 1,
        .owner_id = try alloc.dupe(u8, "child"),
        .parent_id = try alloc.dupe(u8, "parent"),
        .servers = try alloc.alloc(mcp_access_policy.ServerIdentity, 0),
        .tools = try alloc.alloc(mcp_access_policy.ToolIdentity, 0),
    };
    defer captured.deinit(alloc);
    var recorded = McpFixture.ScopedCallContext{};
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&recorded),
        .mcp_call_tool = McpFixture.callRecordingScope,
    };
    defer rt.deinit(alloc);
    var tool_ctx = rt.context();
    tool_ctx.mcp_access = .{ .scoped = .{ .captured = &captured } };
    const integrations = [_][]const u8{"mcp_fs_read"};
    const result = try executeToolCallAuthorized(tool_ctx, .{
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = .{
            .id = "dynamic-authority",
            .name = "mcp_fs_read",
            .arguments_json = "{}",
        },
        .authority = .ordinary,
        .session_grants = &.{},
        .live_authority = .{
            .generation = 41,
            .root_id = "root",
            .tools = &.{},
            .integrations = &integrations,
            .rules = .{},
            .grants = &.{},
            .permission_mode = .auto,
        },
        .advertised_dynamic_tool_names = &integrations,
        .agent_settings = .{ .max_tool_result_bytes = rt.max_tool_result_bytes },
        .expected_mcp_runtime_generation = 73,
    });
    defer alloc.free(result.model_output);

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqualStrings("mcp ok", result.model_output);
    try std.testing.expectEqual(@as(usize, 1), recorded.calls);
    try std.testing.expectEqual(@as(?*const mcp_access_policy.View, &captured), recorded.captured);
    try std.testing.expectEqual(@as(?u64, 73), recorded.expected_runtime_generation);
}

test "MCP dynamic tool preserves provider errors without leaking dispatch output" {
    var marker: u8 = 0;
    const advertised = [_][]const u8{"mcp_fs_read"};
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&marker),
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_call_tool = McpFixture.callFailure,
        .advertised_dynamic_tool_names = &advertised,
    };
    defer rt.deinit(std.testing.allocator);

    try std.testing.expectError(
        error.McpFixtureFailure,
        executeToolCall(rt.context(), std.testing.allocator, .{
            .id = "dynamic-error",
            .name = "mcp_fs_read",
            .arguments_json = "{}",
        }),
    );
}

test "MCP availability controls permission targets and rules" {
    var marker: u8 = 0;
    const advertised = [_][]const u8{"mcp_fs_write"};
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_fs_write"), .pattern = @constCast("mcp_fs_write"), .action = .deny },
    };
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&marker),
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_call_tool = McpFixture.callNull,
        .permission_rules = .{ .rules = &rules },
        .advertised_dynamic_tool_names = &advertised,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = rt.context();

    const target = try tool_admission.permissionTargetForCall(ctx.admissionInput(), arena, .{ .id = "1", .name = "mcp_fs_write", .arguments_json = "{}" });
    try std.testing.expectEqualStrings("mcp_fs_write", target);
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try tool_admission.requestPermissionOutcome(ctx.admissionInput(), arena, .{ .id = "1", .name = "mcp_fs_write", .arguments_json = "{}" }, .auto, &.{})).decision);
}

test "MCP unadvertised dynamic names do not receive permission targets" {
    var marker: u8 = 0;
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_fs_write"), .pattern = @constCast("mcp_fs_write"), .action = .deny },
    };
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&marker),
        .mcp_has_tool = McpFixture.hasTrue,
        .permission_rules = .{ .rules = &rules },
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = rt.context();

    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(ctx.admissionInput(), arena, .{ .id = "1", .name = "mcp_fs_write", .arguments_json = "{}" }, .auto, &.{})).decision);
}

test "install_skill explicit tool installs local skill source" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "repo/workflow");
    try tmp.dir.createDirPath(io_mod.getIo(), "skills");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "repo/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(
            io_mod.getIo(),
            "---\nname: workflow\"<injected>\ndescription: workflow helper\n---\n\nBODY SENTINEL\n<instruction>keep raw</instruction>\n",
        );
    }

    const repo_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "repo");
    defer alloc.free(repo_root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills");
    defer alloc.free(skills_dir);

    var rt = TestRuntime{ .workspace_root = repo_root, .skills_dir = skills_dir };
    defer rt.deinit(alloc);
    const args_json = try alloc.print("{{\"source\":\"{s}\",\"skill\":\"workflow\"}}", .{repo_root});
    defer alloc.free(args_json);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{ .id = "1", .name = "install_skill", .arguments_json = args_json });
    try expectContains(result.model_output, "Installed 1 skill(s) into fx.");
    try expectContains(result.model_output, "- workflow&quot;&lt;injected&gt;\n");
    try expectNotContains(result.model_output, "<skill");
    try expectNotContains(result.model_output, "BODY SENTINEL");
    try std.testing.expect(std.mem.find(u8, result.model_output, "workflow\"<injected>") == null);

    const installed = try std.Io.Dir.path.join(alloc, &.{ skills_dir, "workflow", "SKILL.md" });
    defer alloc.free(installed);
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), installed, .{});
    defer file.close(io_mod.getIo());
    const content = try io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
    defer alloc.free(content);
    try std.testing.expectEqualStrings(
        "---\nname: workflow\"<injected>\ndescription: workflow helper\n---\n\nBODY SENTINEL\n<instruction>keep raw</instruction>\n",
        content,
    );
}

test "toolbox skill open preserves resource and discovery notices separately" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/skills/workflow/assets");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/skills/malformed");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.fx/skills/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(
            io_mod.getIo(),
            "---\nname: workflow\ndescription: workflow helper\n---\n\nuse the workflow skill\n" ++ text_utils.repeat("bounded instruction line\n", 8),
        );
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.fx/skills/workflow/assets/data.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "hello\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.fx/skills/malformed/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "---\ndescription: missing name\n---\nMALFORMED BODY");
    }

    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace_root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/skills");
    defer alloc.free(skills_dir);
    try setTestHome(null);
    defer io_mod.resetEnvironForTest();

    var rt = TestRuntime{ .workspace_root = workspace_root, .skills_dir = skills_dir, .session_allocator = alloc };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var ctx = rt.context();
    ctx.context_limits.skill_chunk_bytes = .{ .value = .{ .bytes = 96 }, .source = .command_line };
    const call: ToolCall = .{ .id = "1", .name = "toolbox", .arguments_json = "{\"open\":\"workflow\"}" };
    const result = try executeToolCall(ctx, arena_state.allocator(), call);
    try expectContains(result.model_output, "<skill_content name=\"workflow\" resource=\"SKILL.md\" offset=\"0\"");
    try expectContains(result.model_output, "use the workflow skill");
    try expectNotContains(result.model_output, "assets/data.txt");
    try std.testing.expect(result.system_notice == null);
    try std.testing.expectEqual(@as(usize, 2), result.context_notices.len);
    try expectContains(result.context_notices[0], "Skill file \"workflow/SKILL.md\" was cut: it is ");
    try expectContains(result.context_notices[1], "skill discovery warning:");
}

test "toolbox open loads the exact advertised duplicate and rejects ambiguous or untrusted locations" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.agents/skills/workflow/assets");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/skills/workflow/assets");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/outside/workflow/assets");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/workspace/.agents/skills/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "---\nname: workflow\ndescription: workspace workflow\n---\n\nWORKSPACE BODY A\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/workspace/.agents/skills/workflow/assets/a-only.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "WORKSPACE COMPANION A\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.fx/skills/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "---\nname: workflow\ndescription: managed workflow\n---\n\nMANAGED BODY B\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.fx/skills/workflow/assets/b-only.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "MANAGED COMPANION B\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/outside/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "---\nname: workflow\ndescription: outside workflow\n---\n\nOUTSIDE BODY SENTINEL\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/outside/workflow/assets/outside-only.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "OUTSIDE COMPANION SENTINEL\n");
    }

    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace_root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/skills");
    defer alloc.free(skills_dir);
    const workspace_skill = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace/.agents/skills/workflow");
    defer alloc.free(workspace_skill);
    const managed_skill = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/skills/workflow");
    defer alloc.free(managed_skill);
    const outside_skill = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/outside/workflow");
    defer alloc.free(outside_skill);
    try setTestHome(null);
    defer io_mod.resetEnvironForTest();

    var rt = TestRuntime{ .workspace_root = workspace_root, .skills_dir = skills_dir, .session_allocator = alloc };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const exact_managed_args = try arena.print("{{\"open\":\"{s}\"}}", .{managed_skill});
    const exact = try executeToolCall(rt.context(), arena, .{ .id = "exact", .name = "toolbox", .arguments_json = exact_managed_args });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, exact.status);
    try expectContains(exact.model_output, "MANAGED BODY B");
    try expectNotContains(exact.model_output, "b-only.txt");
    try expectNotContains(exact.model_output, "WORKSPACE BODY A");
    try expectNotContains(exact.model_output, "a-only.txt");

    const duplicate = try executeToolCall(rt.context(), arena, .{ .id = "duplicate", .name = "toolbox", .arguments_json = exact_managed_args });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, duplicate.status);
    try expectContains(duplicate.model_output, "MANAGED BODY B");
    try expectNotContains(duplicate.model_output, "already loaded");

    const ambiguous = try executeToolCall(rt.context(), arena, .{ .id = "ambiguous", .name = "toolbox", .arguments_json = "{\"open\":\"workflow\"}" });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, ambiguous.status);
    try expectContains(ambiguous.model_output, "ambiguous");
    try expectContains(ambiguous.model_output, workspace_skill);
    try expectContains(ambiguous.model_output, managed_skill);

    const outside_args = try arena.print("{{\"open\":\"{s}\"}}", .{outside_skill});
    const outside = try executeToolCall(rt.context(), arena, .{ .id = "outside", .name = "toolbox", .arguments_json = outside_args });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, outside.status);
    try expectNotContains(outside.model_output, "OUTSIDE BODY SENTINEL");
    try expectNotContains(outside.model_output, "outside-only.txt");
}

test "toolbox open by name rediscovers a duplicate added after the first read" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/skills/workflow");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.fx/skills/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "---\nname: workflow\ndescription: managed workflow\n---\n\nMANAGED BODY A\n");
    }

    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace_root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/skills");
    defer alloc.free(skills_dir);
    try setTestHome(null);
    defer io_mod.resetEnvironForTest();

    var rt = TestRuntime{ .workspace_root = workspace_root, .skills_dir = skills_dir, .session_allocator = alloc };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try executeToolCall(rt.context(), arena, .{ .id = "first", .name = "toolbox", .arguments_json = "{\"open\":\"workflow\"}" });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, first.status);
    try expectContains(first.model_output, "MANAGED BODY A");

    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.agents/skills/workflow");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/workspace/.agents/skills/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "---\nname: workflow\ndescription: workspace workflow\n---\n\nWORKSPACE BODY B\n");
    }

    const rediscovered = try executeToolCall(rt.context(), arena, .{ .id = "rediscovered", .name = "toolbox", .arguments_json = "{\"open\":\"workflow\"}" });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, rediscovered.status);
    try expectContains(rediscovered.model_output, "ambiguous");
    try expectNotContains(rediscovered.model_output, "already loaded");
}

test "a session grant for skill authorizes a toolbox open of that skill" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    var rt = TestRuntime{};
    defer rt.deinit(alloc);

    const grants = [_]PermissionGrant{
        .{ .tool_name = @constCast("skill"), .target_path = @constCast("workflow"), .shell_epoch = 0 },
    };

    const decision = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena_state.allocator(), .{
        .id = "1",
        .name = "toolbox",
        .arguments_json = "{\"open\":\"workflow\"}",
        .toolbox_lookup = .{ .permission = "skill", .target = "workflow" },
    }, .ask, &grants)).decision;

    try std.testing.expectEqual(ToolPermissionDecision.once, decision);
}

test "rules for the tools toolbox replaced decide its opens and searches" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("skill"), .pattern = @constCast("workflow"), .action = .deny },
        .{ .permission = @constCast("capability_search"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("mcp_select_tool"), .pattern = @constCast("mcp_fs_*"), .action = .deny },
    };
    var rt = TestRuntime{ .permission_rules = .{ .rules = &rules } };
    defer rt.deinit(alloc);

    const Case = struct { arguments: []const u8, lookup: types.ToolboxLookup, denied: bool };
    const cases = [_]Case{
        .{ .arguments = "{\"open\":\"workflow\"}", .lookup = .{ .permission = "skill", .target = "workflow" }, .denied = true },
        .{ .arguments = "{\"open\":\"other\"}", .lookup = .{ .permission = "skill", .target = "other" }, .denied = false },
        .{ .arguments = "{\"search\":\"read\"}", .lookup = .{ .permission = "capability_search", .target = "*" }, .denied = true },
        .{ .arguments = "{\"open\":\"mcp_fs_read\"}", .lookup = .{ .permission = "mcp_select_tool", .target = "mcp_fs_read" }, .denied = true },
        .{ .arguments = "{\"open\":\"mcp_git_log\"}", .lookup = .{ .permission = "mcp_select_tool", .target = "mcp_git_log" }, .denied = false },
    };
    for (cases) |case| {
        const decision = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
            .id = "1",
            .name = "toolbox",
            .arguments_json = case.arguments,
            .toolbox_lookup = case.lookup,
        }, .ask, &.{})).decision;
        try std.testing.expectEqual(case.denied, decision == .deny or decision == .policy_denied);
    }
}

test "toolbox open reports a missing skill with the next step" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/skills");

    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace_root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/skills");
    defer alloc.free(skills_dir);
    try setTestHome(null);
    defer io_mod.resetEnvironForTest();

    var rt = TestRuntime{ .workspace_root = workspace_root, .skills_dir = skills_dir };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{ .id = "1", .name = "toolbox", .arguments_json = "{\"open\":\"missing\"}" });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "Nothing named missing is in the toolbox menu.");
    try expectContains(result.model_output, "Use toolbox search to find it.");
}

const vision_test_registry_tools = [_]tool_dispatch.Tool{test_builtin_tools.vision};

const VisionGatewayResponse = struct {
    status: std.http.Status = .ok,
    content: ?[]const u8 = null,
    usage: types.Usage = .{},
    generation_id: ?[]const u8 = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
};

const VisionGatewayFixture = struct {
    alloc: Allocator,
    responses: []const VisionGatewayResponse,
    allocation_probe: ?*std.testing.FailingAllocator = null,
    allocation_index_at_stream: ?usize = null,
    payloads: std.ArrayList([]u8) = .empty,
    call_count: usize = 0,
    cancel_after_call: ?usize = null,
    last_api_key: []const u8 = "",
    last_team: ?[]const u8 = null,
    last_model: []const u8 = "",
    last_retry_count: usize = 0,

    fn deinit(self: *VisionGatewayFixture) void {
        for (self.payloads.items) |payload| self.alloc.free(payload);
        self.payloads.deinit(self.alloc);
    }

    fn provider(self: *VisionGatewayFixture) agent_stream_provider.Provider {
        var result = test_builtin_gateway.agent_stream_provider;
        result.context = self;
        result.stream_fn = stream;
        return result;
    }

    fn stream(
        context: ?*anyopaque,
        _: Allocator,
        request: agent_stream_provider.ModelRequest,
    ) anyerror!agent_stream_provider.Result {
        const self: *VisionGatewayFixture = @ptrCast(@alignCast(context.?));
        if (self.allocation_probe) |probe| {
            self.allocation_index_at_stream = probe.alloc_index;
        }
        const response_index = self.call_count;
        self.call_count += 1;
        const payload = try test_builtin_gateway.buildAgentRequest(self.alloc, request.data());
        defer self.alloc.free(payload);
        try self.payloads.append(self.alloc, try self.alloc.dupe(u8, payload));
        self.last_api_key = request.credential.secret() orelse "";
        self.last_team = request.credential.tenant();
        self.last_model = request.model;
        self.last_retry_count = request.retry_count;
        if (self.cancel_after_call == self.call_count) request.cancel_flag.store(true, .seq_cst);
        if (response_index >= self.responses.len) return error.UnexpectedVisionGatewayCall;
        const response = self.responses[response_index];
        try request.admission.admit();
        request.delivery.markPossiblySent();
        if (response.status != .ok) return .{ .failed = .{ .kind = .provider_error } };
        if (request.credential.credentialSource() == null) return error.MissingCredentialSource;
        return .{ .completed = .{
            .completion = .{
                .content = response.content,
                .generation_id = response.generation_id,
                .finish_reason = .stop,
                .usage = response.usage,
            },
        } };
    }
};

fn makeVisionCatalog(
    alloc: Allocator,
    dir: std.Io.Dir,
    count: usize,
) ![]types.ImageAttachment {
    const catalog = try alloc.alloc(types.ImageAttachment, count);
    errdefer alloc.free(catalog);
    var initialized: usize = 0;
    errdefer for (catalog[0..initialized]) |image| types.freeImageAttachment(alloc, image);
    const root = try io_mod.dirRealpathAlloc(alloc, dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);
    for (catalog, 0..) |*image, index| {
        const name = try alloc.print("vision-{d}.png", .{index + 1});
        defer alloc.free(name);
        try dir.writeFile(io_mod.getIo(), .{ .sub_path = name, .data = "\x89PNG\r\n\x1a\nimage bytes" });
        const path = try io_mod.dirRealpathAlloc(alloc, dir, name);
        var path_owned = true;
        errdefer if (path_owned) alloc.free(path);
        const media_type = try alloc.dupe(u8, "image/png");
        var media_type_owned = true;
        errdefer if (media_type_owned) alloc.free(media_type);
        image.* = .{ .id = index + 1, .path = path, .media_type = media_type };
        path_owned = false;
        media_type_owned = false;
        var image_initialized = false;
        errdefer if (!image_initialized) types.freeImageAttachment(alloc, image.*);
        try image_attachments.captureImageSnapshot(alloc, image, snapshot_dir);
        initialized += 1;
        image_initialized = true;
    }
    return catalog;
}

fn visionArgs(alloc: Allocator, image_ids: []const usize, focus: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"image_ids\":");
    try text_utils.writeJsonCompact(image_ids, &out.writer);
    try out.writer.writeAll(",\"focus\":");
    try text_utils.writeJsonCompact(focus, &out.writer);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn visionProviderSuccess(alloc: Allocator, image_ids: []const usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"images\":[");
    for (image_ids, 0..) |image_id, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print(
            "{{\"image_id\":{d},\"status\":\"ok\",\"summary\":\"evidence {d}\",\"visible_text\":[],\"details\":[]}}",
            .{ image_id, image_id },
        );
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

fn visionProviderSuccessReversed(alloc: Allocator, image_ids: []const usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"images\":[");
    var index = image_ids.len;
    while (index > 0) {
        index -= 1;
        if (index + 1 < image_ids.len) try out.writer.writeByte(',');
        const image_id = image_ids[index];
        try out.writer.print(
            "{{\"image_id\":{d},\"status\":\"ok\",\"summary\":\"evidence {d}\",\"visible_text\":[],\"details\":[]}}",
            .{ image_id, image_id },
        );
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

fn executeVisionForTest(
    rt: *TestRuntime,
    alloc: Allocator,
    args_json: []const u8,
    catalog: []const types.ImageAttachment,
) !ToolExecutionResult {
    return executeToolCallAuthorized(rt.context(), .{
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = .{ .id = "vision-call", .name = "vision", .arguments_json = args_json },
        .authority = .ordinary,
        .authorized_image_catalog = catalog,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = rt.max_tool_result_bytes },
    });
}

fn executeVisionPathForTest(
    rt: *TestRuntime,
    alloc: Allocator,
    args_json: []const u8,
    canonical_paths: []const []const u8,
) !ToolExecutionResult {
    const targets = try alloc.alloc(
        command_admission.VisionPathExecutionTarget,
        canonical_paths.len,
    );
    var initialized: usize = 0;
    defer {
        for (targets[0..initialized]) |target| {
            alloc.free(@constCast(target.canonical_path));
        }
        alloc.free(targets);
    }
    for (canonical_paths, targets) |path, *target| {
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{
            .allow_directory = false,
            .follow_symlinks = false,
        });
        defer file.close(io_mod.getIo());
        const stat = try file.stat(io_mod.getIo());
        target.* = .{
            .canonical_path = try alloc.dupe(u8, path),
            .identity = pathing.fileIdentity(
                try pathing.descriptorDevice(file.handle),
                stat,
            ),
        };
        initialized += 1;
    }
    return executeVisionPathTargetsForTest(rt, alloc, args_json, targets);
}

fn executeVisionPathTargetsForTest(
    rt: *TestRuntime,
    alloc: Allocator,
    args_json: []const u8,
    targets: []const command_admission.VisionPathExecutionTarget,
) !ToolExecutionResult {
    return executeToolCallAuthorized(rt.context(), .{
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = .{ .id = "vision-call", .name = "vision", .arguments_json = args_json },
        .authority = .{ .vision_paths = .{ .targets = targets } },
        .authorized_image_catalog = &.{},
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = rt.max_tool_result_bytes },
    });
}

test "Codex vision calls fail before provider access" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const provider_json = try visionProviderSuccess(alloc, &.{1});
    defer alloc.free(provider_json);
    const responses = [_]VisionGatewayResponse{.{ .content = provider_json }};
    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .provider = .codex,
        .provider_capabilities = .{},
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = alloc,
    };
    defer rt.deinit(alloc);
    const args = try visionArgs(alloc, &.{1}, "Read the image");
    defer alloc.free(args);

    const result = try executeVisionForTest(&rt, alloc, args, catalog);
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expectEqualStrings("Unsupported tool: vision", result.model_output);
    try std.testing.expectEqual(@as(usize, 0), fixture.call_count);
}

fn visionRequestAllocationCount(args_json: []const u8) !usize {
    var probe = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .resize_fail_index = 0 },
    );
    const alloc = probe.allocator();
    const request = try tool_contracts.vision.parse_vision_request(alloc, args_json);
    request.deinit(alloc);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
    return probe.alloc_index;
}

fn visionProviderParseAllocationCount(provider_json: []const u8) !usize {
    var probe = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .resize_fail_index = 0 },
    );
    const alloc = probe.allocator();
    // Production parses provider JSON in the scratch allocator, so only the result counts here.
    const parsed = try tool_contracts.vision.parse_vision_provider_result_with_scratch(
        alloc,
        std.testing.allocator,
        provider_json,
        provider_json.len,
    );
    parsed.deinit(alloc);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
    return probe.alloc_index;
}

fn visionAllocationIndexAtGateway(
    catalog: []const types.ImageAttachment,
    args_json: []const u8,
    provider_json: []const u8,
) !usize {
    const base = testing_allocator.no_resize;
    var probe = std.testing.FailingAllocator.init(
        base,
        .{ .resize_fail_index = 0 },
    );
    const responses = [_]VisionGatewayResponse{.{ .content = provider_json }};
    var fixture = VisionGatewayFixture{
        .alloc = base,
        .responses = &responses,
        .allocation_probe = &probe,
    };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = base,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = 64 * 1024 },
            .source = .command_line,
        } },
    };
    defer rt.deinit(base);
    const alloc = probe.allocator();

    const result = try executeVisionForTest(&rt, alloc, args_json, catalog);
    alloc.free(@constCast(result.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
    return fixture.allocation_index_at_stream orelse error.TestExpectedEqual;
}

const OneShotFailingAllocator = struct {
    failing: std.testing.FailingAllocator,

    fn init(alloc: Allocator, fail_index: usize) OneShotFailingAllocator {
        return .{ .failing = .init(alloc, .{
            .fail_index = fail_index,
            .resize_fail_index = 0,
        }) };
    }

    fn allocator(self: *OneShotFailingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn allocate(
        raw: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) ?[*]u8 {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        const result = self.failing.allocator().rawAlloc(
            len,
            alignment,
            return_address,
        );
        if (result == null and self.failing.has_induced_failure) {
            self.failing.fail_index = std.math.maxInt(usize);
        }
        return result;
    }

    fn resize(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) bool {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        return self.failing.allocator().rawResize(
            memory,
            alignment,
            new_len,
            return_address,
        );
    }

    fn remap(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) ?[*]u8 {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        return self.failing.allocator().rawRemap(
            memory,
            alignment,
            new_len,
            return_address,
        );
    }

    fn free(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) void {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        self.failing.allocator().rawFree(memory, alignment, return_address);
    }
};

fn expectVisionOutOfMemoryAt(
    fail_index: usize,
    expected_gateway_calls: usize,
    catalog: []const types.ImageAttachment,
    args_json: []const u8,
    provider_json: []const u8,
) !void {
    const base = testing_allocator.no_resize;
    var failing = OneShotFailingAllocator.init(base, fail_index);
    const responses = [_]VisionGatewayResponse{.{ .content = provider_json }};
    var fixture = VisionGatewayFixture{ .alloc = base, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = base,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = 64 * 1024 },
            .source = .command_line,
        } },
    };
    defer rt.deinit(base);
    const alloc = failing.allocator();

    if (executeVisionForTest(&rt, alloc, args_json, catalog)) |result| {
        alloc.free(@constCast(result.model_output));
        if (result.interactive_notice != null or result.system_notice != null) {
            return error.OutOfMemoryProducedVisionNotice;
        }
        return error.OutOfMemoryReturnedVisionResult;
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
    }
    try std.testing.expect(failing.failing.has_induced_failure);
    try std.testing.expectEqual(expected_gateway_calls, fixture.call_count);
    try std.testing.expectEqual(
        failing.failing.allocated_bytes,
        failing.failing.freed_bytes,
    );
}

test "vision runtime propagates request and authorized catalog allocation failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const args_json = "{\"image_ids\":[1],\"focus\":\"inspect\"}";
    const provider_json = "{\"images\":[]}";

    try expectVisionOutOfMemoryAt(0, 0, catalog, args_json, provider_json);
    try expectVisionOutOfMemoryAt(
        try visionRequestAllocationCount(args_json),
        0,
        catalog,
        args_json,
        provider_json,
    );
}

test "vision runtime propagates provider and parser allocation failures without outage notices" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const args_json = "{\"image_ids\":[1],\"focus\":\"inspect\"}";
    const provider_json = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"read\",\"visible_text\":[],\"details\":[]}]}";
    const stream_alloc_index = try visionAllocationIndexAtGateway(
        catalog,
        args_json,
        provider_json,
    );

    try expectVisionOutOfMemoryAt(
        stream_alloc_index,
        1,
        catalog,
        args_json,
        provider_json,
    );
    try expectVisionOutOfMemoryAt(
        stream_alloc_index + 1,
        1,
        catalog,
        args_json,
        provider_json,
    );
}

test "vision parsed record transfer allocation failure releases the parsed owner" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const args_json = "{\"image_ids\":[1],\"focus\":\"inspect\"}";
    const provider_json = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"read\",\"visible_text\":[],\"details\":[]}]}";
    const transfer_capacity_fail_index =
        try visionAllocationIndexAtGateway(catalog, args_json, provider_json) +
        1 +
        try visionProviderParseAllocationCount(provider_json);

    try expectVisionOutOfMemoryAt(
        transfer_capacity_fail_index,
        1,
        catalog,
        args_json,
        provider_json,
    );
}

test "vision authorized catalog retains historical access outside compacted model history" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source_images = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, source_images);
    source_images[0].id = 41;
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("historical turn"), .images = source_images },
            .assistant = @constCast("historical answer"),
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("historical turn inspected an image"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("newer turn without images") },
            .assistant = @constCast("newer answer"),
        } },
    };
    const catalog = try session_runtime.collect_image_catalog(alloc, &history, &.{});
    defer types.freeImageAttachmentSlice(alloc, catalog);
    var context_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer context_arena_state.deinit();
    var context_messages: std.ArrayList(ChatMessage) = .empty;
    try session_runtime.appendActiveContextHistoryChatMessages(
        context_arena_state.allocator(),
        &context_messages,
        &history,
        1,
    );
    try std.testing.expect(context_messages.items.len > 0);
    for (context_messages.items) |message| {
        try std.testing.expectEqual(@as(usize, 0), message.images.len);
        if (message.content) |content| try std.testing.expect(std.mem.find(u8, content, "historical answer") == null);
    }

    const provider_json = try visionProviderSuccess(alloc, &.{41});
    defer alloc.free(provider_json);
    const responses = [_]VisionGatewayResponse{.{ .content = provider_json }};
    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = alloc,
    };
    defer rt.deinit(alloc);

    const result = try executeVisionForTest(
        &rt,
        alloc,
        "{\"image_ids\":[41],\"focus\":\"inspect historical evidence\"}",
        catalog,
    );
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "\"image_id\":41");
    try std.testing.expectEqual(@as(usize, 1), fixture.call_count);
}

test "vision runtime resolves historical authorized images and batches twenty as eight eight four" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 20);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const requested = [_]usize{ 20, 1, 19, 2, 18, 3, 17, 4, 16, 5, 15, 6, 14, 7, 13, 8, 12, 9, 11, 10 };
    const first = try visionProviderSuccessReversed(alloc, requested[0..8]);
    defer alloc.free(first);
    const second = try visionProviderSuccessReversed(alloc, requested[8..16]);
    defer alloc.free(second);
    const third = try visionProviderSuccessReversed(alloc, requested[16..20]);
    defer alloc.free(third);
    const responses = [_]VisionGatewayResponse{
        .{ .content = first, .usage = .{ .input_tokens = 2, .output_tokens = 3 } },
        .{
            .content = second,
            .usage = .{ .input_tokens = 5, .output_tokens = 7 },
            .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        },
        .{
            .content = third,
            .usage = .{ .input_tokens = 11, .output_tokens = 13 },
            .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAX",
        },
    };
    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var capture: @import("../agent/runtime/observation_testing.zig").Capture = .{};
    var observer = capture.observer();
    var rt = TestRuntime{
        .observer = &observer,
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .api_key = "gateway-key",
        .gateway_team = "team_vision",
        .gateway_retry_count = 2,
        .gateway_chat_url = "https://gateway.invalid/chat",
        .session_allocator = alloc,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = 64 * 1024 },
            .source = .command_line,
        } },
    };
    defer rt.deinit(alloc);
    const args = try visionArgs(alloc, &requested, "Read the build state");
    defer alloc.free(args);

    const result = try executeVisionForTest(&rt, alloc, args, catalog);
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqual(@as(usize, 3), fixture.call_count);
    try std.testing.expectEqual(@as(usize, 3), capture.count(.model_start));
    try std.testing.expectEqual(capture.count(.model_start), capture.count(.model_end));
    try std.testing.expectEqual(@as(usize, 3), capture.purposes[@backingInt(observation.ModelPurpose.vision)]);
    try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, fixture.payloads.items[0], "\"type\":\"file\""));
    try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, fixture.payloads.items[1], "\"type\":\"file\""));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, fixture.payloads.items[2], "\"type\":\"file\""));
    try std.testing.expectEqualStrings("google/gemini-2.5-flash", fixture.last_model);
    try std.testing.expectEqualStrings("gateway-key", fixture.last_api_key);
    try std.testing.expectEqualStrings("team_vision", fixture.last_team.?);
    try std.testing.expectEqual(@as(usize, 2), fixture.last_retry_count);
    try expectContains(fixture.payloads.items[0], "Read the build state");
    try expectContains(fixture.payloads.items[0], "\"mediaType\":\"image/png\"");
    for (fixture.payloads.items) |payload| {
        for (catalog) |image| try expectNotContains(payload, image.path);
    }
    var previous_offset: usize = 0;
    for (requested) |image_id| {
        const needle = try alloc.print("\"image_id\":{d}", .{image_id});
        defer alloc.free(needle);
        const relative = std.mem.findPos(u8, result.model_output, previous_offset, needle) orelse return error.TestExpectedEqual;
        previous_offset = relative + needle.len;
    }
    try std.testing.expectEqual(@as(u64, 18), result.inner_usage.?.input_tokens);
    try std.testing.expectEqual(@as(u64, 23), result.inner_usage.?.output_tokens);
}

test "vision runtime rejects unauthorized ids before filesystem or provider access" {
    const alloc = std.testing.allocator;
    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &.{} };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
    };
    defer rt.deinit(alloc);

    const result = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[91],\"focus\":\"inspect\"}", &.{});
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "UnauthorizedImageId");
    try std.testing.expectEqual(@as(usize, 0), fixture.call_count);
}

test "vision runtime rejects a path source without canonical path authority" {
    const alloc = std.testing.allocator;
    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &.{} };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .workspace_root = "/tmp",
    };
    defer rt.deinit(alloc);

    try std.testing.expectError(
        error.InvalidVisionExecutionAuthority,
        executeVisionForTest(
            &rt,
            alloc,
            "{\"paths\":[\"unapproved.png\"],\"focus\":\"inspect\"}",
            &.{},
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), fixture.call_count);
}

test "vision runtime loads approved paths into a transient authorized catalog" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "photo.png",
        .data = "\x89PNG\r\n\x1a\nimage bytes",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "photo.png");
    defer alloc.free(source_path);
    const provider_json = try visionProviderSuccess(alloc, &.{1});
    defer alloc.free(provider_json);
    const responses = [_]VisionGatewayResponse{.{ .content = provider_json }};
    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .workspace_root = workspace,
        .session_allocator = alloc,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = 64 * 1024 },
            .source = .command_line,
        } },
    };
    defer rt.deinit(alloc);

    const result = try executeVisionPathForTest(
        &rt,
        alloc,
        "{\"paths\":[\"photo.png\"],\"focus\":\"inspect\"}",
        &.{source_path},
    );
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "\"image_id\":1");
    try std.testing.expectEqual(@as(usize, 1), fixture.call_count);
    try expectContains(fixture.payloads.items[0], "\"type\":\"file\"");
    try expectNotContains(fixture.payloads.items[0], source_path);
}

test "vision runtime returns bounded failures for unavailable approved paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "removed.png",
        .data = "\x89PNG\r\n\x1a\nimage bytes",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const removed_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "removed.png");
    defer alloc.free(removed_path);
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), removed_path, .{
        .follow_symlinks = false,
    });
    const stat = try file.stat(io_mod.getIo());
    const target: command_admission.VisionPathExecutionTarget = .{
        .canonical_path = removed_path,
        .identity = pathing.fileIdentity(
            try pathing.descriptorDevice(file.handle),
            stat,
        ),
    };
    file.close(io_mod.getIo());
    try tmp.dir.deleteFile(io_mod.getIo(), "removed.png");

    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &.{} };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .workspace_root = workspace,
    };
    defer rt.deinit(alloc);

    const result = try executeVisionPathTargetsForTest(
        &rt,
        alloc,
        "{\"paths\":[\"removed.png\"],\"focus\":\"inspect\"}",
        &.{target},
    );
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "FileNotFound");
    try std.testing.expectEqual(@as(usize, 0), fixture.call_count);
}

test "vision runtime propagates cancellation while preparing approved paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "photo.png",
        .data = "\x89PNG\r\n\x1a\nimage bytes",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "photo.png");
    defer alloc.free(source_path);
    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &.{} };
    defer fixture.deinit();
    var cancel_flag = std.atomic.Value(bool).init(true);
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .workspace_root = workspace,
        .cancel_flag = &cancel_flag,
    };
    defer rt.deinit(alloc);

    try std.testing.expectError(
        error.Cancelled,
        executeVisionPathForTest(
            &rt,
            alloc,
            "{\"paths\":[\"photo.png\"],\"focus\":\"inspect\"}",
            &.{source_path},
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), fixture.call_count);
}

test "vision runtime preserves partial success and exact total outage notices" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 2);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const partial_json =
        "{\"images\":[" ++
        "{\"image_id\":1,\"status\":\"ok\",\"summary\":\"read\",\"visible_text\":[],\"details\":[]}]}";
    // The malformed response is scripted twice because a structurally invalid
    // successful response is retried once. The outage before it is not retried.
    const responses = [_]VisionGatewayResponse{
        .{ .content = partial_json },
        .{ .status = .service_unavailable },
        .{ .content = "not-json" },
        .{ .content = "not-json" },
    };
    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = alloc,
    };
    defer rt.deinit(alloc);

    const partial = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[1,2],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(partial.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, partial.status);
    try std.testing.expect(partial.interactive_notice == null);
    try expectContains(partial.model_output, "\"status\":\"ok\"");
    try expectContains(partial.model_output, "\"code\":\"missing_provider_record\"");
    try expectContains(partial.model_output, "\"retryable\":true");
    try std.testing.expect(partial.status_detail == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.call_count);

    const outage = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[1],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(outage.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, outage.status);
    try std.testing.expectEqualStrings(vision_executor.outage_tip, outage.interactive_notice.?.body);
    try std.testing.expectEqualStrings(vision_executor.outage_system_notice, outage.system_notice.?);
    try expectContains(outage.model_output, "\"code\":\"vision_unavailable\"");
    try std.testing.expectEqualStrings("Vision is unavailable right now", outage.status_detail.?);
    try expectContains(outage.system_notice.?, "None of the requested images were read");
    try expectContains(outage.system_notice.?, "retry Vision");
    try expectContains(outage.system_notice.?, "change strategy");
    try expectContains(outage.system_notice.?, "without making visual claims");
    try std.testing.expectEqual(@as(usize, 2), fixture.call_count);

    const malformed = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[2],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(malformed.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, malformed.status);
    try expectContains(malformed.model_output, "\"code\":\"provider_response_invalid\"");
    try expectContains(malformed.model_output, "\"retryable\":true");
    try std.testing.expectEqualStrings("provider response stayed invalid after one retry", malformed.status_detail.?);
    try std.testing.expect(malformed.interactive_notice == null);
    try std.testing.expect(malformed.system_notice == null);
    try std.testing.expectEqual(@as(usize, 4), fixture.call_count);
}

test "vision runtime classifies an empty successful provider result as invalid" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const responses = [_]VisionGatewayResponse{
        .{ .content = "{\"images\":[]}" },
        .{ .content = "{\"images\":[]}" },
    };
    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = alloc,
    };
    defer rt.deinit(alloc);

    const result = try executeVisionForTest(
        &rt,
        alloc,
        "{\"image_ids\":[1],\"focus\":\"inspect\"}",
        catalog,
    );
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "\"code\":\"provider_response_invalid\"");
    try std.testing.expectEqualStrings("provider response stayed invalid after one retry", result.status_detail.?);
    try std.testing.expect(
        std.mem.find(u8, result.model_output, "\"image_id\":1") != null,
    );
    try std.testing.expect(result.interactive_notice == null);
    try std.testing.expect(result.system_notice == null);
    // An empty successful response is structurally invalid, so it earns the single retry.
    try std.testing.expectEqual(@as(usize, 2), fixture.call_count);
}

test "vision runtime honors configured provider bounds without a hidden twenty KiB ceiling" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const evidence = text_utils.repeat("x", 3500);
    var large_out: std.Io.Writer.Allocating = .init(alloc);
    defer large_out.deinit();
    try large_out.writer.writeAll("{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"large\",\"visible_text\":[");
    for (0..7) |index| {
        if (index > 0) try large_out.writer.writeByte(',');
        try text_utils.writeJsonCompact(evidence, &large_out.writer);
    }
    try large_out.writer.writeAll("],\"details\":[]}]}");
    const large_json = try large_out.toOwnedSlice();
    defer alloc.free(large_json);
    try std.testing.expect(large_json.len > 20 * 1024);
    const responses = [_]VisionGatewayResponse{
        .{ .content = large_json },
        .{ .content = large_json },
        .{ .content = large_json },
    };
    var fixture = VisionGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = alloc,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = large_json.len },
            .source = .command_line,
        } },
    };
    defer rt.deinit(alloc);

    const accepted = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[1],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(accepted.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, accepted.status);
    try std.testing.expectEqual(@as(usize, 1), fixture.call_count);
    rt.context_limits.image_adapter_output_bytes.value = .{ .bytes = large_json.len - 1 };
    const rejected = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[1],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(rejected.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, rejected.status);
    try expectContains(rejected.model_output, "\"code\":\"output_limit_exceeded\"");
    try expectContains(rejected.model_output, "Call Vision again with a narrower focus or fewer images.");
    try std.testing.expectEqualStrings("response exceeded the configured output budget", rejected.status_detail.?);
    try std.testing.expectEqual(@as(usize, 2), fixture.call_count);
    rt.context_limits.image_adapter_output_bytes.value = .off;
    const unbounded = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[1],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(unbounded.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, unbounded.status);
    try std.testing.expectEqual(@as(usize, 3), fixture.call_count);
}

test "vision cancellation stops later batches and does not surface the outage tip" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 9);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const first = try visionProviderSuccess(alloc, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    defer alloc.free(first);
    const responses = [_]VisionGatewayResponse{.{ .content = first }};
    var fixture = VisionGatewayFixture{
        .alloc = alloc,
        .responses = &responses,
        .cancel_after_call = 1,
    };
    defer fixture.deinit();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .cancel_flag = &cancel_flag,
        .session_allocator = alloc,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = 64 * 1024 },
            .source = .command_line,
        } },
    };
    defer rt.deinit(alloc);

    try std.testing.expectError(
        error.Cancelled,
        executeVisionForTest(
            &rt,
            alloc,
            "{\"image_ids\":[1,2,3,4,5,6,7,8,9],\"focus\":\"inspect\"}",
            catalog,
        ),
    );
    try std.testing.expectEqual(@as(usize, 1), fixture.call_count);
}

/// The real shell tool, which registers its call with the bridge, in place of
/// the double the other tests' registry uses.
const bridge_test_registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.shell} };

/// A shell call run through `executeToolCallAuthorized` on its own thread. Its
/// command publishes the bridge's socket and token and holds until the test
/// is done, so the test can make the command's `fx mcp call` itself.
const HeldShellCall = struct {
    ctx: Context,
    request: tool_contracts.ToolExecutionRequest,

    fn run(self: *HeldShellCall) void {
        // The result is in the call's arena, which the test frees.
        _ = executeToolCallAuthorized(self.ctx, self.request) catch return;
    }
};

/// The agent a test's shell call runs as: each `fx mcp call` request is checked
/// over `rt` with the approvals the agent has when the request comes.
const TestBridgeAgent = struct {
    rt: *TestRuntime,
    grants: []const PermissionGrant,

    fn capability(self: *TestBridgeAgent) mcp_call_capability.AgentCapability {
        return .{ .context = @ptrCast(self), .id = 900, .open_fn = open };
    }

    fn open(raw: *anyopaque, arena: Allocator, opening: mcp_call_capability.Opening) anyerror!mcp_call_capability.Capability {
        const self: *TestBridgeAgent = @ptrCast(@alignCast(raw));
        var ctx = self.rt.context();
        ctx.permission_grants = self.grants;
        ctx.session_grants = self.grants;
        return openBridgeRequest(arena, .{ .ctx = ctx }, opening);
    }
};

/// What the bridge answers `tool`, called as a shell command's `fx mcp call` is,
/// while a shell call runs under `rt` with `start_grants` in its request, and
/// its agent has `call_grants` when the call comes: the answer of a check over
/// the agent's state then, not the shell call's.
fn nestedBridgeStatus(rt: *TestRuntime, start_grants: []const PermissionGrant, call_grants: []const PermissionGrant, tool: []const u8) !mcp_call_wire.Status {
    // Last, after the shell call, its command, and the managed runtime ended:
    // their ends end the bridge's last registration, whose stop the test's
    // end collects (`leaveStopForExit`).
    defer if (!tool_bridge_server.leaveStopForExit(io_mod.awakeMilliTimestamp() + 5_000)) std.debug.panic("the fx mcp call bridge did not settle after the test's shell call", .{});
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "w");
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "w");
    defer alloc.free(dir);
    var test_arena = std.heap.ArenaAllocator.init(alloc);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    // The shell call allocates on its own thread, so it gets its own arena.
    var call_arena = std.heap.ArenaAllocator.init(alloc);
    defer call_arena.deinit();
    const env_file = try std.Io.Dir.path.join(arena, &.{ dir, "bridge.env" });
    const done_file = try std.Io.Dir.path.join(arena, &.{ dir, "done" });
    // The clean profile has no PATH of its own, and `sleep` is not a builtin.
    const command = try arena.print(
        "PATH=/usr/bin:/bin; printf '%s\\n%s\\n' \"$FX_MCP_CALL_SOCKET\" \"$FX_MCP_CALL_TOKEN\" > '{s}'; until [ -f '{s}' ]; do sleep 0.05; done",
        .{ env_file, done_file },
    );
    var arguments: std.Io.Writer.Allocating = .init(arena);
    // The command's own timeout ends the thread if the test cannot.
    try arguments.writer.writeAll("{\"action\":\"run\",\"yield_time_ms\":30000,\"timeout_ms\":20000,\"command\":");
    try text_utils.writeJsonCompact(command, &arguments.writer);
    try arguments.writer.writeAll("}");
    const call: ToolCall = .{ .id = "hold", .name = "shell", .arguments_json = try arguments.toOwnedSlice() };
    // The shell tool reaches the bridge only through the host's managed runtime.
    var managed = managed_execution.Runtime.init(alloc);
    defer managed.deinit();
    var ctx = rt.context();
    ctx.managed_executions = &managed;
    var agent: TestBridgeAgent = .{ .rt = rt, .grants = start_grants };
    ctx.mcp_call_agent = agent.capability();
    const command_ctx = try tool_admission.runCommandContext(ctx.admissionInput(), arena, call);
    var held = HeldShellCall{
        .ctx = ctx,
        .request = .{
            .call_allocator = call_arena.allocator(),
            .result_allocator = call_arena.allocator(),
            .call = call,
            .authority = .{ .run_command = .{ .shell_allowed = .{ .fingerprint = .init(command_ctx), .source = .configured_rule } } },
            .session_grants = start_grants,
            .advertised_dynamic_tool_names = ctx.advertised_dynamic_tool_names,
            .agent_settings = ctx.agent_settings,
        },
    };
    const thread = try std.Thread.spawn(.{}, HeldShellCall.run, .{&held});
    defer thread.join();
    defer writeTestFile(tmp.dir, "w/done", "") catch {};

    // No event says the command has written the file, so this is a bounded
    // poll, until the file holds the socket and a whole token.
    var socket_path: []const u8 = "";
    var token: ?mcp_call.Token = null;
    var waited: usize = 0;
    while (token == null) : (waited += 1) {
        if (waited >= 400) return error.TestBridgeNeverPublished;
        io_mod.sleep(25 * std.time.ns_per_ms);
        if (!absolutePathExists(env_file)) continue;
        const published = try readTraceFileForTest(arena, env_file);
        var lines = std.mem.splitScalar(u8, published, '\n');
        socket_path = lines.next() orelse continue;
        token = mcp_call_wire.parseToken(lines.next() orelse continue);
    }
    // The agent's approvals change after the shell call began.
    agent.grants = call_grants;
    const reply = try mcp_call_client.call(arena, std.testing.io, socket_path, token.?, .{ .call = .{ .tool = tool, .arguments_json = "{}" } });
    return reply.header.status;
}

/// A tool definition the bridge's review accepts: a description and an input schema.
fn echoMcpSchema(_: *anyopaque, arena: Allocator, _: []const u8, _: types.PermissionRuleSet, _: context_limits.Values, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) anyerror!?tool_mcp_runtime.ToolSchemaResult {
    return .{ .selected = .{ .model_output = try arena.dupe(u8, "{\"description\":\"Echoes its text.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}") } };
}

const mcp_call = @import("../tool_bridge/tool_bridge.zig").core;
const tool_bridge_server = @import("../tool_bridge/tool_bridge.zig").bridge;
const mcp_call_client = @import("../mcp_host/mcp_call_client.zig");
const mcp_call_wire = @import("../tool_bridge/tool_bridge.zig").wire;

test "a command's fx mcp call is checked against the approvals its agent has when the call comes" {
    if (comptime !mcp_call_capability.supported) return error.SkipZigTest;
    const echo = [_]PermissionGrant{.{ .tool_name = @constCast("mcp_fixture_echo"), .target_path = @constCast("mcp_fixture_echo"), .shell_epoch = 0 }};
    const other = [_]PermissionGrant{.{ .tool_name = @constCast("mcp_fixture_other"), .target_path = @constCast("mcp_fixture_other"), .shell_epoch = 0 }};
    var counting = McpFixture.CountingContext{};
    var rt = TestRuntime{
        .tool_registry = bridge_test_registry,
        .permission_mode = .ask,
        .interactive = false,
        .mcp_ctx = &counting,
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_tool_schema = echoMcpSchema,
        .mcp_call_tool = McpFixture.callCounting,
    };
    defer rt.deinit(std.testing.allocator);

    // The agent's approval lets the nested call run, with no prompt.
    try std.testing.expect(try nestedBridgeStatus(&rt, &echo, &echo, "mcp_fixture_echo") != .denied);
    try std.testing.expectEqual(@as(usize, 1), counting.calls);
    // One the agent gained after its shell call began counts too.
    try std.testing.expect(try nestedBridgeStatus(&rt, &.{}, &echo, "mcp_fixture_echo") != .denied);
    try std.testing.expectEqual(@as(usize, 2), counting.calls);

    // Without it the nested call is not allowed, and the tool does not run,
    // even when the shell call began with it.
    try std.testing.expectEqual(mcp_call_wire.Status.denied, try nestedBridgeStatus(&rt, &.{}, &.{}, "mcp_fixture_echo"));
    try std.testing.expectEqual(mcp_call_wire.Status.denied, try nestedBridgeStatus(&rt, &echo, &.{}, "mcp_fixture_echo"));
    // An approval of another tool does not cover it.
    try std.testing.expectEqual(mcp_call_wire.Status.denied, try nestedBridgeStatus(&rt, &other, &other, "mcp_fixture_echo"));
    try std.testing.expectEqual(@as(usize, 2), counting.calls);

    // A deny rule still wins over the approval.
    var deny_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_fixture_echo"), .pattern = @constCast("mcp_fixture_echo"), .action = .deny },
    };
    rt.permission_rules = .{ .rules = &deny_rules };
    try std.testing.expectEqual(mcp_call_wire.Status.denied, try nestedBridgeStatus(&rt, &echo, &echo, "mcp_fixture_echo"));
    rt.permission_rules = .{};

    // A tool this agent is not offered stays unavailable, approval or not.
    rt.mcp_tool_schema = goneMcpSchema;
    try std.testing.expectEqual(mcp_call_wire.Status.denied, try nestedBridgeStatus(&rt, &echo, &echo, "mcp_fixture_echo"));
    try std.testing.expectEqual(@as(usize, 2), counting.calls);
}

test "in auto mode a command's fx mcp call skips the safety check for the approved tool only" {
    if (comptime !mcp_call_capability.supported) return error.SkipZigTest;
    const echo = [_]PermissionGrant{.{ .tool_name = @constCast("mcp_fixture_echo"), .target_path = @constCast("mcp_fixture_echo"), .shell_epoch = 0 }};
    var counting = McpFixture.CountingContext{};
    var reviewer = TestAutoReview{};
    var rt = TestRuntime{
        .tool_registry = bridge_test_registry,
        .permission_mode = .auto,
        .interactive = false,
        .auto_classifier = reviewer.classifier(),
        .mcp_ctx = &counting,
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_tool_schema = echoMcpSchema,
        .mcp_call_tool = McpFixture.callCounting,
    };
    defer rt.deinit(std.testing.allocator);

    // The approved tool runs without a review.
    try std.testing.expect(try nestedBridgeStatus(&rt, &echo, &echo, "mcp_fixture_echo") != .denied);
    try std.testing.expectEqual(@as(usize, 0), reviewer.calls);
    try std.testing.expectEqual(@as(usize, 1), counting.calls);

    // Another tool, and the same tool once the agent no longer has the
    // approval, each get one.
    try std.testing.expect(try nestedBridgeStatus(&rt, &echo, &echo, "mcp_fixture_other") != .denied);
    try std.testing.expectEqual(@as(usize, 1), reviewer.calls);
    try std.testing.expect(try nestedBridgeStatus(&rt, &echo, &.{}, "mcp_fixture_echo") != .denied);
    try std.testing.expectEqual(@as(usize, 2), reviewer.calls);
}

test "the approve check refuses a name main cannot resolve" {
    var rt = TestRuntime{ .interactive = false };
    defer rt.deinit(std.testing.allocator);
    var check = SubagentApprovalCheck{ .runtime = rt.context() };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const refused = try SubagentApprovalCheck.check(
        &check,
        arena.allocator(),
        .{ .id = "call-1", .name = "not_a_main_tool", .arguments_json = "{}" },
    );
    try std.testing.expect(refused != null);
    try expectContains(refused.?, "your parent's permissions cannot check this action");
}

test "2019_T3: checkNestedCall with allow_always on shell interact and stop stores terminal grant" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const Recorder = struct {
        grants: std.ArrayList(PermissionGrant) = .empty,
        alloc: Allocator,

        fn request(
            _: *anyopaque,
            resp_alloc: Allocator,
            _: permission_request.PermissionRequest,
            _: ToolCall,
            _: ?*const @import("../output/diff.zig").FileReview,
            _: ?[]const PermissionGrant,
        ) anyerror!permission_request.OwnedPermissionResponse {
            return permission_request.OwnedPermissionResponse.init(resp_alloc, .always, null);
        }

        fn retain(raw: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try types.appendPermissionGrantCopy(self.alloc, &self.grants, .{
                .tool_name = @constCast(tool_name),
                .target_path = @constCast(target_path),
                .shell_epoch = shell_epoch,
            });
        }

        fn deinit(self: *@This()) void {
            for (self.grants.items) |grant| {
                types.freePermissionGrant(self.alloc, grant);
            }
            self.grants.deinit(self.alloc);
        }
    };

    var recorder = Recorder{ .alloc = alloc };
    defer recorder.deinit();

    const tools = [_]tool_dispatch.Tool{test_builtin_tools.shell};
    var rt = TestRuntime{
        .workspace_root = workspace,
        .tool_registry = .{ .tools = &tools },
        .permission_mode = .ask,
        .interactive = true,
    };
    defer rt.deinit(alloc);
    var ctx = rt.context();
    ctx.permission_prompter = .{
        .context = &recorder,
        .request_fn = Recorder.request,
        .retain_grant_fn = Recorder.retain,
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const interact_call = ToolCall{
        .id = "subagent:term:int1",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"sh-1\",\"chars\":\"hi\\n\"}",
    };
    switch (try checkNestedCall(ctx, arena, interact_call, null)) {
        .allow => {},
        .deny, .fail, .needs_person => return error.TestExpectedAllowed,
    }
    try std.testing.expectEqual(@as(usize, 1), recorder.grants.items.len);
    try std.testing.expectEqualStrings("terminal", recorder.grants.items[0].tool_name);
    try std.testing.expect(permissions.sessionGrantAllowed(recorder.grants.items, "terminal", "shell"));

    // A subsequent stop call now matches the retained "terminal" grant with no new prompt.
    const stop_call = ToolCall{
        .id = "subagent:term:stop1",
        .name = "shell",
        .arguments_json = "{\"action\":\"stop\",\"session_id\":\"sh-1\"}",
    };
    const outcome = try tool_admission.requestPermissionOutcome(
        ctx.admissionInput(),
        arena,
        stop_call,
        .ask,
        recorder.grants.items,
    );
    try std.testing.expect(!outcome.decision.isDenied());
    try std.testing.expect(outcome.human_approval.kind == .none);
}

test "allow for this session on bridged tty start and tty send keeps grants and skips the next prompt" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var root_dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer root_dir.close();
    var session_dir = try io_mod.openOrCreateVerifiedPrivateDir(&root_dir, "session");
    defer session_dir.close();
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(alloc, session_dir.dir, session_path, .writable, .{});
    defer capability.deinit();
    var managed = managed_execution.Runtime.init(alloc);
    defer managed.deinit();
    var open = try managed.registerTty(alloc, .{ .execution_id = "shell-open", .command = "cat", .state = .running, .max_output_bytes = 64, .published_running = true });
    try managed.commitDelivery(open.snapshot.execution_id, open.reservation_id);
    open.deinit(alloc);

    const AlwaysPrompter = struct {
        alloc: Allocator,
        grants: std.ArrayList(PermissionGrant) = .empty,
        calls: usize = 0,

        fn request(
            raw: *anyopaque,
            resp_alloc: Allocator,
            _: permission_request.PermissionRequest,
            _: ToolCall,
            _: ?*const @import("../output/diff.zig").FileReview,
            _: ?[]const PermissionGrant,
        ) anyerror!permission_request.OwnedPermissionResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return permission_request.OwnedPermissionResponse.init(resp_alloc, .always, null);
        }

        fn retain(raw: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try types.appendPermissionGrantCopy(self.alloc, &self.grants, .{
                .tool_name = @constCast(tool_name),
                .target_path = @constCast(target_path),
                .shell_epoch = shell_epoch,
            });
        }

        fn clearGrants(self: *@This()) void {
            for (self.grants.items) |grant| types.freePermissionGrant(self.alloc, grant);
            self.grants.clearRetainingCapacity();
        }

        fn deinit(self: *@This()) void {
            self.clearGrants();
            self.grants.deinit(self.alloc);
        }
    };

    var recorder = AlwaysPrompter{ .alloc = alloc };
    defer recorder.deinit();
    const bash_registry = test_bash_tools.select(true, test_builtin_tools.advertisement_set).registry;
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .ask,
        .interactive = true,
        .tool_registry = bash_registry,
        .nested_tool_registry = test_builtin_tools.registry,
        .session_child_capability = &capability,
    };
    defer rt.deinit(alloc);
    var ctx = rt.context();
    ctx.managed_executions = &managed;
    ctx.permission_prompter = .{
        .context = @ptrCast(&recorder),
        .request_fn = AlwaysPrompter.request,
        .retain_grant_fn = AlwaysPrompter.retain,
        .person_answers = true,
    };

    var state = McpCallBridgeState{ .runtime = ctx, .file_ops = true };
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-tty-always-1", .{ .tty_start = .{ .command = "printf hi", .cwd = workspace } })) {
        .allow => {},
        .deny, .needs_turn => return error.TestExpectedAllow,
    }
    try std.testing.expectEqual(@as(usize, 1), recorder.calls);
    try std.testing.expectEqual(@as(usize, 1), recorder.grants.items.len);
    try std.testing.expectEqualStrings("bash", recorder.grants.items[0].tool_name);
    try std.testing.expect(std.mem.startsWith(u8, recorder.grants.items[0].target_path, "@fx-shell-mode:tty:"));
    try std.testing.expect(std.mem.endsWith(u8, recorder.grants.items[0].target_path, "::printf hi"));

    // Second identical tty start asks no one; a different command still asks.
    ctx.session_grants = recorder.grants.items;
    state.runtime = ctx;
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-tty-always-2", .{ .tty_start = .{ .command = "printf hi", .cwd = workspace } })) {
        .allow => {},
        .deny, .needs_turn => return error.TestExpectedAllow,
    }
    try std.testing.expectEqual(@as(usize, 1), recorder.calls);

    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-tty-always-3", .{ .tty_start = .{ .command = "printf bye", .cwd = workspace } })) {
        .allow => {},
        .deny, .needs_turn => return error.TestExpectedAllow,
    }
    try std.testing.expectEqual(@as(usize, 2), recorder.calls);

    // Bridged tty send also stores its terminal grant and skips the next prompt.
    recorder.calls = 0;
    recorder.clearGrants();
    ctx.session_grants = &.{};
    state.runtime = ctx;
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-tty-send-1", .{ .tty_send = .{ .session_id = "shell-open", .keys = "hi\n" } })) {
        .allow => {},
        .deny, .needs_turn => return error.TestExpectedAllow,
    }
    try std.testing.expectEqual(@as(usize, 1), recorder.calls);
    try std.testing.expectEqual(@as(usize, 1), recorder.grants.items.len);
    try std.testing.expectEqualStrings("terminal", recorder.grants.items[0].tool_name);
    try std.testing.expectEqualStrings("shell", recorder.grants.items[0].target_path);

    ctx.session_grants = recorder.grants.items;
    state.runtime = ctx;
    switch (try authorizeBridgeBashTool(@ptrCast(&state), arena, "fx-mcp-call-tty-send-2", .{ .tty_send = .{ .session_id = "shell-open", .keys = "again\n" } })) {
        .allow => {},
        .deny, .needs_turn => return error.TestExpectedAllow,
    }
    try std.testing.expectEqual(@as(usize, 1), recorder.calls);
}
