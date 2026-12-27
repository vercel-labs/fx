const std = @import("std");
const build_options = @import("build_options");
const experiment_build = @import("../config/experiment_build.zig");
const host_target = @import("../hosts/target.zig");
const intercom = @import("../intercom/intercom.zig");
const lexical_relevance = @import("../shared/lexical_relevance.zig");
const observation = @import("../agent/runtime/observation.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const tool_repair = @import("../tool_repair/tool_repair.zig");
const command_admission = @import("../permissions/command_admission.zig");
const sandbox_policy = @import("../runner/runner.zig");
const core_permissions = @import("../permissions/permissions.zig");
const core_types = @import("../shared/types.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const command_environment = @import("../execution/command_environment.zig");
const child_env = @import("../child_env/child_env.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const io_mod = @import("../shared/io.zig");
const message = @import("../shared/message.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const permission_gate = @import("../permissions/permission_gate.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const read_tracker_mod = @import("../workspace/read_tracker.zig");
const session_child_store = @import("../session/session_child_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const command_runner = @import("../execution/command_runner.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const monitor = @import("../monitor/monitor.zig");
const subagent_tool_provider = @import("../subagent/tool_provider.zig");
const text_utils = @import("../shared/text_utils.zig");
const web_fetch_runtime = @import("web_fetch_runtime.zig");
const web_fetch_artifacts = @import("../session/web_fetch_artifacts.zig");
const model_tool_schema = @import("model_tool_schema.zig");
const mcp_tool_words = @import("../mcp/tool_words.zig");
const host = @import("../hosts/host.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const tool_result_limits = @import("tool_result_limits.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const mcp_call_capability = @import("../tool_bridge/tool_bridge.zig").capability;
const web_search_contract = @import("web_search_contract.zig");
const context_limits = @import("../config/context_limits.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const tool_args = @import("tool_args.zig");
const tool_presentation = @import("tool_presentation.zig");
const result_commit = @import("result_commit.zig");

const Allocator = std.mem.Allocator;

/// Backs the scratch of a helper that has no `DispatchContext.scratch_allocator`,
/// such as a presentation helper's argument parse or the startup-file check
/// of a finished call. Its callers often hold only the turn's arena, which
/// frees nothing until the turn ends; this one frees when the helper returns,
/// and is thread-safe. Tests use the leak-checking allocator.
pub const presentation_scratch_allocator: Allocator = if (@import("builtin").is_test)
    std.testing.allocator
else
    std.heap.c_allocator;

const default_ignored_list_entries = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "node_modules",
    ".next",
    "dist",
    "build",
    "coverage",
    "target",
};
pub const default_max_list_entries: usize = 100;
const default_max_read_file_bytes: usize = 50 * 1024;
pub const default_read_file_lines: usize = 400;
pub const default_max_read_file_lines: usize = 1000;
pub const default_max_read_file_line_len: usize = 2000;

pub const session_message_supported = experiment_build.native and build_options.builtin_tools and !host_target.is_wasm;
pub const session_message_unavailable_message =
    "{\"ok\":false,\"status\":\"failed\",\"message_id\":\"\",\"detail\":\"session_message is unavailable in this session.\",\"retryable\":false}";

/// Per-instance capability handle for `session_message`. Always `null` for
/// subagents, `fx ask`, ACP, libfx, or when `experimental.walkie_talkie` is off.
pub const SessionMessageHandle = if (session_message_supported) struct {
    ctx: *anyopaque,
    /// Calling session's validated id (borrowed for the duration of the call).
    self_id: []const u8,
    /// Optional monotonic latch updated when `list` sees at least one peer.
    peer_seen: ?*std.atomic.Value(bool) = null,
    /// Copies scope/host metadata under the host's leaf lock. Returns `false`
    /// if intercom is disabled, closed, or unavailable.
    info_fn: *const fn (ctx: *anyopaque, io: std.Io, out: *intercom.ToolInfo) bool,
    /// Opens an independent descriptor for `scope`; caller closes `.dir`.
    open_scope_fn: *const fn (ctx: *anyopaque, io: std.Io, scope: []const u8) intercom.OpenScopeResult,
    /// Evaluates idempotency, mute, hop limit, and pair cap atomically.
    prepare_send_fn: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        self_id: []const u8,
        to_id: []const u8,
        message_id: []const u8,
        payload_hash: [32]u8,
        is_peer_turn: bool,
    ) intercom.SendPreflight,
    /// Stores `receipt` in the per-session 256-entry LRU and, when
    /// `count_outbound` is true, records the outbound message in `PeerGuardState`.
    record_send_fn: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        self_id: []const u8,
        receipt: intercom.SentReceipt,
        count_outbound: bool,
    ) void,
    /// Looks up one tracked sent receipt by caller `message_id`.
    find_receipt_fn: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        self_id: []const u8,
        message_id: []const u8,
    ) ?intercom.SentReceipt,
    /// Copies up to `out.len` most recent sent receipts, newest first.
    recent_receipts_fn: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        self_id: []const u8,
        out: []intercom.SentReceipt,
    ) usize,

    pub fn info(self: @This(), io: std.Io, out: *intercom.ToolInfo) bool {
        return self.info_fn(self.ctx, io, out);
    }

    pub fn openScope(self: @This(), io: std.Io, scope: []const u8) intercom.OpenScopeResult {
        return self.open_scope_fn(self.ctx, io, scope);
    }

    pub fn prepareSend(
        self: @This(),
        io: std.Io,
        to_id: []const u8,
        message_id: []const u8,
        payload_hash: [32]u8,
        is_peer_turn: bool,
    ) intercom.SendPreflight {
        return self.prepare_send_fn(self.ctx, io, self.self_id, to_id, message_id, payload_hash, is_peer_turn);
    }

    pub fn recordSend(self: @This(), io: std.Io, receipt: intercom.SentReceipt, count_outbound: bool) void {
        self.record_send_fn(self.ctx, io, self.self_id, receipt, count_outbound);
    }

    pub fn findReceipt(self: @This(), io: std.Io, message_id: []const u8) ?intercom.SentReceipt {
        return self.find_receipt_fn(self.ctx, io, self.self_id, message_id);
    }

    pub fn recentReceipts(self: @This(), io: std.Io, out: []intercom.SentReceipt) usize {
        return self.recent_receipts_fn(self.ctx, io, self.self_id, out);
    }

    pub fn notePeerSeen(self: @This()) void {
        if (self.peer_seen) |flag| flag.store(true, .release);
    }
} else void;

pub const web_search_unavailable_message = "web_search is unavailable: no local runtime with a configured Gateway transport policy is installed";
const terminal_unavailable_message =
    "{\"error\":{\"tool\":\"shell\",\"code\":\"unsupported_host\",\"retryable\":false}}";
const terminal_saved_session_required_message =
    "TTY shell actions require a saved fx session.";
const terminal_saved_session_required_suggestion =
    "Use shell.run with tty=false, or rerun without --no-save.";

pub const ToolCapabilities = struct {
    web_search_runtime_ready: bool = false,
    terminal: host.TerminalSupport = .unsupported,

    pub fn for_host(host_capabilities: host.Capabilities) ToolCapabilities {
        return .{ .terminal = host_capabilities.terminal };
    }

    pub fn terminalAvailable(self: ToolCapabilities) bool {
        return self.terminal.isSupported();
    }
};

/// Where a web search call's progress shows: `on_progress` gets the call's
/// id and each change.
pub const WebSearchProgressSink = struct {
    context: *anyopaque,
    on_progress: *const fn (context: *anyopaque, tool_call_id: []const u8, progress: core_types.WebSearchProgress) void,
};

/// Where a web fetch call's progress shows: `on_progress` gets the call's id
/// and each change.
pub const WebFetchProgressSink = struct {
    context: *anyopaque,
    on_progress: *const fn (context: *anyopaque, tool_call_id: []const u8, progress: core_types.WebFetchProgress) void,
};

const WebSearchBackendFn = *const fn (
    *anyopaque,
    DispatchContext,
    web_search_contract.Request,
) anyerror!web_search_contract.ExecutionOutput;

pub const WebSearchBackend = struct {
    ctx: *anyopaque,
    execute_fn: WebSearchBackendFn,

    pub fn execute(
        self: WebSearchBackend,
        ctx: DispatchContext,
        request: web_search_contract.Request,
    ) !web_search_contract.ExecutionOutput {
        return self.execute_fn(self.ctx, ctx, request);
    }
};

const VisionProviderFn = *const fn (
    ?*anyopaque,
    DispatchContext,
    ToolInput,
) DispatchError!ToolResult;

const VisionProvider = struct {
    ctx: ?*anyopaque = null,
    execute_fn: VisionProviderFn,

    pub fn execute(
        self: VisionProvider,
        ctx: DispatchContext,
        input: ToolInput,
    ) DispatchError!ToolResult {
        return self.execute_fn(self.ctx, ctx, input);
    }
};

const ContextNoticeSinkFn = *const fn (?*anyopaque, []const u8) error{OutOfMemory}!void;

/// Erased, owned typed input decoded by a concrete tool.
pub const ToolInput = struct {
    ptr: *anyopaque,
    deinit_fn: *const fn (ptr: *anyopaque, alloc: Allocator) void,

    /// Casts the erased input back to the tool's concrete input type.
    pub fn as(self: ToolInput, comptime T: type) *T {
        return @ptrCast(@alignCast(self.ptr));
    }

    /// Frees the concrete input through the tool-provided destructor.
    pub fn deinit(self: ToolInput, alloc: Allocator) void {
        self.deinit_fn(self.ptr, alloc);
    }
};

/// Owned success or failure text returned by a tool call.
pub const ToolResult = union(enum) {
    success: []u8,
    failure: []u8,
    rich: struct { text: []u8, images: []core_types.ToolImage, is_error: bool = false },

    /// Frees the owned result text and media.
    pub fn deinit(self: ToolResult, alloc: Allocator) void {
        switch (self) {
            .success => |body| alloc.free(body),
            .failure => |body| alloc.free(body),
            .rich => |content| {
                alloc.free(content.text);
                core_types.freeToolImages(alloc, content.images);
            },
        }
    }

    pub fn intoAuthorized(self: ToolResult) AuthorizedDispatchResult {
        return switch (self) {
            .success => |body| .{ .status = .success, .body = body },
            .failure => |body| .{ .status = .failure, .body = body },
            .rich => |content| .{ .status = if (content.is_error) .failure else .success, .body = content.text, .images = content.images },
        };
    }
};

pub const ModelContentKind = enum { ordinary, complete_skill };

/// Arguments: context, allocator, tool name, the model's call id, arguments
/// JSON, result limit, and cancel flag.
const HostToolProviderFn = *const fn (
    *anyopaque,
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    usize,
    ?*std.atomic.Value(bool),
) DispatchError!ToolResult;

pub const HostToolProvider = struct {
    context: *anyopaque,
    call_fn: HostToolProviderFn,

    pub fn call(
        self: HostToolProvider,
        alloc: Allocator,
        name: []const u8,
        call_id: []const u8,
        arguments_json: []const u8,
        max_result_bytes: usize,
        cancel_flag: ?*std.atomic.Value(bool),
    ) DispatchError!ToolResult {
        return self.call_fn(
            self.context,
            alloc,
            name,
            call_id,
            arguments_json,
            max_result_bytes,
            cancel_flag,
        );
    }
};

/// Result of decoding a raw JSON argument buffer into a typed input.
pub const DecodeResult = union(enum) {
    input: ToolInput,
    failure: []u8,
};

/// Errors that stop local dispatch before a model-recoverable result is built.
pub const DispatchError = std.json.ParseError(std.json.Scanner) || error{
    OutOfMemory,
    InvalidToolArguments,
    InvalidPath,
    FileNotFound,
    HomeNotSet,
    PathOutsideWorkspace,
    WorkspaceUnavailable,
    Cancelled,
    /// The terminal hung up at an MCP question the call asked (RULES P2). The turn ends.
    TerminalHungUp,
};

/// Core-owned execution backend used by the registered run_command callback.
pub const RunCommandRequest = struct {
    command: []const u8,
    resolved_cwd: []const u8,
    environment: command_environment.Environment,
    timeout_ms: u64,
};

const RunCommandBackendFn = *const fn (
    ?*anyopaque,
    DispatchContext,
    RunCommandRequest,
) DispatchError!ToolResult;

const RunCommandBackend = struct {
    ctx: ?*anyopaque = null,
    execute_fn: RunCommandBackendFn,

    pub fn execute(
        self: RunCommandBackend,
        ctx: DispatchContext,
        request: RunCommandRequest,
    ) DispatchError!ToolResult {
        return self.execute_fn(self.ctx, ctx, request);
    }
};

/// The tool context's values that remote setup reads for a shell run. The
/// session key is null unless setup is allowed, and the turn id scopes a decline mark.
pub const RemoteSetupContext = struct {
    allowed: bool = false,
    session_key: ?[]const u8 = null,
    turn_id: u64 = 0,
};

/// Context shared by core tool dispatch, validation, and execution.
pub const DispatchContext = struct {
    allocator: Allocator,
    permission_mode: permission_gate.PermissionMode = .ask,
    permission_decider: ?PermissionDecider = null,
    execution_authority: ?command_admission.ToolExecutionAuthority = null,
    /// The sandbox policy a shell run is placed with. Null runs every command here.
    sandbox_policy: ?*const sandbox_policy.Policy = null,
    /// What a remote run needs to set up remote. The default fails closed: no setup, so a run that needs it is refused (E10).
    remote_setup: RemoteSetupContext = .{},
    workspace_root: []const u8 = "",
    access_scope: ?workspace_access.AccessScope = null,
    ignored_list_entries: []const []const u8 = &default_ignored_list_entries,
    max_list_entries: usize = default_max_list_entries,
    max_read_file_bytes: usize = default_max_read_file_bytes,
    max_read_file_lines: usize = default_max_read_file_lines,
    max_read_file_line_len: usize = default_max_read_file_line_len,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    max_command_output_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    skills_dir: []const u8 = "",
    skill_locations: ?*const skill_contract.Locations = null,
    context_limits: context_limits.Values = .{},
    read_tracker: ?*read_tracker_mod.ReadTracker = null,
    change_tracker: ?*change_tracker.ChangeTracker = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// Set when steering waits for this turn behind a running tool
    /// (`WorkerRuntime.tool_yield_requested`). The shell tool then stops
    /// waiting and returns its command running; it never stops the command.
    tool_yield_flag: ?*const std.atomic.Value(bool) = null,
    /// Set when a later ready call in the same assistant batch is still slated
    /// to execute, so a short captured `run` yield keeps its requested duration.
    has_trailing_ready_call: bool = false,
    output_chunk_lifecycle_id: ?core_types.ToolLifecycleId = null,
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?command_runner.CommandOutputCallback = null,
    command_artifact_dir: ?[]const u8 = null,
    managed_executions: ?*managed_execution.Runtime = null,
    /// The agent's monitors. Set only where monitors run, the terminal UI's
    /// main agent; a `monitor` call without it says so.
    monitors: ?*monitor.Registry = null,
    monitor_output: ?monitor.CaptureConfig = null,
    /// Per-instance handle for `session_message`. Always `null` when unavailable.
    session_message: if (session_message_supported) ?SessionMessageHandle else void = if (session_message_supported) null else {},
    /// Whether this call executes in a `.peer` (or peer-tainted) turn, used to
    /// increment the outbound `session_message` hop counter.
    session_message_peer_turn: bool = false,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    terminal_client: ?*terminal_client_runtime.Runtime = null,
    terminal_owner_session_id: ?[]const u8 = null,
    /// The chat the call's work belongs to, for its trace records
    /// (`diagnostics.openChat`); 0 when the caller names none.
    trace_chat: u64 = 0,
    /// What the programs that a call starts get (`child_env`). Borrowed
    /// for the call.
    program_identity: child_env.Identity = .{},
    terminal_transport_role: terminal_contracts.TransportRole = .interactive,
    lifecycle_allocator: Allocator = std.heap.c_allocator,
    /// Thread-safe allocator whose frees return memory, for work that must not
    /// outlive one call, such as a workspace scan. `allocator` is often the
    /// turn's arena, which keeps everything until the turn ends.
    scratch_allocator: Allocator = std.heap.c_allocator,
    command_timeout_ms: ?usize = null,
    captured_command_host: command_environment.Host = .native,
    run_command_backend: ?RunCommandBackend = null,
    subagent_provider: ?subagent_tool_provider.Provider = null,
    vision_provider: ?VisionProvider = null,
    host_tool_provider: ?HostToolProvider = null,
    ask_question_ctx: ?*anyopaque = null,
    /// A subagent's context: `ask_user_question` sends its questions to its
    /// parent through `subagent_provider`, never to the user.
    questions_go_to_parent: bool = false,
    observer: ?*observation.Observer = null,
    ask_question_batch: ?AskQuestionBatchFn = null,
    tool_capabilities: ToolCapabilities = .{},
    web_fetch_runtime: ?*web_fetch_runtime.Runtime = null,
    web_fetch_artifact_store: ?*web_fetch_artifacts.Store = null,
    web_fetch_artifact_error: ?anyerror = null,
    web_search_backend: ?WebSearchBackend = null,
    /// The AI Gateway routing for this call's own model requests, such as
    /// fx's web search worker (`tool_runtime.Context.gatewayRouting`).
    gateway_routing: model_capabilities.GatewayRouting = .{},
    tool_call_id: []const u8 = "",
    tool_call_name: []const u8 = "",
    /// `ToolCall.carried_by`: the tool the model called when this is the call
    /// a `toolbox {run}` carries. Null for a direct call.
    tool_call_carried_by: ?[]const u8 = null,
    /// `ToolCall.mcp_tool`: the names a host gave the MCP tool this call
    /// runs, from its catalog or the session's record, so the person's line
    /// names it after the tool went away. Borrowed for this call only.
    tool_call_mcp_tool: ?core_types.McpToolName = null,
    web_search_progress: ?WebSearchProgressSink = null,
    web_fetch_progress: ?WebFetchProgressSink = null,
    mcp_ctx: ?*anyopaque = null,
    mcp_call_tool: ?tool_mcp_runtime.CallToolFn = null,
    mcp_search_tools: ?tool_mcp_runtime.SearchToolsFn = null,
    mcp_tool_schema: ?tool_mcp_runtime.ToolSchemaFn = null,
    mcp_access: tool_mcp_runtime.Access = .unrestricted,
    /// Set for a subagent's work: whether `mcp_access` is a view from before the servers changed.
    mcp_access_changed: ?tool_mcp_runtime.AccessChangedFn = null,
    mcp_input_responder: ?tool_mcp_runtime.InputResponder = null,
    mcp_call_options: tool_mcp_runtime.CallOptions = .{},
    mcp_execution_error_sink: ?*?anyerror = null,
    /// This tool call's own permission check and MCP call, valid while it
    /// runs; `toolbox {run}` uses it (`src/core/tool_bridge/capability.zig`).
    mcp_call_capability: ?mcp_call_capability.Capability = null,
    /// What the agent lends a command's `fx mcp call` for the command's life,
    /// and where this tool call shows the rows of those calls while it follows
    /// the command. Only the shell tool uses them.
    mcp_call_agent: ?mcp_call_capability.AgentCapability = null,
    mcp_call_row: ?mcp_call_capability.RowTarget = null,
    /// The user's requests as this tool call's turn saw them, which the
    /// command's calls' automatic review trusts. Valid while this call runs.
    mcp_call_root_user_intent_context: []const u8 = "",
    mcp_call_peer_tainted: bool = false,
    /// What `toolbox {run}` runs through: the permission check and execution
    /// a direct call of the named tool gets. Valid while this call runs.
    toolbox_run: ?ToolboxRun = null,
    /// The MCP servers the toolbox menu lists, by name.
    toolbox_mcp_servers: []const []const u8 = &.{},
    /// The built-in tools the toolbox menu lists, by name.
    toolbox_behind: []const []const u8 = &.{},
    mcp_permission_rules: core_types.PermissionRuleSet = .{},
    context_notice_ctx: ?*anyopaque = null,
    on_context_notice: ?ContextNoticeSinkFn = null,
    inner_usage_sink: ?*?core_types.ToolUsage = null,
    web_search_completion_sink: ?*?core_types.WebSearchCompletion = null,
    web_fetch_completion_sink: ?*?core_types.WebFetchCompletion = null,
    tool_result_memory_sink: ?*?core_types.ToolResultMemory = null,
    model_content_kind_sink: ?*ModelContentKind = null,
    command_result_json_sink: ?*?[]const u8 = null,
    result_commit_sink: ?*?result_commit.Token = null,
    display_output_sink: ?*?[]u8 = null,
    status_detail_sink: ?*?[]u8 = null,
    yielded_for_steering_sink: ?*bool = null,
};

/// Function pointer used by ask_user_question to request live user answers.
/// It returns one answer for each question, owned by the allocator it is
/// given, or null when the user dismissed the questions.
pub const AskQuestionBatchFn = *const fn (
    ?*anyopaque,
    Allocator,
    []const core_types.QuestionBatchEntry,
) anyerror!?[][]u8;

/// A host's own way to put ask_user_question's questions to the user, such
/// as an ACP client's form.
pub const QuestionAsker = struct {
    ctx: *anyopaque,
    ask: AskQuestionBatchFn,
};

/// Function pointer used to override permission decisions in tests and callers.
const PermissionDecider = *const fn (*const Tool, ToolInput, DispatchContext) permission_gate.Decision;

/// Function pointer that decodes JSON arguments into a concrete input.
const DecodeFn = *const fn (DispatchContext, []const u8) DispatchError!DecodeResult;

/// Optional pure validation step run before the permission gate.
pub const ValidateFn = *const fn (DispatchContext, ToolInput) DispatchError!?[]u8;

/// Function pointer that executes a validated and allowed tool input.
const CallFn = *const fn (DispatchContext, ToolInput) DispatchError!ToolResult;

const RunCommandCompatibility = struct {
    matches: *const fn ([]const u8) bool,
    /// Returns success or failure text owned by `ctx.allocator`.
    execute: *const fn (DispatchContext, []const u8) DispatchError!ToolResult,
};

/// Consumes a decoded tool input and transfers its owned fields into Core's
/// canonical file-mutation contract. The caller owns the returned input and
/// must not deinitialize the consumed ToolInput.
const TakeFileMutationInputFn = *const fn (
    ToolInput,
    Allocator,
) file_mutation_contract.FileMutationInput;

/// Function pointer classifying whether an input is read-only.
const ReadsOnlyFn = *const fn (ToolInput) bool;

/// Function pointer classifying whether an input is irreversible.
const IrreversibleFn = *const fn (ToolInput) bool;

pub const ProviderAdvertisementError = std.mem.Allocator.Error || std.Io.Writer.Error || error{
    InvalidWebSearchBackend,
    WebSearchDisabled,
    ConflictingDomainFilters,
    InvalidGatewayAdvertisement,
};

const WriteProviderAdvertisementFn = *const fn (
    std.mem.Allocator,
    *std.Io.Writer,
) ProviderAdvertisementError!void;

pub const LabelArgKind = enum {
    none,
    name,
    path,
    pattern,
    url,
    command,
    description,
    source,
    resource,
    action,
    query,
    server,
    selector,
    session_id,
    /// A monitor's `id`, which names the monitor, not a shell session.
    id,
    open,
    run,
    search,
    to,
};

pub const PermissionTargetKind = core_permissions.PermissionTargetKind;

pub const ExecutorKind = enum {
    glob_files,
    grep_files,
    read_file,
    read_tool_result,
    write_file,
    edit_file,
    web_fetch,
    web_search,
    run_command,
    terminal,
    install_skill,
    subagent,
    session_message,
    ask_user_question,
    vision,
    host,
    toolbox,
    /// An MCP tool from a server, registered while it is sent or run.
    mcp_tool,
};

pub const ApprovalPolicy = enum {
    standard,
    ask_only,
    auto_deny_on_ask,
};

const RuntimeProviderKind = enum {
    none,
    run_command,
    subagent,
    vision,
};

const CapturedCommandFn = *const fn (ToolInput) bool;
/// Names the action a model call without one means, or null when it is not
/// exactly one. See `Tool.infer_action_fn`.
pub const InferActionFn = *const fn (std.json.ObjectMap) ?[]const u8;
const ProcessLocalFn = *const fn (ToolInput) bool;

pub const ToolboxDescription = union(enum) {
    definition: Definition,
    /// Why the tool can't be used now, such as its server being unavailable.
    unavailable: Unavailable,

    pub const Unavailable = struct {
        /// The model's text, with names scalar-encoded.
        model: []const u8,
        /// The plain text people see, when it differs from `model`.
        display: ?[]const u8 = null,
    };

    pub const Definition = struct {
        /// The tool's name, description, and arguments as JSON.
        json: []const u8,
        /// What a context limit cut from it, for the user, as selecting the
        /// tool reported.
        notice: ?[]const u8 = null,
    };
};

/// Whether this call's MCP view is a subagent's from before the session's
/// servers changed, so it finds none of them.
pub fn mcpViewChanged(ctx: DispatchContext) bool {
    const changed = ctx.mcp_access_changed orelse return false;
    const runtime_context = ctx.mcp_ctx orelse return false;
    return changed(runtime_context, ctx.mcp_access);
}

/// Lent by the tool runtime to each call it dispatches, for `toolbox`. The
/// agent loop runs what a `toolbox {run}` carries as its own direct call of
/// it, so a run that reaches the toolbox tool is one that can't run.
pub const ToolboxRun = struct {
    context: *anyopaque,
    /// Why `tool` can't run through toolbox: toolbox itself, a host's own
    /// tool, or nothing toolbox can find, and for an MCP tool its server's
    /// state. The model text and display text are allocated in `arena`.
    explain_texts_fn: *const fn (context: *anyopaque, arena: Allocator, tool: []const u8) anyerror!model_context_encoding.ModelAndDisplay,
    /// What `toolbox {open}` gives a tool `run` can run. Null when there is
    /// no such built-in or MCP tool.
    describe_fn: *const fn (context: *anyopaque, arena: Allocator, tool: []const u8) anyerror!?ToolboxDescription,
    /// The built-in tools behind toolbox that match `query`, best first, for
    /// `toolbox {search}`. Allocated in `arena`.
    search_fn: *const fn (context: *anyopaque, arena: Allocator, query: *const lexical_relevance.PreparedQuery) anyerror![]const ToolboxMatch,

    pub fn describe(self: ToolboxRun, arena: Allocator, tool: []const u8) anyerror!?ToolboxDescription {
        return self.describe_fn(self.context, arena, tool);
    }

    pub fn explainTexts(self: ToolboxRun, arena: Allocator, tool: []const u8) anyerror!model_context_encoding.ModelAndDisplay {
        return self.explain_texts_fn(self.context, arena, tool);
    }

    pub fn searchBuiltins(self: ToolboxRun, arena: Allocator, query: *const lexical_relevance.PreparedQuery) anyerror![]const ToolboxMatch {
        return self.search_fn(self.context, arena, query);
    }
};

/// A built-in tool behind toolbox that a search found.
pub const ToolboxMatch = struct {
    name: []const u8,
    /// Its short line, as the menu lists it.
    description: []const u8,
};

pub const CallPresentation = struct {
    activity_kind: core_types.ToolActivityKind,
    action_label: []const u8,
    completed_action_label: []const u8,
    label_arg_kind: LabelArgKind,
    label_arg_default: []const u8,
};

/// Optional call-aware presentation override. Returned strings must outlive the
/// parsed arguments supplied to the callback.
const PresentationFn = *const fn (std.json.ObjectMap) ?CallPresentation;

/// Descriptor for a core tool's model-facing metadata and runtime callbacks.
pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    model_schema: model_tool_schema.FunctionSchema,
    model_visible: bool = true,
    /// fx's own discovery or bookkeeping step rather than work the user asked
    /// for. Hosts may hide these calls.
    internal: bool = false,
    write_provider_advertisement_fn: ?WriteProviderAdvertisementFn = null,
    /// Set when the provider runs the tool instead of fx dispatch. Such a tool
    /// never reaches a call-time permission check, so advertisement is its only
    /// enforcement point and requires an already-settled allow.
    provider_executed: bool = false,
    /// A host tool whose calls may run beside neighboring calls of other such
    /// tools. A host tool that declares `writes`, or that is not idempotent
    /// and does not declare `writes: false`, leaves it unset and runs alone.
    /// Concurrency never changes a call's permission review.
    host_concurrent: bool = false,
    /// A host tool the host declares idempotent: running a call again has
    /// the effect of running it once. A journaled session starts a call of
    /// such a tool that is also concurrent without waiting for its intent to
    /// be stored.
    host_idempotent: bool = false,
    executor_kind: ExecutorKind = .read_file,
    activity_kind: core_types.ToolActivityKind = .read,
    requires_approval: bool = false,
    approval_policy: ApprovalPolicy = .standard,
    action_label: []const u8 = "Working",
    completed_action_label: []const u8 = "Completed",
    label_arg_kind: LabelArgKind = .none,
    label_arg_default: []const u8 = "",
    presentation_fn: ?PresentationFn = null,
    permission_target_kind: PermissionTargetKind = .none,
    decode: DecodeFn,
    validate: ?ValidateFn = null,
    call: CallFn,
    runtime_provider: RuntimeProviderKind = .none,
    captured_command_host: command_environment.Host = .native,
    captured_command_action: ?[]const u8 = null,
    captured_command_fn: ?CapturedCommandFn = null,
    /// The orchestrator adds the inferred action to a model call that leaves
    /// it out before the call is stored or admitted, so admission and decode
    /// read the same arguments.
    infer_action_fn: ?InferActionFn = null,
    /// The tool's own rules for validate-then-repair at intake, beyond what
    /// its schema says (`tool_input_repair.zig`).
    input_rules: tool_repair.ToolRules = .{},
    process_local_fn: ?ProcessLocalFn = null,
    cancel_if_requested_after_call: bool = false,
    run_command_compatibility: ?RunCommandCompatibility = null,
    take_file_mutation_input_fn: ?TakeFileMutationInputFn = null,
    reads_only_fn: ReadsOnlyFn,
    irreversible_fn: IrreversibleFn,
};

/// Registry for tool-like capabilities keyed by stable public name.
fn ToolRegistry(comptime Entry: type) type {
    return struct {
        const Self = @This();

        tools: []const Entry = &.{},

        /// Looks up a tool by name. Duplicate registry names are a programmer bug.
        pub fn lookup(self: Self, name: []const u8) ?*const Entry {
            for (self.tools) |*tool| {
                if (std.mem.eql(u8, tool.name, name)) return tool;
            }
            return null;
        }
    };
}

pub const Registry = ToolRegistry(Tool);

/// Returns the registered name of the visible shell tool, if one is present.
fn registeredShellToolName(registry: Registry) ?[]const u8 {
    for (registry.tools) |tool| {
        if (!tool.model_visible) continue;
        if (tool.executor_kind == .terminal or tool.executor_kind == .run_command) {
            return tool.name;
        }
    }
    return null;
}

pub fn recordFailureDisplayOutput(ctx: DispatchContext, text: ?[]u8) void {
    const plain = text orelse return;
    if (ctx.display_output_sink) |sink| {
        if (sink.*) |old| ctx.allocator.free(old);
        sink.* = plain;
    } else {
        ctx.allocator.free(plain);
    }
}

pub fn recordFailureStatusDetail(ctx: DispatchContext, text: ?[]u8) void {
    const detail = text orelse return;
    if (ctx.status_detail_sink) |sink| {
        if (sink.*) |old| ctx.allocator.free(old);
        sink.* = detail;
    } else {
        ctx.allocator.free(detail);
    }
}

pub fn failureWithScalar(
    ctx: DispatchContext,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!ToolResult {
    const pair = try model_context_encoding.formatModelAndDisplay(ctx.allocator, fmt, args);
    recordFailureDisplayOutput(ctx, pair.display);
    return .{ .failure = pair.model };
}

/// The tools a caller was offered in its request, by name: the built-in tools
/// fx sent and the MCP and host tools it advertised. Borrowed names.
pub const OfferedTools = struct {
    builtin: []const []const u8 = &.{},
    dynamic: []const []const u8 = &.{},
};

fn isShellAlias(name: []const u8) bool {
    return std.mem.eql(u8, name, "bash") or
        std.mem.eql(u8, name, "interact") or
        std.mem.eql(u8, name, "stop");
}

/// Formats the model-facing and plain display text for an unsupported tool
/// call. A call to `bash`, `interact`, or `stop` when no tool with that name
/// is registered and a visible shell tool exists adds a hint naming that shell
/// tool. Otherwise the one offered tool closest to the name, if any, is
/// suggested; fx never runs it.
pub fn unsupportedToolOutputTexts(
    alloc: Allocator,
    registry: Registry,
    offered: OfferedTools,
    name: []const u8,
) Allocator.Error!model_context_encoding.ModelAndDisplay {
    const shell_name = if (isShellAlias(name) and registry.lookup(name) == null)
        registeredShellToolName(registry)
    else
        null;
    if (shell_name) |hint| {
        return model_context_encoding.formatModelAndDisplay(
            alloc,
            "Unsupported tool: {f}. Use {f} instead.",
            .{ model_context_encoding.scalar(name), model_context_encoding.scalar(hint) },
        );
    }
    const texts = if (closestOfferedTool(offered, name)) |suggestion|
        try model_context_encoding.formatModelAndDisplay(
            alloc,
            "Unsupported tool: {f}. Did you mean {f}?",
            .{ model_context_encoding.scalar(name), model_context_encoding.scalar(suggestion) },
        )
    else
        try model_context_encoding.formatModelAndDisplay(
            alloc,
            "Unsupported tool: {f}",
            .{model_context_encoding.scalar(name)},
        );
    // A person reads an MCP tool in words, never its alias.
    if (!core_types.isMcpToolName(name)) return texts;
    errdefer texts.deinit(alloc);
    const shown = try mcp_tool_words.missingText(alloc, name, null);
    if (texts.display) |old| alloc.free(old);
    return .{ .model = texts.model, .display = shown };
}

/// The longest name `closestOfferedTool` compares, in bytes; a longer one
/// gets no suggestion.
const max_suggested_name_bytes = 128;

/// The one offered tool closest to `name`, a name fx does not know, so the
/// model can fix its call without another guess. Null when no offered tool
/// is close, or when two are equally close.
fn closestOfferedTool(offered: OfferedTools, name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > max_suggested_name_bytes) return null;
    var best: ?[]const u8 = null;
    var best_score: usize = std.math.maxInt(usize);
    var tied = false;
    for ([_][]const []const u8{ offered.builtin, offered.dynamic }) |names| {
        for (names) |candidate| {
            if (std.mem.eql(u8, candidate, name)) continue;
            const score = nameDistance(name, candidate) orelse continue;
            if (score < best_score) {
                best = candidate;
                best_score = score;
                tied = false;
            } else if (score == best_score and !std.mem.eql(u8, candidate, best.?)) {
                tied = true;
            }
        }
    }
    return if (tied) null else best;
}

/// How far `candidate` is from `name`, ignoring case and reading `-` as
/// `_`: the edits between them (insert, delete, change, or swap two
/// neighbors) when few enough for the name's length, or else 10 when the
/// shorter is the longer's start up to an `_`, so `grep` finds `grep_files`,
/// a near spelling wins, and two such starts tie. Null when neither.
fn nameDistance(name: []const u8, candidate: []const u8) ?usize {
    if (candidate.len == 0 or candidate.len > max_suggested_name_bytes) return null;
    const limit: usize = if (name.len <= 4) 1 else if (name.len <= 12) 2 else 3;
    if (editDistanceWithin(name, candidate, limit)) |edits| return edits;
    const shorter, const longer = if (name.len < candidate.len) .{ name, candidate } else .{ candidate, name };
    if (shorter.len < 3 or shorter.len == longer.len or longer[shorter.len] != '_') return null;
    for (shorter, longer[0..shorter.len]) |a, b| {
        if (nameByte(a) != nameByte(b)) return null;
    }
    return 10;
}

fn nameByte(byte: u8) u8 {
    return if (byte == '-') '_' else std.ascii.toLower(byte);
}

/// The optimal string alignment distance between `a` and `b`, read with
/// `nameByte`, or null when either exceeds `max_suggested_name_bytes` or the
/// distance is more than `limit`.
pub fn editDistanceWithin(a: []const u8, b: []const u8, limit: usize) ?usize {
    if (a.len > max_suggested_name_bytes or b.len > max_suggested_name_bytes) return null;
    if (@max(a.len, b.len) - @min(a.len, b.len) > limit) return null;
    // Row i of the table is rows[i % 3]; a swap reads row i - 2.
    var rows: [3][max_suggested_name_bytes + 1]usize = undefined;
    for (0..b.len + 1) |j| rows[0][j] = j;
    for (1..a.len + 1) |i| {
        const before = &rows[(i + 1) % 3];
        const previous = &rows[(i + 2) % 3];
        const current = &rows[i % 3];
        current[0] = i;
        var row_min = current[0];
        for (1..b.len + 1) |j| {
            const cost: usize = if (nameByte(a[i - 1]) == nameByte(b[j - 1])) 0 else 1;
            var value = @min(@min(previous[j] + 1, current[j - 1] + 1), previous[j - 1] + cost);
            if (i > 1 and j > 1 and nameByte(a[i - 1]) == nameByte(b[j - 2]) and nameByte(a[i - 2]) == nameByte(b[j - 1])) {
                value = @min(value, before[j - 2] + 1);
            }
            current[j] = value;
            row_min = @min(row_min, value);
        }
        if (row_min > limit) return null;
    }
    const distance = rows[a.len % 3][b.len];
    return if (distance <= limit) distance else null;
}

pub const ProgressLabelKind = enum {
    none,
    started,
    completed,
};

/// Classifies rendered tool progress through the registered presentation labels.
pub fn classifyProgressLabel(registry: Registry, text: []const u8) ProgressLabelKind {
    for (registry.tools) |tool| {
        if (startsWithProgressLabel(text, tool.action_label)) return .started;
        if (startsWithProgressLabel(text, tool.completed_action_label)) return .completed;
    }
    return .none;
}

fn startsWithProgressLabel(text: []const u8, label: []const u8) bool {
    if (!std.mem.startsWith(u8, text, label)) return false;
    if (text.len == label.len) return true;
    return text[label.len] == ' ';
}

const RunCommandCompatibilityMatch = struct {
    tool: *const Tool,
    compatibility: RunCommandCompatibility,
};

const RunCommandCompatibilityMatchError = error{AmbiguousRunCommandCompatibility};

pub fn matchRunCommandCompatibility(
    registry: Registry,
    command: []const u8,
) RunCommandCompatibilityMatchError!?RunCommandCompatibilityMatch {
    var matched: ?RunCommandCompatibilityMatch = null;
    for (registry.tools) |*tool| {
        const compatibility = tool.run_command_compatibility orelse continue;
        if (!compatibility.matches(command)) continue;
        if (matched != null) return error.AmbiguousRunCommandCompatibility;
        matched = .{
            .tool = tool,
            .compatibility = compatibility,
        };
    }
    return matched;
}

pub fn dispatchRunCommandCompatibility(
    ctx: DispatchContext,
    registry: Registry,
    request: RunCommandRequest,
) (DispatchError || RunCommandCompatibilityMatchError)!?ToolResult {
    if (std.meta.activeTag(request.environment) != .legacy) return null;
    const matched = (try matchRunCommandCompatibility(
        registry,
        request.command,
    )) orelse return null;
    if (std.mem.findAny(u8, request.command, "|;&\n") != null) return null;
    return try matched.compatibility.execute(ctx, request.command);
}

pub fn toolActivityKind(registry: Registry, tool_name: []const u8) core_types.ToolActivityKind {
    return if (registry.lookup(tool_name)) |tool| tool.activity_kind else unregisteredActivityKind(tool_name);
}

/// Whether a cancel that lands while the call runs makes it a cancelled
/// command, which drops its result. A command fx runs itself is one. A host
/// tool reads as a command but runs in the client, which can answer as the user
/// cancels, and that finished answer is kept like an MCP call's.
pub fn cancelMakesCommandCancelled(registry: Registry, tool_name: []const u8) bool {
    const tool = registry.lookup(tool_name) orelse return unregisteredActivityKind(tool_name) == .command;
    return tool.activity_kind == .command and tool.executor_kind != .host;
}

/// A name the registry does not hold is an MCP server's tool when it has the
/// `mcp_` prefix every MCP tool name gets, and is otherwise treated as a command.
fn unregisteredActivityKind(tool_name: []const u8) core_types.ToolActivityKind {
    return if (core_types.isMcpToolName(tool_name)) .mcp else .command;
}

pub fn staticPresentation(tool: Tool) CallPresentation {
    return .{
        .activity_kind = tool.activity_kind,
        .action_label = tool.action_label,
        .completed_action_label = tool.completed_action_label,
        .label_arg_kind = tool.label_arg_kind,
        .label_arg_default = tool.label_arg_default,
    };
}

pub fn presentationForArgs(tool: Tool, args: std.json.ObjectMap) CallPresentation {
    if (tool.presentation_fn) |resolve| {
        if (resolve(args)) |presentation| return presentation;
    }
    return staticPresentation(tool);
}

pub fn toolCallPresentation(
    registry: Registry,
    call: core_types.ToolCall,
) ?CallPresentation {
    const tool = registry.lookup(call.name) orelse return null;
    var scratch_state = std.heap.ArenaAllocator.init(presentation_scratch_allocator);
    defer scratch_state.deinit();
    const args = tool_args.parseToolArgsObject(
        scratch_state.allocator(),
        call.arguments_json,
    ) catch return staticPresentation(tool.*);
    return presentationForArgs(tool.*, args);
}

/// What a call does, live and when a saved session replays it. A provider
/// runs its own web search, such as `exa_search`, which fx does not hold,
/// and the search only reads.
pub fn toolActivityKindForCall(
    registry: Registry,
    call: core_types.ToolCall,
) core_types.ToolActivityKind {
    const presentation = toolCallPresentation(registry, call) orelse
        return if (tool_presentation.isProviderSearchAlias(call.name)) .read else unregisteredActivityKind(call.name);
    return presentation.activity_kind;
}

pub fn toolLabelValue(tool: Tool, args: std.json.ObjectMap) ?[]const u8 {
    return labelValueForKind(tool.label_arg_kind, args);
}

pub fn presentationLabelValue(presentation: CallPresentation, args: std.json.ObjectMap) ?[]const u8 {
    return labelValueForKind(presentation.label_arg_kind, args);
}

fn labelValueForKind(kind: LabelArgKind, args: std.json.ObjectMap) ?[]const u8 {
    return switch (kind) {
        .none => null,
        .name => tool_args.optionalStringArg(args, "name"),
        .path => tool_args.optionalStringArg(args, "path"),
        .pattern => tool_args.optionalStringArg(args, "pattern"),
        .url => tool_args.optionalStringArg(args, "url"),
        // The shell and the monitor tool drop a null placeholder such as
        // "null" before they run, so a row names no command for it.
        .command => tool_args.nullablePlaceholderStringArg(args, "command"),
        .description => tool_args.optionalStringArg(args, "description"),
        .source => tool_args.optionalStringArg(args, "source"),
        .resource => tool_args.optionalStringArg(args, "resource"),
        .action => tool_args.optionalStringArg(args, "action"),
        .query => tool_args.optionalStringArg(args, "query"),
        .server => tool_args.optionalStringArg(args, "server"),
        .selector => tool_args.optionalStringArg(args, "selector"),
        // The shell drops a null placeholder session_id before it runs.
        .session_id => tool_args.nullablePlaceholderStringArg(args, "session_id"),
        .id => tool_args.optionalStringArg(args, "id"),
        .open => openLabel(tool_args.optionalStringArg(args, "open") orelse return null),
        .run => tool_args.optionalStringArg(args, "run"),
        .search => tool_args.optionalStringArg(args, "search"),
        .to => tool_args.optionalStringArg(args, "to"),
    };
}

/// What a `toolbox {open}` row names: the skill's name when the model opened
/// a skill by its folder, its SKILL.md, or a `skill:` location, as the skill
/// tool's rows did, and the value itself otherwise. Null for a value of only
/// spaces, which names nothing.
fn openLabel(value: []const u8) ?[]const u8 {
    if (std.mem.trim(u8, value, " \t\r\n").len == 0) return null;
    const is_location = std.mem.startsWith(u8, value, "skill:");
    if (!is_location and !std.Io.Dir.path.isAbsolute(value)) return value;
    var trimmed = std.mem.trimEnd(u8, value, "/");
    if (std.mem.endsWith(u8, trimmed, "/SKILL.md")) trimmed = trimmed[0 .. trimmed.len - "/SKILL.md".len];
    const slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return value;
    const name = trimmed[slash + 1 ..];
    return if (name.len == 0) value else name;
}

test "an open row names the skill, not the path it was opened by" {
    const cases = [_]struct { value: []const u8, label: []const u8 }{
        .{ .value = "review", .label = "review" },
        .{ .value = "mcp_linear_create_issue", .label = "mcp_linear_create_issue" },
        .{ .value = "/Users/example/.fx/skills/review", .label = "review" },
        .{ .value = "/Users/example/.fx/skills/review/", .label = "review" },
        .{ .value = "/Users/example/.fx/skills/review/SKILL.md", .label = "review" },
        .{ .value = "skill:0000000000000013:1/review", .label = "review" },
        .{ .value = "/", .label = "/" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.label, openLabel(case.value).?);
    try std.testing.expect(openLabel("") == null);
    try std.testing.expect(openLabel(" \t") == null);
}

/// Side-effect-free admission result for a registered tool call.
pub const ValidationResult = union(enum) {
    not_registered,
    valid,
    failure: []u8,
};

const ValidatedToolCall = union(enum) {
    not_registered,
    failure: []u8,
    input: struct {
        tool: *const Tool,
        value: ToolInput,
    },
};

/// Decodes and validates registered input without resolving permission or executing the tool.
pub fn validateRegisteredToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!ValidationResult {
    const validated = try decodeAndValidateRegisteredToolCall(ctx, registry, call);
    return switch (validated) {
        .not_registered => .not_registered,
        .failure => |reason| .{ .failure = reason },
        .input => |input| blk: {
            input.value.deinit(ctx.allocator);
            break :blk .valid;
        },
    };
}

fn decodeAndValidateRegisteredToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!ValidatedToolCall {
    const tool = registry.lookup(call.name) orelse return .not_registered;
    return decodeAndValidateToolCall(ctx, tool, call.arguments_json);
}

fn decodeAndValidateToolCall(
    ctx: DispatchContext,
    tool: *const Tool,
    arguments_json: []const u8,
) DispatchError!ValidatedToolCall {
    const decoded = try tool.decode(ctx, arguments_json);
    return switch (decoded) {
        .failure => |reason| .{ .failure = reason },
        .input => |input| blk: {
            errdefer input.deinit(ctx.allocator);
            if (tool.validate) |validate| {
                if (try validate(ctx, input)) |reason| {
                    input.deinit(ctx.allocator);
                    break :blk .{ .failure = reason };
                }
            }
            break :blk .{ .input = .{ .tool = tool, .value = input } };
        },
    };
}

/// A registered call that passed local availability and permission admission.
const AdmittedToolCall = struct {
    tool: *const Tool,
    input: ToolInput,
    context: DispatchContext,
    permission_decision: permission_gate.Decision,

    pub fn deinit(self: AdmittedToolCall) void {
        var permission_decision = self.permission_decision;
        permission_decision.deinit(self.context.allocator);
        self.input.deinit(self.context.allocator);
    }
};

/// Result of generic tool lookup, validation, availability, and permission admission.
pub const AdmissionResult = union(enum) {
    not_registered,
    failure: []u8,
    admitted: AdmittedToolCall,
};

/// Admits one model-requested registered call without executing it.
fn admitToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!AdmissionResult {
    var call_ctx = ctx;
    const validated = try decodeAndValidateRegisteredToolCall(call_ctx, registry, call);
    switch (validated) {
        .not_registered => return .not_registered,
        .failure => |reason| return .{ .failure = reason },
        .input => |input| {
            var input_transferred = false;
            defer if (!input_transferred) input.value.deinit(call_ctx.allocator);

            if (try localToolAvailabilityFailure(call_ctx, input.tool, input.value)) |reason| {
                return .{ .failure = reason };
            }

            var decision = permission_gate.decideOrdinary(input.tool, input.value, call_ctx);
            var decision_transferred = false;
            defer if (!decision_transferred) decision.deinit(call_ctx.allocator);

            switch (decision.action) {
                .allow => {},
                .deny => {
                    traceDeniedWebSearch(.{}, call, decision.denial_reason orelse .policy_denied);
                    return .{ .failure = try deniedToolResultBody(call_ctx.allocator, input.tool.name, decision) };
                },
                .ask => {
                    traceDeniedWebSearch(.{}, call, .permission_required);
                    return .{ .failure = try tool_result_errors.toolPermissionDeniedJson(call_ctx.allocator, input.tool.name, .permission_required) };
                },
            }

            const captured_command = input.tool.executor_kind == .run_command or
                if (input.tool.captured_command_fn) |classify|
                    classify(input.value)
                else
                    false;
            if (captured_command) {
                const authority = decision.execution_authority orelse {
                    return .{ .failure = try call_ctx.allocator.dupe(u8, "captured command permission allowed without execution authority") };
                };
                call_ctx.execution_authority = switch (authority) {
                    .run_command => |command_authority| .{ .run_command = command_authority },
                    else => {
                        return .{ .failure = try call_ctx.allocator.dupe(u8, "captured command permission returned invalid execution authority") };
                    },
                };
            } else {
                if (decision.execution_authority != null) {
                    return .{ .failure = try call_ctx.allocator.dupe(u8, "non-command permission returned command execution authority") };
                }
                call_ctx.execution_authority = .ordinary;
            }

            if (file_mutation_contract.isToolName(input.tool.name)) {
                var execution_decision = permission_gate.decideOrdinary(input.tool, input.value, call_ctx);
                defer execution_decision.deinit(call_ctx.allocator);
                switch (execution_decision.action) {
                    .allow => {},
                    .deny => {
                        return .{ .failure = try deniedToolResultBody(call_ctx.allocator, input.tool.name, execution_decision) };
                    },
                    .ask => {
                        return .{ .failure = try tool_result_errors.toolPermissionDeniedJson(call_ctx.allocator, input.tool.name, .permission_required) };
                    },
                }
            }

            const admitted = AdmissionResult{ .admitted = .{
                .tool = input.tool,
                .input = input.value,
                .context = call_ctx,
                .permission_decision = decision,
            } };
            input_transferred = true;
            decision_transferred = true;
            return admitted;
        },
    }
}

/// Owned tool-result message body produced by dispatch.
pub const DispatchResult = struct {
    model_content_kind: ModelContentKind = .ordinary,
    status: Status,
    body: []u8,
    images: []core_types.ToolImage = &.{},
    status_detail: ?[]u8 = null,
    inner_usage: ?core_types.ToolUsage = null,
    web_search_completion: ?core_types.WebSearchCompletion = null,
    web_fetch_completion: ?core_types.WebFetchCompletion = null,
    tool_result_memory: ?core_types.ToolResultMemory = null,
    command_result_json: ?[]const u8 = null,
    display_output: ?[]u8 = null,

    /// Tool-result status used only by tests and diagnostics.
    pub const Status = enum {
        success,
        failure,
    };

    /// Frees the owned tool-result body and optional diagnostic detail.
    pub fn deinit(self: DispatchResult, alloc: Allocator) void {
        alloc.free(self.body);
        core_types.freeToolImages(alloc, self.images);
        if (self.status_detail) |detail| alloc.free(detail);
        if (self.command_result_json) |json| alloc.free(@constCast(json));
        if (self.display_output) |plain| alloc.free(plain);
        if (self.tool_result_memory) |memory| {
            if (memory.command_output_replay) |replay| switch (replay) {
                .available => |descriptor| alloc.free(@constCast(descriptor.handle)),
                .unavailable => {},
            };
        }
    }
};

/// Owned authorized-dispatch result. Runtime metadata is published through
/// the caller-provided sinks in `DispatchContext` instead of being copied into
/// this transport result.
pub const AuthorizedDispatchResult = struct {
    status: DispatchResult.Status,
    body: []u8,
    images: []core_types.ToolImage = &.{},
    display_output: ?[]u8 = null,

    pub fn deinit(self: AuthorizedDispatchResult, alloc: Allocator) void {
        alloc.free(self.body);
        core_types.freeToolImages(alloc, self.images);
        if (self.display_output) |plain| alloc.free(plain);
    }
};

/// Runs one model-requested tool call through lookup, validation, gate, and call.
pub fn dispatchToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!DispatchResult {
    var captured_usage: ?core_types.ToolUsage = null;
    var captured_web_search_completion: ?core_types.WebSearchCompletion = null;
    var captured_web_fetch_completion: ?core_types.WebFetchCompletion = null;
    var captured_tool_result_memory: ?core_types.ToolResultMemory = null;
    var captured_model_content_kind: ModelContentKind = .ordinary;
    var captured_command_result_json: ?[]const u8 = null;
    var captured_display_output: ?[]u8 = null;
    var captured_status_detail: ?[]u8 = null;
    var call_ctx = ctx;
    if (call_ctx.inner_usage_sink == null) call_ctx.inner_usage_sink = &captured_usage;
    if (call_ctx.web_search_completion_sink == null) call_ctx.web_search_completion_sink = &captured_web_search_completion;
    if (call_ctx.web_fetch_completion_sink == null) call_ctx.web_fetch_completion_sink = &captured_web_fetch_completion;
    if (call_ctx.tool_result_memory_sink == null) call_ctx.tool_result_memory_sink = &captured_tool_result_memory;
    if (call_ctx.model_content_kind_sink == null) call_ctx.model_content_kind_sink = &captured_model_content_kind;
    call_ctx.model_content_kind_sink.?.* = .ordinary;
    if (call_ctx.command_result_json_sink == null) call_ctx.command_result_json_sink = &captured_command_result_json;
    const own_display_sink = call_ctx.display_output_sink == null;
    if (own_display_sink) call_ctx.display_output_sink = &captured_display_output;
    errdefer if (own_display_sink) if (captured_display_output) |plain| ctx.allocator.free(plain);
    const own_status_detail_sink = call_ctx.status_detail_sink == null;
    if (own_status_detail_sink) call_ctx.status_detail_sink = &captured_status_detail;
    errdefer if (own_status_detail_sink) if (captured_status_detail) |detail| ctx.allocator.free(detail);

    const admission = try admitToolCall(call_ctx, registry, call);
    switch (admission) {
        .not_registered => {
            const texts = try model_context_encoding.formatModelAndDisplay(call_ctx.allocator, "unknown tool: {f}", .{model_context_encoding.scalar(call.name)});
            if (!own_display_sink) recordFailureDisplayOutput(call_ctx, texts.display);
            var out = failure(texts.model);
            out.display_output = if (own_display_sink) texts.display else null;
            return out;
        },
        .failure => |reason| {
            var out = failure(reason);
            out.display_output = if (own_display_sink) captured_display_output else null;
            return out;
        },
        .admitted => |admitted| {
            defer admitted.deinit();

            const result = try admitted.tool.call(admitted.context, admitted.input);
            const inner_usage = if (admitted.context.inner_usage_sink) |slot| slot.* else captured_usage;
            const web_search_completion = if (admitted.context.web_search_completion_sink) |slot| slot.* else captured_web_search_completion;
            const web_fetch_completion = if (admitted.context.web_fetch_completion_sink) |slot| slot.* else captured_web_fetch_completion;
            const tool_result_memory = if (admitted.context.tool_result_memory_sink) |slot| slot.* else captured_tool_result_memory;
            const command_result_json = if (admitted.context.command_result_json_sink) |slot| slot.* else captured_command_result_json;
            const display_output = if (own_display_sink) captured_display_output else null;
            const status_detail = if (own_status_detail_sink) captured_status_detail else null;
            const output = result.intoAuthorized();
            return .{
                .status = output.status,
                .model_content_kind = if (output.status == .success)
                    if (admitted.context.model_content_kind_sink) |kind| kind.* else .ordinary
                else
                    .ordinary,
                .body = output.body,
                .images = output.images,
                .status_detail = status_detail,
                .inner_usage = inner_usage,
                .web_search_completion = web_search_completion,
                .web_fetch_completion = web_fetch_completion,
                .tool_result_memory = tool_result_memory,
                .command_result_json = command_result_json,
                .display_output = display_output,
            };
        },
    }
}

/// Runs one already-authorized registered tool call through lookup, validation, and call.
pub fn dispatchAuthorizedToolCall(
    ctx: DispatchContext,
    registry: Registry,
    call: message.ToolCall,
) DispatchError!AuthorizedDispatchResult {
    var captured_display_output: ?[]u8 = null;
    var call_ctx = ctx;
    const own_display_sink = call_ctx.display_output_sink == null;
    if (own_display_sink) call_ctx.display_output_sink = &captured_display_output;
    errdefer if (own_display_sink) if (captured_display_output) |plain| ctx.allocator.free(plain);

    const validated = try decodeAndValidateRegisteredToolCall(call_ctx, registry, call);
    switch (validated) {
        .not_registered => {
            const texts = try model_context_encoding.formatModelAndDisplay(call_ctx.allocator, "unknown tool: {f}", .{model_context_encoding.scalar(call.name)});
            if (!own_display_sink) recordFailureDisplayOutput(call_ctx, texts.display);
            return .{
                .status = .failure,
                .body = texts.model,
                .display_output = if (own_display_sink) texts.display else null,
            };
        },
        .failure => |reason| return .{
            .status = .failure,
            .body = reason,
            .display_output = if (own_display_sink) captured_display_output else null,
        },
        .input => |input| {
            defer input.value.deinit(call_ctx.allocator);

            const result = try input.tool.call(call_ctx, input.value);
            if (input.tool.cancel_if_requested_after_call and
                call_ctx.cancel_flag != null and
                call_ctx.cancel_flag.?.load(.seq_cst))
            {
                result.deinit(call_ctx.allocator);
                return error.Cancelled;
            }
            var authorized = result.intoAuthorized();
            authorized.display_output = if (own_display_sink) captured_display_output else null;
            return authorized;
        },
    }
}

pub fn reportInnerUsage(ctx: DispatchContext, usage: core_types.ToolUsage) void {
    const sink = ctx.inner_usage_sink orelse return;
    sink.* = usage;
}

pub fn reportWebSearchCompletion(ctx: DispatchContext, completion: core_types.WebSearchCompletion) void {
    const sink = ctx.web_search_completion_sink orelse return;
    sink.* = completion;
}

pub fn reportWebFetchCompletion(ctx: DispatchContext, completion: core_types.WebFetchCompletion) void {
    const sink = ctx.web_fetch_completion_sink orelse return;
    sink.* = completion;
}

pub fn reportToolResultMemory(ctx: DispatchContext, memory: core_types.ToolResultMemory) void {
    const sink = ctx.tool_result_memory_sink orelse return;
    sink.* = memory;
}

pub fn reportCommandResultJson(ctx: DispatchContext, json: []const u8) void {
    const sink = ctx.command_result_json_sink orelse return;
    sink.* = json;
}

pub fn reportResultCommit(ctx: DispatchContext, token: result_commit.Token) void {
    const sink = ctx.result_commit_sink orelse return;
    sink.* = token;
}

/// Records that the tool returned early for queued steering (with
/// `steering_notice` committed in its result), so later unexecuted calls in the
/// same tool batch are deferred until the model reads the steering.
pub fn reportYieldedForSteering(ctx: DispatchContext) void {
    const sink = ctx.yielded_for_steering_sink orelse return;
    sink.* = true;
}

pub fn reportContextNotice(ctx: DispatchContext, notice: []const u8) error{OutOfMemory}!void {
    const sink = ctx.on_context_notice orelse return;
    try sink(ctx.context_notice_ctx, notice);
}

fn localToolAvailabilityFailure(
    ctx: DispatchContext,
    tool: *const Tool,
    input: ToolInput,
) DispatchError!?[]u8 {
    return switch (tool.executor_kind) {
        .web_search => if (ctx.tool_capabilities.web_search_runtime_ready)
            null
        else
            try ctx.allocator.dupe(u8, web_search_unavailable_message),
        .terminal => if (tool.captured_command_fn != null and tool.captured_command_fn.?(input))
            null
        else if (tool.process_local_fn != null and
            tool.process_local_fn.?(input) and
            ctx.managed_executions != null)
            null
        else if (!ctx.tool_capabilities.terminalAvailable())
            try ctx.allocator.dupe(u8, terminal_unavailable_message)
        else if (ctx.session_child_capability != null)
            null
        else
            try tool_result_errors.toolExecutionFailureJson(ctx.allocator, .{
                .tool_name = tool.name,
                .message = terminal_saved_session_required_message,
                .suggestion = terminal_saved_session_required_suggestion,
            }),
        .session_message => if (comptime session_message_supported)
            (if (ctx.session_message != null)
                null
            else
                try ctx.allocator.dupe(u8, session_message_unavailable_message))
        else
            null,
        else => null,
    };
}

pub fn localToolAvailabilityFailureForCall(
    ctx: DispatchContext,
    registry: Registry,
    call: message.ToolCall,
) DispatchError!?[]u8 {
    const validated = try decodeAndValidateRegisteredToolCall(ctx, registry, call);
    return switch (validated) {
        .not_registered, .failure => null,
        .input => |input| blk: {
            defer input.value.deinit(ctx.allocator);
            break :blk try localToolAvailabilityFailure(ctx, input.tool, input.value);
        },
    };
}

fn failure(body: []u8) DispatchResult {
    return .{ .status = .failure, .body = body };
}

fn deniedToolResultBody(alloc: Allocator, tool_name: []const u8, decision: permission_gate.Decision) ![]u8 {
    if (decision.structured_model_output) return alloc.dupe(u8, decision.reason);
    return tool_result_errors.toolPermissionDeniedJson(alloc, tool_name, decision.denial_reason orelse .policy_denied);
}

pub fn traceDeniedWebSearch(ctx: debug_trace.TraceContext, call: message.ToolCall, reason: core_types.ToolPermissionDenialReason) void {
    if (!debug_trace.isScopeEnabled("permission")) return;
    if (!core_permissions.isWebSearchToolName(call.name)) return;

    var arena_state = std.heap.ArenaAllocator.init(presentation_scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, arena, call.arguments_json, .{}) catch {
        debug_trace.eventf("permission", "web_search_denied", ctx, "call_id={s} tool_name={s} query=<invalid-json> reason={s}", .{ call.id, call.name, @tagName(reason) });
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const query_value = parsed.value.object.get("query") orelse return;
    if (query_value != .string) return;

    const masked = text_utils.maskSecretsCutShort(arena, query_value.string) catch "<redaction-error>";
    var preview_buf: [160]u8 = undefined;
    const query_preview = debug_trace.terminalPreview(&preview_buf, masked);
    debug_trace.eventf("permission", "web_search_denied", ctx, "call_id={s} tool_name={s} query={s} query_bytes={d} reason={s}", .{ call.id, call.name, query_preview, query_value.string.len, @tagName(reason) });
}

const MockInput = struct {
    read_only: bool = true,
    irreversible: bool = false,
};

fn mockInputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *MockInput = @ptrCast(@alignCast(ptr));
    alloc.destroy(input);
}

fn decodeMock(ctx: DispatchContext, args_json: []const u8) DispatchError!DecodeResult {
    if (std.mem.eql(u8, args_json, "invalid_args_error")) {
        return error.InvalidToolArguments;
    }

    if (std.mem.eql(u8, args_json, "decode_error")) {
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid mock arguments") };
    }

    const input = try ctx.allocator.create(MockInput);
    input.* = .{
        .read_only = !std.mem.eql(u8, args_json, "deny"),
        .irreversible = std.mem.eql(u8, args_json, "irreversible"),
    };
    return .{ .input = .{ .ptr = input, .deinit_fn = mockInputDeinit } };
}

fn validateMock(ctx: DispatchContext, input: ToolInput) DispatchError!?[]u8 {
    _ = input;
    _ = ctx;
    return null;
}

fn rejectMock(ctx: DispatchContext, input: ToolInput) DispatchError!?[]u8 {
    _ = input;
    return try ctx.allocator.dupe(u8, "validation rejected input");
}

fn callMock(ctx: DispatchContext, input: ToolInput) DispatchError!ToolResult {
    _ = input;
    return .{ .success = try ctx.allocator.dupe(u8, "mock ok") };
}

fn mockReadsOnly(input: ToolInput) bool {
    return input.as(MockInput).read_only;
}

fn mockIrreversible(input: ToolInput) bool {
    return input.as(MockInput).irreversible;
}

fn askDecision(_: *const Tool, _: ToolInput, _: DispatchContext) permission_gate.Decision {
    return .{ .action = .ask, .reason = "side effect requires confirmation" };
}

var unavailable_web_search_permission_count: usize = 0;
var unavailable_web_search_execution_count: usize = 0;

fn countWebSearchPermission(_: *const Tool, _: ToolInput, _: DispatchContext) permission_gate.Decision {
    unavailable_web_search_permission_count += 1;
    return .{ .action = .allow, .reason = "test allow" };
}

fn denyWebSearchPermission(_: *const Tool, _: ToolInput, _: DispatchContext) permission_gate.Decision {
    unavailable_web_search_permission_count += 1;
    return .{ .action = .deny, .reason = "test deny", .denial_reason = .user_denied };
}

fn countWebSearchExecution(ctx: DispatchContext, _: ToolInput) DispatchError!ToolResult {
    unavailable_web_search_execution_count += 1;
    return .{ .success = try ctx.allocator.dupe(u8, "unexpected execution") };
}

const mock_tool = Tool{
    .name = "mock_tool",
    .description = "Mock tool used by dispatch tests.",
    .model_schema = .{
        .name = "mock_tool",
        .description = "Mock tool used by dispatch tests.",
    },
    .decode = decodeMock,
    .validate = validateMock,
    .call = callMock,
    .reads_only_fn = mockReadsOnly,
    .irreversible_fn = mockIrreversible,
};

fn matchesCompatibilityFixture(_: []const u8) bool {
    return true;
}

fn executeCompatibilityFixture(ctx: DispatchContext, _: []const u8) DispatchError!ToolResult {
    return .{ .success = try ctx.allocator.dupe(u8, "compatibility fixture") };
}

const first_compatibility_tool = blk: {
    var tool = mock_tool;
    tool.name = "first_compatibility";
    tool.run_command_compatibility = .{
        .matches = matchesCompatibilityFixture,
        .execute = executeCompatibilityFixture,
    };
    break :blk tool;
};

const second_compatibility_tool = blk: {
    var tool = mock_tool;
    tool.name = "second_compatibility";
    tool.run_command_compatibility = .{
        .matches = matchesCompatibilityFixture,
        .execute = executeCompatibilityFixture,
    };
    break :blk tool;
};

test "run command compatibility rejects overlapping matches" {
    const registry = Registry{ .tools = &.{ first_compatibility_tool, second_compatibility_tool } };

    try std.testing.expectError(
        error.AmbiguousRunCommandCompatibility,
        matchRunCommandCompatibility(registry, "matching command"),
    );
}

test "Registry.lookup returns hit and miss" {
    const registry = Registry{ .tools = &.{mock_tool} };

    try std.testing.expect(registry.lookup("mock_tool") != null);
    try std.testing.expect(registry.lookup("missing") == null);
}

test "a saved call to a provider's own web search reads as a read, as it does live" {
    const registry = Registry{ .tools = &.{mock_tool} };
    const Case = struct { name: []const u8, kind: core_types.ToolActivityKind };
    const cases = [_]Case{
        .{ .name = "exa_search", .kind = .read },
        .{ .name = "perplexity_search", .kind = .read },
        .{ .name = "parallel_search", .kind = .read },
        // Other names fx does not hold keep their kinds.
        .{ .name = "mcp_github_search_code", .kind = .mcp },
        .{ .name = "retired_tool", .kind = .command },
    };
    for (cases) |case| {
        const call = core_types.ToolCall{ .id = "call_1", .name = case.name, .arguments_json = "{\"query\":\"zig 0.17\"}" };
        try std.testing.expectEqual(case.kind, toolActivityKindForCall(registry, call));
    }
}

test "classifyProgressLabel preserves registered order and label boundaries" {
    const first_tool = blk: {
        var tool = mock_tool;
        tool.action_label = "Running mock";
        tool.completed_action_label = "Shared label";
        break :blk tool;
    };
    const second_tool = blk: {
        var tool = mock_tool;
        tool.name = "second_mock_tool";
        tool.action_label = "Shared label";
        tool.completed_action_label = "Ran mock";
        break :blk tool;
    };
    const registry = Registry{ .tools = &.{ first_tool, second_tool } };

    try std.testing.expectEqual(ProgressLabelKind.started, classifyProgressLabel(registry, "Running mock"));
    try std.testing.expectEqual(ProgressLabelKind.started, classifyProgressLabel(registry, "Running mock value"));
    try std.testing.expectEqual(ProgressLabelKind.completed, classifyProgressLabel(registry, "Shared label value"));
    try std.testing.expectEqual(ProgressLabelKind.completed, classifyProgressLabel(registry, "Ran mock value"));
    try std.testing.expectEqual(ProgressLabelKind.none, classifyProgressLabel(registry, "Running mockery"));
    try std.testing.expectEqual(ProgressLabelKind.none, classifyProgressLabel(registry, "Unknown tool"));
}

test "toolLabelValue reads the label field named by registered metadata" {
    const labeled_tool = Tool{
        .name = "labeled_tool",
        .description = "Labeled mock tool.",
        .model_schema = .{
            .name = "labeled_tool",
            .description = "Labeled mock tool.",
        },
        .label_arg_kind = .command,
        .decode = decodeMock,
        .call = callMock,
        .reads_only_fn = mockReadsOnly,
        .irreversible_fn = mockIrreversible,
    };

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"command\":\"zig build\",\"name\":\"ignored\"}", .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("zig build", toolLabelValue(labeled_tool, parsed.value.object).?);
    try std.testing.expect(toolLabelValue(mock_tool, parsed.value.object) == null);

    var placeholder = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"command\":\" null \"}", .{});
    defer placeholder.deinit();
    try std.testing.expect(toolLabelValue(labeled_tool, placeholder.value.object) == null);
}

test "validateRegisteredToolCall distinguishes unregistered valid and rejected calls without execution" {
    const rejecting_tool = Tool{
        .name = "rejecting_tool",
        .description = "Rejecting mock tool.",
        .model_schema = .{
            .name = "rejecting_tool",
            .description = "Rejecting mock tool.",
        },
        .decode = decodeMock,
        .validate = rejectMock,
        .call = callMock,
        .reads_only_fn = mockReadsOnly,
        .irreversible_fn = mockIrreversible,
    };
    const registry = Registry{ .tools = &.{ mock_tool, rejecting_tool } };

    try std.testing.expectEqual(.not_registered, try validateRegisteredToolCall(.{ .allocator = std.testing.allocator }, registry, .{
        .id = "c1",
        .name = "missing",
        .arguments_json = "{}",
    }));
    try std.testing.expectEqual(.valid, try validateRegisteredToolCall(.{ .allocator = std.testing.allocator }, registry, .{
        .id = "c2",
        .name = "mock_tool",
        .arguments_json = "{}",
    }));

    const rejected = try validateRegisteredToolCall(.{ .allocator = std.testing.allocator }, registry, .{
        .id = "c3",
        .name = "rejecting_tool",
        .arguments_json = "{}",
    });
    defer switch (rejected) {
        .failure => |reason| std.testing.allocator.free(reason),
        else => {},
    };
    try std.testing.expectEqualStrings("validation rejected input", rejected.failure);
}

test "dispatchToolCall materializes unknown tool failure" {
    const result = try dispatchToolCall(.{ .allocator = std.testing.allocator }, .{}, .{
        .id = "c1",
        .name = "missing",
        .arguments_json = "{}",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expectEqualStrings("unknown tool: missing", result.body);
}

test "dispatchToolCall materializes decode failure" {
    const registry = Registry{ .tools = &.{mock_tool} };
    const result = try dispatchToolCall(.{ .allocator = std.testing.allocator }, registry, .{
        .id = "c1",
        .name = "mock_tool",
        .arguments_json = "decode_error",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expectEqualStrings("invalid mock arguments", result.body);
}

test "dispatchToolCall propagates decode errors" {
    const registry = Registry{ .tools = &.{mock_tool} };
    try std.testing.expectError(error.InvalidToolArguments, dispatchToolCall(.{ .allocator = std.testing.allocator }, registry, .{
        .id = "c1",
        .name = "mock_tool",
        .arguments_json = "invalid_args_error",
    }));
}

test "dispatchToolCall materializes validate failure" {
    const rejecting_tool = Tool{
        .name = "rejecting_tool",
        .description = "Rejecting mock tool.",
        .model_schema = .{
            .name = "rejecting_tool",
            .description = "Rejecting mock tool.",
        },
        .decode = decodeMock,
        .validate = rejectMock,
        .call = callMock,
        .reads_only_fn = mockReadsOnly,
        .irreversible_fn = mockIrreversible,
    };
    const registry = Registry{ .tools = &.{rejecting_tool} };
    const result = try dispatchToolCall(.{ .allocator = std.testing.allocator }, registry, .{
        .id = "c1",
        .name = "rejecting_tool",
        .arguments_json = "{}",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expectEqualStrings("validation rejected input", result.body);
}

test "dispatchToolCall allows and calls read-only tool" {
    const registry = Registry{ .tools = &.{mock_tool} };
    const result = try dispatchToolCall(.{ .allocator = std.testing.allocator }, registry, .{
        .id = "c1",
        .name = "mock_tool",
        .arguments_json = "{}",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("mock ok", result.body);
}

test "dispatchToolCall denies non-read-only tool through gate" {
    const registry = Registry{ .tools = &.{mock_tool} };
    const result = try dispatchToolCall(.{ .allocator = std.testing.allocator }, registry, .{
        .id = "c1",
        .name = "mock_tool",
        .arguments_json = "deny",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.failure, result.status);
    try expectPermissionDeniedBody(result.body, "mock_tool", .permission_required);
}

test "dispatchToolCall downgrades ask decision to deny result" {
    const registry = Registry{ .tools = &.{mock_tool} };
    const result = try dispatchToolCall(.{
        .allocator = std.testing.allocator,
        .permission_decider = askDecision,
    }, registry, .{
        .id = "c1",
        .name = "mock_tool",
        .arguments_json = "{}",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.failure, result.status);
    try expectPermissionDeniedBody(result.body, "mock_tool", .permission_required);
}

fn checkAdmitToolCallAskFailureAllocationFailures(alloc: Allocator) !void {
    const registry = Registry{ .tools = &.{mock_tool} };
    const admission = try admitToolCall(.{
        .allocator = alloc,
        .permission_decider = askDecision,
    }, registry, .{
        .id = "c1",
        .name = "mock_tool",
        .arguments_json = "{}",
    });

    switch (admission) {
        .failure => |body| {
            defer alloc.free(body);
            try expectPermissionDeniedBody(body, "mock_tool", .permission_required);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "admitToolCall cleans decoded input across ask failure-body allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkAdmitToolCallAskFailureAllocationFailures,
        .{},
    );
}

test "dispatchToolCall rejects unavailable web_search before permission or execution" {
    unavailable_web_search_permission_count = 0;
    unavailable_web_search_execution_count = 0;
    const web_search = Tool{
        .name = "web_search",
        .description = "Web search dispatch fixture.",
        .model_schema = .{
            .name = "web_search",
            .description = "Web search dispatch fixture.",
        },
        .executor_kind = .web_search,
        .decode = decodeMock,
        .call = countWebSearchExecution,
        .reads_only_fn = mockReadsOnly,
        .irreversible_fn = mockIrreversible,
    };
    const registry = Registry{ .tools = &.{web_search} };

    const result = try dispatchToolCall(.{
        .allocator = std.testing.allocator,
        .permission_decider = countWebSearchPermission,
    }, registry, .{
        .id = "c1",
        .name = "web_search",
        .arguments_json = "{}",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expectEqualStrings(web_search_unavailable_message, result.body);
    try std.testing.expectEqual(@as(usize, 0), unavailable_web_search_permission_count);
    try std.testing.expectEqual(@as(usize, 0), unavailable_web_search_execution_count);
}

test "dispatchToolCall traces denied web_search query without secrets or execution" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "web-search-denied-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "permission");

    unavailable_web_search_permission_count = 0;
    unavailable_web_search_execution_count = 0;
    const web_search = Tool{
        .name = "web_search",
        .description = "Web search dispatch fixture.",
        .model_schema = .{
            .name = "web_search",
            .description = "Web search dispatch fixture.",
        },
        .executor_kind = .web_search,
        .decode = decodeMock,
        .call = countWebSearchExecution,
        .reads_only_fn = mockReadsOnly,
        .irreversible_fn = mockIrreversible,
    };
    const registry = Registry{ .tools = &.{web_search} };

    const result = try dispatchToolCall(.{
        .allocator = alloc,
        .permission_decider = denyWebSearchPermission,
        .tool_capabilities = .{ .web_search_runtime_ready = true },
    }, registry, .{
        .id = "c1",
        .name = "web_search",
        .arguments_json = "{\"query\":\"latest AI_GATEWAY_API_KEY=secret-value news\"}",
    });
    defer result.deinit(alloc);
    debug_trace.shutdown();

    try expectPermissionDeniedBody(result.body, "web_search", .user_denied);
    try std.testing.expectEqual(@as(usize, 1), unavailable_web_search_permission_count);
    try std.testing.expectEqual(@as(usize, 0), unavailable_web_search_execution_count);

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=web_search_denied") != null);
    try std.testing.expect(std.mem.find(u8, trace, "tool_name=web_search") != null);
    try std.testing.expect(std.mem.find(u8, trace, "query=latest AI_GATEWAY_API_KEY=[redacted] news") != null);
    try std.testing.expect(std.mem.find(u8, trace, "secret-value") == null);
    try std.testing.expect(std.mem.find(u8, trace, "result body") == null);
}

test "the denied web_search trace masks a key the query cut short" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "web-search-denied-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "permission");

    const call: message.ToolCall = .{ .id = "c1", .name = "web_search", .arguments_json = "{\"query\":\"why is ghp_SplitSecret123456... rejected\"}" };
    traceDeniedWebSearch(.{}, call, .user_denied);
    const styled: message.ToolCall = .{ .id = "c2", .name = "web_search", .arguments_json = "{\"query\":\"\\u001b[1mBearer OPENAI_API_KEY=opaque/secret+value\\u001b[0m\"}" };
    traceDeniedWebSearch(.{}, styled, .user_denied);
    const nested: message.ToolCall = .{ .id = "c3", .name = "web_search", .arguments_json = "{\"query\":\"Bearer OPENAI_API_KEY=PASSWORD=\\\"quoted nested pass\\\"\"}" };
    traceDeniedWebSearch(.{}, nested, .user_denied);
    const apostrophe: message.ToolCall = .{ .id = "c4", .name = "web_search", .arguments_json = "{\"query\":\"OPENAI_API_KEY=MY_TOKEN='{\\\"password\\\":\\\"it's quoted json pass\\\"}'\"}" };
    traceDeniedWebSearch(.{}, apostrophe, .user_denied);
    const plain_name: message.ToolCall = .{ .id = "c5", .name = "web_search", .arguments_json = "{\"query\":\"Bearer OPENAI_API_KEY=x=\\\"plain name pass\\\" docs\"}" };
    traceDeniedWebSearch(.{}, plain_name, .user_denied);
    const cookie: message.ToolCall = .{ .id = "c6", .name = "web_search", .arguments_json = "{\"query\":\"MY_TOKEN='Cookie: \\\"sid=abc' PASSWORD=\\\"cookie quote pass\\\"\"}" };
    traceDeniedWebSearch(.{}, cookie, .user_denied);
    debug_trace.shutdown();

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=web_search_denied") != null);
    try std.testing.expect(std.mem.find(u8, trace, "ghp_Sp") == null);
    try std.testing.expect(std.mem.find(u8, trace, "query=why is [redacted]... rejected") != null);
    try std.testing.expect(std.mem.find(u8, trace, "call_id=c2") != null);
    try std.testing.expect(std.mem.find(u8, trace, "opaque") == null);
    try std.testing.expect(std.mem.find(u8, trace, "call_id=c3") != null);
    try std.testing.expect(std.mem.find(u8, trace, "quoted nested pass") == null);
    try std.testing.expect(std.mem.find(u8, trace, "call_id=c4") != null);
    try std.testing.expect(std.mem.find(u8, trace, "quoted json pass") == null);
    try std.testing.expect(std.mem.find(u8, trace, "call_id=c5") != null);
    try std.testing.expect(std.mem.find(u8, trace, "plain name pass") == null);
    try std.testing.expect(std.mem.find(u8, trace, "call_id=c6") != null);
    try std.testing.expect(std.mem.find(u8, trace, "cookie quote pass") == null);
}

test "the denied web_search trace masks a whole Google API key that more token bytes follow" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "web-search-denied-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "permission");

    // A real key is `AIza` and 35 bytes; a key that runs into more token
    // bytes is still a key.
    const call: message.ToolCall = .{ .id = "c1", .name = "web_search", .arguments_json = "{\"query\":\"why AIzaSyD-fake0fake1fake2fake3fake4fake56Suffix7Tail rejected\"}" };
    traceDeniedWebSearch(.{}, call, .user_denied);
    debug_trace.shutdown();

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=web_search_denied") != null);
    try std.testing.expect(std.mem.find(u8, trace, "fake0fake1") == null);
    try std.testing.expect(std.mem.find(u8, trace, "query=why [redacted] rejected") != null);
}

test "the denied web_search trace parses the query on the leak-checked scratch allocator" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "web-search-denied-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "permission");

    const call: message.ToolCall = .{ .id = "c1", .name = "web_search", .arguments_json = "{\"query\":\"zig news\"}" };
    traceDeniedWebSearch(.{}, call, .user_denied);
    const saved = testing_allocator.refuse();
    traceDeniedWebSearch(.{}, call, .user_denied);
    testing_allocator.restore(saved);
    debug_trace.shutdown();

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(trace);
    var lines = std.mem.tokenizeScalar(u8, trace, '\n');
    const parsed_line = lines.next() orelse return error.TestExpectedTraceLine;
    const parsed_query = std.mem.find(u8, parsed_line, "query=") orelse return error.TestExpectedQuery;
    try std.testing.expectStringStartsWith(parsed_line[parsed_query..], "query=zig news ");
    const refused_line = lines.next() orelse return error.TestExpectedTraceLine;
    const refused_query = std.mem.find(u8, refused_line, "query=") orelse return error.TestExpectedQuery;
    try std.testing.expectStringStartsWith(refused_line[refused_query..], "query=<invalid-json> ");
}

fn expectPermissionDeniedBody(body: []const u8, tool_name: []const u8, reason: core_types.ToolPermissionDenialReason) !void {
    try std.testing.expect(tool_result_errors.isToolPermissionDeniedOutput(body));
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();

    const error_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("tool_permission_denied", error_obj.get("type").?.string);
    try std.testing.expectEqualStrings(tool_name, error_obj.get("tool_name").?.string);
    try std.testing.expectEqualStrings(@tagName(reason), error_obj.get("reason").?.string);
    try std.testing.expect(error_obj.get("denied").?.bool);
}

test "ToolResult deinit frees owned success and failure bodies" {
    var ok = ToolResult{ .success = try std.testing.allocator.dupe(u8, "ok") };
    ok.deinit(std.testing.allocator);

    var err = ToolResult{ .failure = try std.testing.allocator.dupe(u8, "err") };
    err.deinit(std.testing.allocator);
}
test "DispatchContext command runner fields default to inactive values" {
    const ctx = DispatchContext{ .allocator = std.testing.allocator };

    try std.testing.expectEqual(permission_gate.PermissionMode.ask, ctx.permission_mode);
    try std.testing.expect(ctx.cancel_flag == null);
    try std.testing.expect(ctx.output_chunk_ctx == null);
    try std.testing.expect(ctx.on_output_chunk == null);
    try std.testing.expect(ctx.command_artifact_dir == null);
    try std.testing.expect(ctx.command_timeout_ms == null);
    try std.testing.expect(ctx.run_command_backend == null);
    try std.testing.expect(ctx.subagent_provider == null);
    try std.testing.expect(ctx.ask_question_ctx == null);
    try std.testing.expect(ctx.ask_question_batch == null);
    try std.testing.expect(!ctx.tool_capabilities.web_search_runtime_ready);
    try std.testing.expectEqual(host.TerminalSupport.unsupported, ctx.tool_capabilities.terminal);
}

test "terminal tool capability facts follow the host support matrix" {
    const os_tags = [_]std.Target.Os.Tag{
        .macos,
        .linux,
        .windows,
        .wasi,
        .freebsd,
        .emscripten,
    };
    for (os_tags) |os_tag| {
        const expected = host.terminalSupportForOs(os_tag);
        const capabilities = ToolCapabilities.for_host(host.nativeForOs(os_tag));
        try std.testing.expectEqual(expected, capabilities.terminal);
        try std.testing.expectEqual(
            expected.isSupported(),
            capabilities.terminalAvailable(),
        );
    }
}

test "unsupportedToolOutputTexts hints bash using the visible shell tool name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var shell_tool = mock_tool;
    shell_tool.name = "shell";
    shell_tool.executor_kind = .terminal;
    var renamed_shell = mock_tool;
    renamed_shell.name = "terminal";
    renamed_shell.executor_kind = .run_command;
    var bash_tool = mock_tool;
    bash_tool.name = "bash";
    var hidden_shell = shell_tool;
    hidden_shell.model_visible = false;

    const with_shell = Registry{ .tools = &.{ mock_tool, shell_tool } };
    const with_renamed_shell = Registry{ .tools = &.{renamed_shell} };
    const with_bash = Registry{ .tools = &.{ shell_tool, bash_tool } };
    const without_shell = Registry{ .tools = &.{ mock_tool, hidden_shell } };

    const hinted = (try unsupportedToolOutputTexts(arena, with_shell, .{}, "bash")).model;
    try std.testing.expectEqualStrings("Unsupported tool: bash. Use shell instead.", hinted);

    const renamed = (try unsupportedToolOutputTexts(arena, with_renamed_shell, .{}, "bash")).model;
    try std.testing.expectEqualStrings("Unsupported tool: bash. Use terminal instead.", renamed);

    const placeholder = (try unsupportedToolOutputTexts(arena, with_shell, .{}, "bash_placeholder")).model;
    try std.testing.expectEqualStrings("Unsupported tool: bash_placeholder", placeholder);

    const has_bash = (try unsupportedToolOutputTexts(arena, with_bash, .{}, "bash")).model;
    try std.testing.expectEqualStrings("Unsupported tool: bash", has_bash);

    const no_shell = (try unsupportedToolOutputTexts(arena, without_shell, .{}, "bash")).model;
    // An MCP tool fx doesn't know: the model hears its alias, the person reads it in words.
    const mcp = try unsupportedToolOutputTexts(arena, without_shell, .{}, "mcp_fixture_nosuch");
    try std.testing.expectEqualStrings("Unsupported tool: mcp_fixture_nosuch", mcp.model);
    try std.testing.expectEqualStrings("fx can't find Fixture to nosuch.", mcp.display.?);
    try std.testing.expectEqualStrings("Unsupported tool: bash", no_shell);
}

test "unsupportedToolOutputTexts hints the visible shell tool for interact and stop aliases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var shell_tool = mock_tool;
    shell_tool.name = "shell";
    shell_tool.executor_kind = .terminal;
    var renamed_shell = mock_tool;
    renamed_shell.name = "terminal";
    renamed_shell.executor_kind = .run_command;
    var hidden_shell = shell_tool;
    hidden_shell.model_visible = false;
    var interact_tool = mock_tool;
    interact_tool.name = "interact";
    var stop_tool = mock_tool;
    stop_tool.name = "stop";

    const with_shell = Registry{ .tools = &.{ mock_tool, shell_tool } };
    const with_renamed_shell = Registry{ .tools = &.{renamed_shell} };
    const without_shell = Registry{ .tools = &.{ mock_tool, hidden_shell } };
    const with_actions = Registry{ .tools = &.{ shell_tool, interact_tool, stop_tool } };

    for ([_][]const u8{ "interact", "stop" }) |alias| {
        const expected_shell = try arena.print("Unsupported tool: {s}. Use shell instead.", .{alias});
        const expected_renamed = try arena.print("Unsupported tool: {s}. Use terminal instead.", .{alias});
        const expected_plain = try arena.print("Unsupported tool: {s}", .{alias});
        try std.testing.expectEqualStrings(expected_shell, (try unsupportedToolOutputTexts(arena, with_shell, .{}, alias)).model);
        try std.testing.expectEqualStrings(expected_renamed, (try unsupportedToolOutputTexts(arena, with_renamed_shell, .{}, alias)).model);
        try std.testing.expectEqualStrings(expected_plain, (try unsupportedToolOutputTexts(arena, without_shell, .{}, alias)).model);
        try std.testing.expectEqualStrings(expected_plain, (try unsupportedToolOutputTexts(arena, with_actions, .{}, alias)).model);
    }
}

test "an unknown tool name gets the one offered tool closest to it" {
    const offered: OfferedTools = .{
        .builtin = &.{ "read_file", "glob_files", "grep_files", "edit_file", "write_file", "shell", "read_tool_result", "web_fetch", "web_search", "toolbox" },
        .dynamic = &.{ "mcp__tracker__create_issue", "mcp__tracker__close_issue" },
    };
    const cases = [_]struct { name: []const u8, suggestion: ?[]const u8 }{
        .{ .name = "read_files", .suggestion = "read_file" },
        .{ .name = "Read_File", .suggestion = "read_file" },
        .{ .name = "readfile", .suggestion = "read_file" },
        .{ .name = "raed_file", .suggestion = "read_file" },
        .{ .name = "edit-file", .suggestion = "edit_file" },
        .{ .name = "shel", .suggestion = "shell" },
        .{ .name = "grep", .suggestion = "grep_files" },
        .{ .name = "glob", .suggestion = "glob_files" },
        // The start of two tools, such as read_file and read_tool_result.
        .{ .name = "read", .suggestion = null },
        .{ .name = "mcp__tracker__creat_issue", .suggestion = "mcp__tracker__create_issue" },
        // Two equally close tools, or none close: no guess.
        .{ .name = "web", .suggestion = null },
        .{ .name = "web_fetchs_search", .suggestion = null },
        .{ .name = "summon_wizard", .suggestion = null },
        .{ .name = "mcp__tracker__issue", .suggestion = null },
        .{ .name = "", .suggestion = null },
        .{ .name = "re", .suggestion = null },
    };
    for (cases) |case| {
        const got = closestOfferedTool(offered, case.name);
        if (case.suggestion) |wanted| {
            try std.testing.expectEqualStrings(wanted, got orelse return error.TestExpectedSuggestion);
        } else try std.testing.expectEqual(@as(?[]const u8, null), got);
    }
    // Only an offered tool is named, and never the name itself.
    try std.testing.expectEqual(@as(?[]const u8, null), closestOfferedTool(offered, "visoin"));
    try std.testing.expectEqual(@as(?[]const u8, null), closestOfferedTool(.{ .builtin = &.{ "read_file", "bend_file" } }, "bead_file"));
    try std.testing.expectEqual(@as(?[]const u8, null), closestOfferedTool(.{ .builtin = &.{"shell"} }, "shell"));
    const long = text_utils.repeat("r", max_suggested_name_bytes + 1);
    try std.testing.expectEqual(@as(?[]const u8, null), closestOfferedTool(.{ .builtin = &.{long[0..max_suggested_name_bytes]} }, long));
    try std.testing.expectEqual(@as(?[]const u8, null), closestOfferedTool(.{ .builtin = &.{long} }, long[0..max_suggested_name_bytes]));
}

test "an unknown tool's text names the closest offered tool, encoded for the model" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const offered: OfferedTools = .{ .builtin = &.{ "read_file", "shell" } };

    const typo = try unsupportedToolOutputTexts(arena, .{}, offered, "read_files");
    try std.testing.expectEqualStrings("Unsupported tool: read_files. Did you mean read_file?", typo.model);
    // Nothing offered, nothing named: the text stays as it was.
    const plain = try unsupportedToolOutputTexts(arena, .{}, .{}, "read_files");
    try std.testing.expectEqualStrings("Unsupported tool: read_files", plain.model);
    // A name with control bytes stays visible text in both names.
    const odd = try unsupportedToolOutputTexts(arena, .{}, .{ .builtin = &.{"rea\"d_file"} }, "rea\"d_files");
    try std.testing.expectEqualStrings("Unsupported tool: rea&quot;d_files. Did you mean rea&quot;d_file?", odd.model);
    try std.testing.expectEqualStrings("Unsupported tool: rea\"d_files. Did you mean rea\"d_file?", odd.display.?);
}

test "dispatchToolCall and dispatchAuthorizedToolCall encode control bytes in unknown tool names" {
    const alloc = std.testing.allocator;
    const ctx = DispatchContext{ .allocator = alloc };
    const empty_registry = Registry{ .tools = &.{} };
    const bad_name = "bad\x1b\x07\ntool";

    const dispatched = try dispatchToolCall(ctx, empty_registry, .{
        .id = "u1",
        .name = bad_name,
        .arguments_json = "{}",
    });
    defer dispatched.deinit(alloc);
    try std.testing.expectEqual(.failure, dispatched.status);
    try std.testing.expect(std.mem.findScalar(u8, dispatched.body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, dispatched.body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, dispatched.body, '\n') == null);
    try std.testing.expectEqualStrings("unknown tool: bad&#x1b;&#x07;&#x0a;tool", dispatched.body);

    const authorized = try dispatchAuthorizedToolCall(ctx, empty_registry, .{
        .id = "u2",
        .name = bad_name,
        .arguments_json = "{}",
    });
    defer authorized.deinit(alloc);
    try std.testing.expectEqual(.failure, authorized.status);
    try std.testing.expect(std.mem.findScalar(u8, authorized.body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, authorized.body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, authorized.body, '\n') == null);
    try std.testing.expectEqualStrings("unknown tool: bad&#x1b;&#x07;&#x0a;tool", authorized.body);

    const plain_dispatched = try dispatchToolCall(ctx, empty_registry, .{
        .id = "u3",
        .name = "plain_missing_tool",
        .arguments_json = "{}",
    });
    defer plain_dispatched.deinit(alloc);
    try std.testing.expectEqualStrings("unknown tool: plain_missing_tool", plain_dispatched.body);

    const plain_authorized = try dispatchAuthorizedToolCall(ctx, empty_registry, .{
        .id = "u4",
        .name = "plain_missing_tool",
        .arguments_json = "{}",
    });
    defer plain_authorized.deinit(alloc);
    try std.testing.expectEqualStrings("unknown tool: plain_missing_tool", plain_authorized.body);
}

test "ToolRegistry lookup returns hit and miss" {
    const TestTool = struct {
        name: []const u8,
    };
    const tools = [_]TestTool{
        .{ .name = "read_file" },
        .{ .name = "run_command" },
    };
    const registry = ToolRegistry(TestTool){ .tools = tools[0..] };

    const found = registry.lookup("run_command") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("run_command", found.name);
    try std.testing.expect(registry.lookup("missing") == null);
}
