const experiment_build = @import("../core/config/experiment_build.zig");
const std = @import("std");
const builtin = @import("builtin");
const text_utils = @import("../core/shared/text_utils.zig");
const mem_utils = @import("../core/shared/mem_utils.zig");
const build_options = @import("build_options");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const managed_execution = @import("../core/execution/managed_execution.zig");
const acp_runner = @import("../core/cli/acp_runner.zig");
const config_runtime = @import("../core/config/config_runtime.zig");
const io_mod = @import("../core/shared/io.zig");
const host_target = @import("../core/hosts/target.zig");
const hooks_host = @import("../core/hooks_host/hooks_host.zig");
const closer = @import("../core/agent/runtime/closer.zig");
const runtime_user_hooks = @import("../core/agent/runtime/user_hooks.zig");
const runtime_lifecycle = @import("../core/agent/runtime/lifecycle.zig");
const sandbox_policy = if (host_target.is_wasm) struct {} else @import("../core/runner/runner.zig");
const jsonrpc = @import("jsonrpc.zig");
const input_watch = @import("input_watch.zig");
const catalog_update = @import("catalog_update.zig");
const acp_types = @import("types.zig");
const sessions = @import("sessions.zig");
const history_pages = @import("history_pages.zig");
const prompt_handler = @import("prompt.zig");
const prompt_test_controls = @import("prompt_test_controls.zig");
const startup_state = @import("../core/config/startup_state.zig");
const skill_loading = @import("../core/skills/skill_loading.zig");
const settings_catalog = @import("../core/config/settings_catalog.zig");
const setting_change = @import("../core/config/setting_change.zig");
const builtin_skills = @import("../builtins/skills.zig");
const builtin_tools = @import("../builtins/tools.zig");
const credentials = @import("../core/auth/credentials.zig");
const secret = @import("../core/auth/secret.zig");
const auth_runtime = @import("../core/auth/auth_runtime.zig");
const google_oauth = @import("../core/auth/google_oauth.zig");
const startup_credential_read = @import("../core/auth/startup_credential_read.zig");
const command_auth = if (build_options.libfx) struct {} else @import("../core/auth/command_auth.zig");
const model_provider = @import("../core/config/model_provider.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const token_pass = @import("../core/gateway/token_pass.zig");
const token_pass_check = @import("../core/gateway/token_pass_check.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const catalog_failure_text = @import("../core/gateway/catalog_failure_text.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const hooks = @import("../core/hooks/hooks.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const mcp_call_bridge = @import("../core/tool_bridge/tool_bridge.zig").bridge;
pub const mcp_call_lease = @import("mcp_call_lease.zig");
const mode_registry = @import("../core/modes/mode_registry.zig");
const skill_runtime = @import("../core/skills/skill_runtime.zig");
const session_codec = @import("../core/session/session_codec.zig");
const session_pair = @import("session_pair.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const session_sink = @import("../core/session/session_sink.zig");
const turn_capture = @import("../core/workspace/turn_capture.zig");
const session_runtime = @import("../core/session/session.zig");
const session_title_generation = @import("../core/session/session_title_generation.zig");
const worker_runtime = @import("../core/agent/worker_runtime.zig");
pub const AgentTurnSettings = worker_runtime.AgentTurnSettings;
const terminal_client_runtime = @import("../core/terminal/client.zig");
const subagent_tool_host = @import("../core/subagent/tool_host.zig");
const subagent_reports = @import("../core/subagent/reports.zig");
const subagent_child_state = @import("../core/subagent/child_state.zig");
const subagent_authority = @import("../core/subagent/authority.zig");
const types = @import("../core/shared/types.zig");
const context_contract = @import("../core/workspace/context_contract.zig");
const workspace_access = @import("../core/workspace/workspace_access.zig");
const workspace_binding = @import("workspace_binding.zig");
const web_fetch_runtime = @import("../core/tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("../core/tooling/web_search_runtime.zig");
const elicitation = @import("../core/mcp/elicitation.zig");
const tool_mcp_runtime = @import("../core/tooling/tool_mcp_runtime.zig");
const permissions = @import("../core/permissions/permissions.zig");
const host_tool_runtime = @import("../core/tooling/host_tool_runtime.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const agent_checkpoint = @import("../core/agent/runtime/checkpoint.zig");
const host_attachments = @import("../core/hosts/host_attachments.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const libfx_steering = @import("libfx_steering.zig");
const journal_events = @import("../core/agent/runtime/journal.zig");
const tool_call_identities = @import("../core/mcp/tool_call_identities.zig");
const mcp_access_policy = @import("../core/mcp/access_policy.zig");

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;
const writeJsonStr = jsonrpc.writeJsonStr;
const legacy_url_completion_timeout_ms: i64 = 10 * 60 * 1000;
const libfx_provider_tools = [_]tool_dispatch.Tool{
    host_tool_runtime.providerProjection(builtin_tools.web_search),
};
const libfx_provider_tool_registry = tool_dispatch.Registry{ .tools = &libfx_provider_tools };

const AcpMethod = enum {
    request_cancel,
    initialize,
    authenticate,
    session_cancel,
    session_new,
    session_load,
    session_resume,
    session_close,
    session_list,
    session_remove,
    session_prompt,
    session_set_config_option,
    session_set_mode,
    libfx_checkpoint,
    libfx_restore,
    libfx_new,
    libfx_steer,
    libfx_withdraw,
    libfx_handoff,
    libfx_yield,
    libfx_follow_up,
    libfx_snapshot,
    libfx_journal_open,
    libfx_journal_images,
    mcp_message,
    fx_session_history,
    fx_session_usage,
    unknown,

    fn parse(method: []const u8) AcpMethod {
        if (std.mem.eql(u8, method, "$/cancel_request")) return .request_cancel;
        if (std.mem.eql(u8, method, "initialize")) return .initialize;
        if (std.mem.eql(u8, method, "authenticate")) return .authenticate;
        if (std.mem.eql(u8, method, "session/cancel")) return .session_cancel;
        if (std.mem.eql(u8, method, "session/new")) return .session_new;
        if (std.mem.eql(u8, method, "session/load")) return .session_load;
        if (std.mem.eql(u8, method, "session/resume")) return .session_resume;
        if (std.mem.eql(u8, method, "session/close")) return .session_close;
        if (std.mem.eql(u8, method, "session/list")) return .session_list;
        if (std.mem.eql(u8, method, "session/remove")) return .session_remove;
        if (std.mem.eql(u8, method, "session/prompt")) return .session_prompt;
        if (std.mem.eql(u8, method, "session/set_config_option")) return .session_set_config_option;
        if (std.mem.eql(u8, method, "session/set_mode")) return .session_set_mode;
        if (std.mem.eql(u8, method, "libfx/checkpoint")) return .libfx_checkpoint;
        if (std.mem.eql(u8, method, "libfx/restore")) return .libfx_restore;
        if (std.mem.eql(u8, method, "libfx/new")) return .libfx_new;
        if (std.mem.eql(u8, method, "libfx/steer")) return .libfx_steer;
        if (std.mem.eql(u8, method, "libfx/withdraw")) return .libfx_withdraw;
        if (std.mem.eql(u8, method, "libfx/handoff")) return .libfx_handoff;
        if (std.mem.eql(u8, method, "libfx/yield")) return .libfx_yield;
        if (std.mem.eql(u8, method, "libfx/follow_up")) return .libfx_follow_up;
        if (std.mem.eql(u8, method, "libfx/snapshot")) return .libfx_snapshot;
        if (std.mem.eql(u8, method, "libfx/journal_open")) return .libfx_journal_open;
        if (std.mem.eql(u8, method, "libfx/journal_images")) return .libfx_journal_images;
        if (std.mem.eql(u8, method, "mcp/message")) return .mcp_message;
        if (std.mem.eql(u8, method, "_fx/session/history")) return .fx_session_history;
        if (std.mem.eql(u8, method, "_fx/session/usage")) return .fx_session_usage;
        return .unknown;
    }

    fn waitsForActivePrompt(self: AcpMethod) bool {
        return switch (self) {
            .initialize,
            .request_cancel,
            .session_cancel,
            .session_set_mode,
            .session_new,
            .session_load,
            .session_resume,
            .session_close,
            .libfx_new,
            .libfx_steer,
            .libfx_withdraw,
            .libfx_handoff,
            .libfx_yield,
            .libfx_follow_up,
            // A page reads saved lines only, so it is answered while a turn runs.
            .fx_session_history,
            => false,
            .session_list,
            .session_remove,
            // A turn borrows the credential it started with, so a sign-in
            // that replaces it waits for the turn to end.
            .authenticate,
            .session_prompt,
            .session_set_config_option,
            .libfx_checkpoint,
            .libfx_restore,
            .libfx_snapshot,
            .libfx_journal_open,
            .libfx_journal_images,
            .mcp_message,
            .fx_session_usage,
            .unknown,
            => true,
        };
    }

    fn isLibfx(self: AcpMethod) bool {
        return switch (self) {
            .libfx_checkpoint, .libfx_restore, .libfx_new, .libfx_steer, .libfx_withdraw, .libfx_handoff, .libfx_yield, .libfx_follow_up, .libfx_snapshot, .libfx_journal_open, .libfx_journal_images => true,
            else => false,
        };
    }
};

const SessionTargetDecision = enum {
    exact,
    missing,
    inactive,
    mismatch,
};

fn decideSessionTarget(active_session_id: ?[]const u8, supplied: ?std.json.Value) SessionTargetDecision {
    const active = active_session_id orelse return .inactive;
    const value = supplied orelse return .missing;
    if (value != .string or value.string.len == 0) return .missing;
    return if (std.mem.eql(u8, active, value.string)) .exact else .mismatch;
}

pub const Config = acp_runner.Config;

pub const OutboundKind = enum {
    permission,
    elicitation,
    host_tool,
    /// libfx journal flush: the host answers once it holds every event.
    journal,
};

pub const OutboundResponse = struct {
    result_json: ?[]u8 = null,
    error_json: ?[]u8 = null,
    cancelled: bool = false,

    pub fn deinit(self: *OutboundResponse, alloc: Allocator) void {
        if (self.result_json) |value| alloc.free(value);
        if (self.error_json) |value| alloc.free(value);
        self.* = undefined;
    }
};

const PendingOutbound = struct {
    kind: OutboundKind,
    response: ?OutboundResponse = null,
    /// A permission request of a command's `fx mcp call`, which its turn's
    /// end takes back (`cancelBridgePermissionRequests`).
    from_bridge: bool = false,
};

const max_pending_outbound = 32;

const PendingLegacyUrl = struct {
    server_name: []u8,
    source_id: []u8,
    acp_id: []u8,
    session_id: []u8,
    tool_call_id: []u8,
    binding: elicitation.Binding,
    accepted: bool = false,
    completed: bool = false,

    fn deinit(self: *PendingLegacyUrl, alloc: Allocator) void {
        alloc.free(self.server_name);
        alloc.free(self.source_id);
        alloc.free(self.acp_id);
        alloc.free(self.session_id);
        alloc.free(self.tool_call_id);
        self.* = undefined;
    }
};

/// Where an active session's provider, model, effort, Fast, and Ultrafast came from:
/// what it saved (`.session`), the environment's (`.env`), or a change the
/// client made in this process (`.flag`), which is the session's own choice.
pub const RunSources = struct {
    provider: session_codec.ValueSource = .session,
    model: session_codec.ValueSource = .session,
    effort: session_codec.ValueSource = .session,
    fast_mode: session_codec.ValueSource = .session,
    ultrafast_mode: session_codec.ValueSource = .session,
};

pub const ActiveSessionState = struct {
    observer_hooks: ?@import("libfx_hooks.zig").Config = null,
    session_id: []u8,
    /// Where the session's facts are kept: the native session log, a libfx
    /// session's journal, or a wasm host's snapshot of the whole session.
    sink: session_sink.SessionSink = .none,
    /// The home of the session store while workspace captures are on, set
    /// as each prompt starts; null when they are off (D98).
    capture_home: ?[]const u8 = null,
    /// The current turn's workspace captures.
    turn_capture: turn_capture.TurnCapture = .{},
    /// Where the session's model and speeds came from, so a store that keeps
    /// the whole session keeps only its own choices (`session_codec.runChoices`).
    run_sources: RunSources = .{},
    session_write_mutex: std.Io.Mutex = .init,
    /// Input plus output tokens of the latest main-model completion, the
    /// context `usage_update` reports; 0 until a completion reports both.
    /// `usize` keeps it atomic on wasm32.
    context_used: std.atomic.Value(usize) = .init(0),
    model: []u8,
    provider: model_provider.ProviderId = .gateway,
    mode: []const u8,
    workspace_root: []const u8,
    api_key: []const u8,
    credential_source: ?types.CredentialSource = null,
    credential_refresh_after_ms: ?i64 = null,
    account_id: ?[]const u8 = null,
    bound_source: ?types.CredentialSource = null,
    bound_account_id: ?[]u8 = null,
    bound_gateway_team: ?[]u8 = null,
    agent_step_limit: usize,
    /// The settings this session's turns run with: the server's, with the
    /// session's own speeds and effort. Its lists borrow the server's, which
    /// outlive every session.
    turn_settings: AgentTurnSettings,
    permission_mode: types.PermissionMode,
    permission_rules: types.PermissionRuleSet,
    /// Runtime-only "allow for this session" grants. Never persisted to
    /// profile or project configuration.
    session_grants: []types.PermissionGrant = &.{},
    session_rt: session_runtime.SessionRuntime,
    title_task: ?*session_title_generation.Task = null,
    /// The session's MCP servers; null when it has none.
    mcp_host: ?*mcp_host.Host = null,
    /// Session-scoped client system prompt, appended after fx's instructions.
    /// Owned by the server allocator; empty when the client supplied none.
    client_system_prompt: []u8 = &.{},
    /// MCP identities shown for earlier tool calls, for session/load replay.
    tool_identities: tool_call_identities.Record = .{},
    cancel_flag: std.atomic.Value(bool),
    /// Set with `cancel_flag` only by a cancel that stops the turn: the
    /// client's `session/cancel`, its closed steering, or a host tool it
    /// cancelled. A steer that cuts the reply short sets `cancel_flag` alone,
    /// so the turn's workspace captures, which watch this, keep running (D98).
    /// Cleared as each prompt starts.
    turn_cancel: std.atomic.Value(bool) = .init(false),
    /// The turns whose cancel this session's log keeps: only the client's
    /// own cancel of the running prompt asks for its mark
    /// (`handleUserCancel`), never the end of input, a close, or a session
    /// switch (D108, `session_adapter.Session.watchTurns`). It outlives the
    /// session's store, which a switch closes first.
    turn_marks: session_adapter.TurnMarks = .{},
    /// The host turn id of the running prompt, or of the last one: each
    /// prompt takes the next as it starts, before its turn opens
    /// (`Session.turnBegins`). Read and written on the reader's thread.
    prompt_turn: u64 = 0,
    /// The host asked the running libfx turn to stop at its next safe point
    /// (`libfx/yield`). Cleared when a prompt starts.
    yield_requested: std.atomic.Value(bool) = .init(false),
    steering: libfx_steering.Runtime = .{},
    /// Images the host staged from its store for the journal it opens next.
    /// Owned by the server allocator; cleared once the journal opens.
    staged_images: session_codec.StagedImages = .{},
    /// The missing image names the last open reported, eligible to stage past
    /// `max_staged_images` up to `max_open_staged_images`. Owned by `state.alloc`.
    staging_needed: std.array_hash_map.Auto(session_codec.ImageName, void) = .empty,

    pub fn retainGrant(self: *ActiveSessionState, alloc: Allocator, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
        for (self.session_grants) |*grant| {
            if (!std.mem.eql(u8, grant.tool_name, tool_name) or
                !std.mem.eql(u8, grant.target_path, target_path)) continue;
            permissions.advanceGrantShellEpoch(grant, shell_epoch);
            return;
        }

        const copy = try types.dupePermissionGrant(alloc, .{ .tool_name = @constCast(tool_name), .target_path = @constCast(target_path), .shell_epoch = shell_epoch });
        errdefer types.freePermissionGrant(alloc, copy);
        const next = try alloc.alloc(types.PermissionGrant, self.session_grants.len + 1);
        errdefer alloc.free(next);
        if (self.session_grants.len > 0) {
            @memmove(next[0..self.session_grants.len], self.session_grants);
            alloc.free(self.session_grants);
        }
        next[next.len - 1] = copy;
        self.session_grants = next;
    }
};

const ActivePrompt = struct {
    state: *ServerState,
    alloc: Allocator,
    msg: jsonrpc.Message,
    /// Mode and permission policy captured when the prompt was dispatched.
    /// Mid-turn mode changes apply to the next prompt, never the running one.
    mode: []const u8,
    permission_mode: types.PermissionMode,
    accepts_steering: bool = true,
    /// The fx command the prompt runs instead of a turn, if any.
    command: ?prompt_handler.PromptCommand = null,
    /// Why the launch credential gave a bare `/rename` no sign-in
    /// (`preparePrompt`).
    launch_sign_in_failure: ?anyerror = null,
    v2_input_id: ?u64 = null,
    /// The usage of every turn the prompt ran, its own and each report turn
    /// after it. The response reports it. Written by the prompt's own thread.
    usage: types.Usage = .{},
    thread: if (host_target.is_wasm) void else std.Thread = if (host_target.is_wasm) {} else undefined,
    reapable: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

const UserHooksSlot = if (host_target.is_wasm) void else ?hooks_host.Runtime;

/// A startup note from config, such as a refused `FX_GATEWAY_BASE_URL`, owned by `ServerState` until a session shows it.
pub const StartupNote = struct {
    text: []u8,
    warning: bool,
};

pub const ServerState = struct {
    configured_providers: @import("../core/config/configured_provider.zig").Registry = .{},
    alloc: Allocator,
    cfg: Config,
    writer: jsonrpc.Writer,
    /// The client's input while `runWithTransport` reads it, and the request
    /// it handles, so a wait on the reader's thread can watch the input
    /// (`inputWatch`).
    input_reader: ?*jsonrpc.Reader = null,
    handled_request: ?*const jsonrpc.Message = null,
    initialized: bool = false,
    /// The startup notes, owned here, until the first session shows them.
    startup_notes: std.ArrayList(StartupNote) = .empty,
    /// The notices the subagent host gave while its session opened, such as
    /// of a subagent it left out, owned here until the open sends them
    /// after the history it replays (`prompt.sendHeldStoreNotices`).
    store_notices: std.ArrayList([]u8) = .empty,
    /// Selects fx's terminal or embedded base prompt for this connection.
    terminal_ui: bool = true,
    /// The client applies `config_option_update` (`clientCapabilities._meta.fx.configOptionUpdates`),
    /// so setup replies answer before the model catalog and its options follow
    /// in an update (`catalog_update`). Without it, they wait for the catalog.
    client_config_option_updates: bool = false,
    /// The client shows ACP v1 Session Notices (`session.notices`).
    client_notices: bool = false,
    client_elicitation: elicitation.Capabilities = .{},
    workspace_root: []u8 = &.{},
    /// The folder `fx acp` started in, as `initialize` found it. A session's
    /// `cwd` moves `workspace_root`, never this; a restore whose `cwd` is gone
    /// opens here (D112).
    launch_workspace_root: []u8 = &.{},
    workspace_access: workspace_access.WorkspaceAccess = .{},
    /// Whether `workspace_access` holds directories a client's request named
    /// (`workspace_binding.zig`).
    requested_directories_bound: bool = false,
    api_key: []u8 = &.{},
    credential_source: ?types.CredentialSource = null,
    gateway_source_preference: ?types.CredentialSource = null,
    credential_refresh_after_ms: ?i64 = null,
    account_id: ?[]u8 = null,
    gateway_team: ?[]u8 = null,
    selected_model: []u8 = &.{},
    provider: model_provider.ProviderId = .gateway,
    configured_model: []u8 = &.{},
    process_model_override: bool = false,
    /// The provider and model a new session keeps, from the settings and
    /// fx's default alone, never the environment's (`StartupState.seed_model`).
    seed_provider: model_provider.ProviderId = .gateway,
    seed_model: []u8 = &.{},
    /// The settings' model for the `--provider` flag's provider, which a new
    /// session in the launch workspace saves with it
    /// (`StartupState.durable_provider_model`). Owned.
    flag_provider_model: ?[]u8 = null,
    /// Whether the credential's team has Token Pass: the check that asks.
    token_pass_run: ?token_pass_check.Check = null,
    /// Set while nothing chose the launch workspace's model, so new sessions
    /// follow the team's start model (`token_pass.startModel`): the answer
    /// that start model was last set for.
    token_pass_start: ?struct { has_pass: bool = false } = null,
    process_provider_override: bool = false,
    permission_mode: types.PermissionMode = .ask,
    permission_rules: types.PermissionRuleSet = .{},
    agent_step_limit: usize = 0,
    context_limits: config_runtime.context_limits.Values = .{},
    /// The built-in tools offered through toolbox, fixed for the server.
    toolbox_behind: config_runtime.tool_placement.Behind = config_runtime.tool_placement.behindToolbox(.{}, &.{}),
    /// The turn settings startup resolved, owning its lists; each new
    /// session starts from a copy.
    turn_settings: AgentTurnSettings = .{},
    configured_ultrafast_mode: bool = false,
    process_ultrafast_override: ?bool = null,
    /// The effort and Fast the settings give, before the environment's
    /// (`FX_EFFORT`, `FX_FAST`, which fx-core.wasm reads) replace them: what
    /// a new session keeps.
    configured_effort: types.ReasoningEffort = .auto,
    configured_fast_mode: bool = false,
    /// The environment's effort and Fast, which every session of the process
    /// runs with and none keeps (`session_codec.RunChoices`).
    process_effort_override: ?types.ReasoningEffort = null,
    process_fast_override: ?bool = null,
    context_enabled: bool = true,
    session_titles: bool = true,
    cache_warming: bool = true,
    /// `experimental.workspace_capture`, from startup.
    workspace_capture: bool = false,
    /// The sandbox policy, loaded when `experimental.sandbox_execution` is on.
    /// Host only: the WASM core runs no sandbox.
    sandbox_policy: if (host_target.is_wasm) void else ?*sandbox_policy.Policy = if (host_target.is_wasm) {} else null,
    active_session: ?ActiveSessionState = null,
    active_prompt: ?*ActivePrompt = null,
    /// `fx acp`'s own process, which ends when its input ends. False inside
    /// libfx, whose process is the host's.
    owns_process: bool = false,
    subagent_authority_mutex: std.Io.Mutex = .init,
    skills: skill_runtime.Runtime = .{},
    /// The workspace's skills did not load: its last load failed, or could not
    /// start. The next prompt loads them itself, and stays set when that fails
    /// too, so the prompt after it tries again (`awaitSkills`).
    skills_load_failed: bool = false,
    /// The launch credential `initialize` left to its read beside the
    /// request loop, until the loop or a step that uses it takes it
    /// (`settleStartupCredential`).
    startup_credential: ?PendingStartupCredential = null,
    /// A launch credential read that another credential replaced
    /// (`supersedeStartupCredential`), until it ends.
    abandoned_startup_read: ?*startup_credential_read.Read = null,
    /// Set when `initialize` found no sign-in: the model source the Token
    /// Pass check takes once the first one arrives (`adoptFirstSignIn`).
    /// Null once that sign-in started the checks, or when `initialize` found
    /// a sign-in or left one to its launch read.
    awaiting_first_sign_in: ?config_runtime.ModelSource = null,
    context_snapshot: context_contract.GatheredContextSnapshot = .{},
    worker: worker_runtime.WorkerRuntime = .{},
    /// What each report queued in `worker` answers, oldest first, so the
    /// prompt can show it on the subagent call that sent the work (decision
    /// 26). Guarded by `report_mutex`, which also covers posting the report,
    /// so both stay in the same order.
    report_calls: std.ArrayList(ReportCall) = .empty,
    report_mutex: std.Io.Mutex = .init,
    terminal_client: terminal_client_runtime.Runtime = .{},
    managed_executions: managed_execution.Runtime = managed_execution.Runtime.init(std.heap.c_allocator),
    /// A v2 session's children (D22), borrowed by `subagent_host`.
    subagent_v2_children: ?*subagent_child_state.V2Children = null,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    /// Open for the whole connection on native hosts; the wasm host keeps
    /// its sessions in the JS host's snapshot store (D63).
    sessions_v2: ?session_adapter.Store = null,
    /// The v1 roots of the paged `session/list` in progress, owned by `sessions.zig`.
    session_listing: ?sessions.SessionListing = null,
    capability_resolver: gateway_provider.CapabilityResolver = .{},
    /// The setup reply that waits for the catalog's load, owned here.
    catalog_follow_up: ?catalog_update.FollowUp = null,
    /// Wakes the reader when a catalog load ends; closed after the resolver.
    catalog_wake: catalog_update.Wake = .{},
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime = web_search_runtime.Runtime.init(.{}),
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
    /// The user's hooks runtime for this connection, or null when hooks are off or on Wasm.
    user_hooks: UserHooksSlot = if (host_target.is_wasm) {} else null,
    /// Set when the connection ends, so the sessions it closes report the reason exit.
    ending: bool = false,
    host_tools: host_tool_runtime.Runtime = .{},
    host_instructions: []u8 = &.{},
    outbound_mutex: std.Io.Mutex = .init,
    outbound_cond: std.Io.Condition = .init,
    outbound_closed: bool = false,
    next_outbound_request_id: u64 = 1,
    pending_outbound: std.AutoHashMapUnmanaged(u64, PendingOutbound) = .empty,
    legacy_url_mutex: std.Io.Mutex = .init,
    pending_legacy_urls: std.ArrayList(PendingLegacyUrl) = .empty,
    /// The open session's agent for its commands' `fx mcp call`, and the
    /// prompter its running prompt turn lends them.
    mcp_call_lease: mcp_call_lease.TurnLease = .{},

    /// The hooks runtime this connection owns, or null (also on Wasm, which runs none).
    pub fn hooksRuntime(self: *ServerState) ?*runtime_lifecycle.UserHooksRuntime {
        if (comptime !experiment_build.included or host_target.is_wasm) {
            return null;
        } else {
            return if (self.user_hooks) |*rt| rt else null;
        }
    }

    /// The active session's MCP catalog, kept alive until `releaseCatalog`,
    /// even if a reload replaces the host meanwhile; null when there is none.
    pub noinline fn acquireCatalog(self: *ServerState) ?*mcp_host.Catalog {
        if (comptime host_target.is_wasm) return null;
        if (!self.cfg.allowsAcpMcp()) return null;
        self.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer self.subagent_authority_mutex.unlock(io_mod.getIo());
        const session = if (self.active_session) |*active| active else return null;
        const h = session.mcp_host orelse return null;
        h.leases += 1;
        return &h.catalog;
    }

    pub noinline fn releaseCatalog(self: *ServerState, catalog: *mcp_host.Catalog) void {
        if (comptime host_target.is_wasm) return;
        const h: *mcp_host.Host = @fieldParentPtr("catalog", catalog);
        self.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        h.leases -= 1;
        const last = h.retired and h.leases == 0;
        self.subagent_authority_mutex.unlock(io_mod.getIo());
        if (last) h.stop();
    }

    /// Frees the startup notes that no session has shown yet.
    pub fn clearStartupNotes(self: *ServerState) void {
        for (self.startup_notes.items) |note| self.alloc.free(note.text);
        self.startup_notes.clearAndFree(self.alloc);
    }

    /// Frees the store notices that no open has sent yet.
    pub fn clearStoreNotices(self: *ServerState) void {
        for (self.store_notices.items) |text| self.alloc.free(text);
        self.store_notices.clearAndFree(self.alloc);
    }

    pub fn deinit(self: *ServerState) void {
        self.ending = true;
        dropStartupCredential(self);
        self.clearStartupNotes();
        self.clearStoreNotices();
        // Terminals end with this process. Ending them first also releases
        // an active prompt waiting on one.
        if (self.cfg.allowsNativeTools()) self.terminal_client.closeOwnedTerminals();
        reapActivePrompt(self, true);
        // After the prompt's thread, which can wait on the check.
        if (self.token_pass_run) |*check| check.finish(self.alloc, "shutdown");
        // A subagent inside a command uses `managed_executions` until it stops. Ended first, the runtime
        // leaves that subagent waiting for ever on the ended runtime's mutex while `closeActiveSession` waits
        // for it, or fails the assert that no operation is in flight. So the subagents stop first, as in
        // `fx ask`. A prompt that is still running, or a `session/cancel` that left one at work, can leave a
        // subagent inside a command here.
        disableSubagentHost(self);
        if (self.cfg.allowsNativeTools()) {
            self.managed_executions.deinit();
            self.terminal_client.deinit();
        }
        closeActiveSession(self) catch |err| {
            debug_trace.logf(
                "session",
                "failed to flush ACP session usage during shutdown err={t}",
                .{err},
            );
        };
        // The commands' ends and the session's end above can end the
        // `fx mcp call` bridge's last command, whose own task then stops it:
        // the server's end collects that task, and the socket goes with it.
        if (comptime mcp_call_bridge.supported) _ = mcp_call_bridge.leaveStopForExit(io_mod.awakeMilliTimestamp() + mcp_call_bridge.clean_end_stop_ms);
        // A host `session/load` replaced may still be stopping its servers;
        // they end before this process does.
        if (comptime !host_target.is_wasm) if (self.cfg.allowsAcpMcp()) mcp_host.waitRetired();
        // The cancel marker the last session's end stopped ends before the host does, so a libfx host that
        // destroys its engine keeps none.
        session_adapter.stopCancelMarker();
        if (comptime !build_options.libfx) command_auth.shutdown();
        // Retention's maintenance, if one runs, ends with the server.
        if (comptime turn_capture.supported) turn_capture.finishMaintenance();
        // The prompts, subagents, and worker that could place a command have ended.
        if (comptime experiment_build.included and !host_target.is_wasm) {
            if (self.sandbox_policy) |loaded| loaded.destroy();
            self.sandbox_policy = null;
        }
        if (self.sessions_v2) |*store| store.deinit(self.alloc);
        if (self.session_listing) |*listing| listing.deinit(self.alloc);
        self.workspace_access.deinit(self.alloc);
        if (self.workspace_root.len > 0) self.alloc.free(self.workspace_root);
        if (self.launch_workspace_root.len > 0) self.alloc.free(self.launch_workspace_root);
        if (self.api_key.len > 0) secret.zeroAndFree(self.alloc, self.api_key);
        if (self.gateway_team) |team| self.alloc.free(team);
        if (self.account_id) |account_id| self.alloc.free(account_id);
        if (self.selected_model.len > 0) self.alloc.free(self.selected_model);
        if (self.configured_model.len > 0) self.alloc.free(self.configured_model);
        if (self.seed_model.len > 0) self.alloc.free(self.seed_model);
        if (self.flag_provider_model) |model| self.alloc.free(model);
        self.turn_settings.deinit(self.alloc);
        self.permission_rules.deinit(self.alloc);
        if (!self.cfg.minimalKernel()) self.skills.deinit(self.alloc);
        self.context_snapshot.deinit(self.alloc);
        self.worker.deinit(std.heap.c_allocator);
        for (self.report_calls.items) |*call| call.deinit(std.heap.c_allocator);
        self.report_calls.deinit(std.heap.c_allocator);
        self.web_fetch_runtime.deinit(self.alloc);
        self.web_search_runtime.deinit();
        if (comptime experiment_build.included and !host_target.is_wasm) {
            if (self.user_hooks) |*rt| rt.deinit();
        }
        self.host_tools.deinit();
        if (self.host_instructions.len > 0) self.alloc.free(self.host_instructions);
        self.capability_resolver.deinit(self.alloc);
        // The resolver joined every load that writes to it.
        self.catalog_wake.close();
        catalog_update.clear(self);
        var pending = self.pending_outbound.valueIterator();
        while (pending.next()) |entry| {
            if (entry.response) |*response| response.deinit(self.alloc);
        }
        self.pending_outbound.deinit(self.alloc);
        clearPendingLegacyUrls(self);
        self.pending_legacy_urls.deinit(self.alloc);
        self.configured_providers.deinit(self.alloc);
    }
};

noinline fn credentialMatchesProvider(
    source: ?types.CredentialSource,
    provider: model_provider.ProviderId,
) bool {
    return model_provider.authorizesCredential(provider, source);
}

fn missingCredentialMessage(alloc: Allocator, provider: model_provider.ProviderId) []const u8 {
    return switch (provider) {
        .gateway => credentials.missing_credential_message,
        .codex => credentials.missing_chatgpt_credential_message,
        .grok => credentials.missing_grok_credential_message,
        .google => credentials.missingGoogleCredentialMessage(alloc),
        .configured => "Configured provider authentication is unavailable",
    };
}

fn credentialReadyAt(
    source: ?types.CredentialSource,
    token: []const u8,
    refresh_after_ms: ?i64,
    now_ms: i64,
) bool {
    if (source == null or (token.len == 0 and source != .configured)) return false;
    if (credentials.sourceRefreshable(source.?) and
        refresh_after_ms != null and refresh_after_ms.? <= now_ms)
    {
        return false;
    }
    return true;
}

fn optionalBytesEqual(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return std.mem.eql(u8, left, right);
}

noinline fn sameCredentialAuthority(
    source_a: ?types.CredentialSource,
    account_a: ?[]const u8,
    team_a: ?[]const u8,
    source_b: types.CredentialSource,
    account_b: ?[]const u8,
    team_b: ?[]const u8,
) bool {
    return source_a == source_b and optionalBytesEqual(account_a, account_b) and optionalBytesEqual(team_a, team_b);
}

fn refreshableAuthorityMatches(
    expected_source: types.CredentialSource,
    expected_account: ?[]const u8,
    expected_team: ?[]const u8,
    allow_missing_account: bool,
    cred: *const credentials.Credential,
) bool {
    const account = if (allow_missing_account and expected_account == null) cred.accountId() else expected_account;
    const team = if (expected_source != .fx_login or expected_team == null) cred.gatewayTeam() else expected_team;
    return sameCredentialAuthority(expected_source, account, team, cred.source, cred.accountId(), cred.gatewayTeam());
}

/// Transfers credential storage after the caller has stopped its prior borrowers.
/// Makes `credential` the server's and the active session's. It frees the
/// credential it replaces, which a subagent's turn reads from its own copy
/// (`ModelRoute`); call it with `subagent_authority_mutex` held.
pub noinline fn adoptServerCredential(state: *ServerState, credential: *credentials.Credential) void {
    const previous_key = state.api_key;
    const previous_team = state.gateway_team;
    const previous_account = state.account_id;
    const next_team = if (credential.team_id) |team| team else credential.team_slug;
    const authority_changed = if (state.active_session) |*active|
        !sameCredentialAuthority(
            active.credential_source,
            active.account_id,
            previous_team,
            credential.source,
            credential.account_id,
            next_team,
        )
    else
        false;
    if (state.active_session) |*active| active.api_key = &.{};

    state.api_key = credential.token;
    credential.token = &.{};
    state.credential_source = credential.source;
    state.credential_refresh_after_ms = credential.refresh_after_ms;
    state.account_id = credential.account_id;
    credential.account_id = null;
    state.gateway_team = if (credential.team_id) |team| team else credential.team_slug;
    if (credential.team_id != null) {
        credential.team_id = null;
        if (credential.team_slug) |slug| state.alloc.free(slug);
        credential.team_slug = null;
    } else {
        credential.team_slug = null;
    }
    if (state.active_session) |*active| {
        clearActiveSessionBinding(state.alloc, active);
        active.api_key = state.api_key;
        active.credential_source = state.credential_source;
        active.credential_refresh_after_ms = state.credential_refresh_after_ms;
        active.account_id = state.account_id;
        if (authority_changed) active.session_rt.invalidateCacheWarming("credential_changed", true);
    }
    // The web search runtime borrows the key and the team, so it points at the new ones first.
    pointWebSearchAtSession(state);
    if (previous_key.len > 0) secret.zeroAndFree(state.alloc, previous_key);
    if (previous_team) |team| state.alloc.free(team);
    if (previous_account) |account_id| state.alloc.free(account_id);
}

noinline fn lockAuthority(state: *ServerState) void {
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
}

noinline fn unlockAuthority(state: *ServerState) void {
    state.subagent_authority_mutex.unlock(io_mod.getIo());
}

noinline fn deinitCredential(alloc: Allocator, credential: *credentials.Credential) void {
    credential.deinit(alloc);
}

noinline fn traceAdmit(provider: model_provider.ProviderId, outcome: []const u8) void {
    debug_trace.logf("auth", "event=auth.admit.v1 provider={t} outcome={s}", .{ provider, outcome });
}

noinline fn clearActiveSessionBinding(alloc: Allocator, active: *ActiveSessionState) void {
    if (active.bound_account_id) |account_id| alloc.free(account_id);
    if (active.bound_gateway_team) |team| alloc.free(team);
    active.bound_source = null;
    active.bound_account_id = null;
    active.bound_gateway_team = null;
}

noinline fn isTerminalCredentialError(err: anyerror) bool {
    if (err == error.ProviderCredentialUnavailable or err == error.StartupCredentialMissing or
        auth_runtime.isGoogleSessionDamagedError(err)) return true;
    return switch (auth_runtime.classifyCredentialFailure(.fx_login, err).reason) {
        .invalid_credential, .authority_changed => true,
        else => false,
    };
}

noinline fn matchesClearTarget(
    target_provider: ?model_provider.ProviderId,
    target_source: ?types.CredentialSource,
    expected_account_id: ?[]const u8,
    source: ?types.CredentialSource,
    account_id: ?[]const u8,
) bool {
    const src = source orelse return false;
    if (target_provider) |provider| return src != .host_managed and credentialMatchesProvider(src, provider);
    return src == target_source and (expected_account_id == null or optionalBytesEqual(account_id, expected_account_id));
}

noinline fn clearServerCredentialLocked(
    state: *ServerState,
    provider: model_provider.ProviderId,
    clear_state: bool,
    clear_active_in: bool,
) void {
    var clear_active = clear_active_in;
    if (clear_state) if (state.active_session) |*active| {
        const alias_key = state.api_key.len > 0 and active.api_key.len > 0 and active.api_key.ptr == state.api_key.ptr;
        const alias_acct = if (state.account_id) |sa|
            (if (active.account_id) |aa| aa.ptr == sa.ptr else false)
        else
            false;
        if (alias_key or alias_acct) clear_active = true;
    };
    const prev_source = state.credential_source;
    const prev_key = state.api_key;
    var prev_team = state.gateway_team;
    var prev_account = state.account_id;
    const had_state = clear_state and (prev_key.len > 0 or prev_source != null);
    const active_ptr = if (clear_active) (if (state.active_session) |*active| active else null) else null;
    const prev_active_source = if (active_ptr) |active| active.credential_source else null;
    const had_active = if (active_ptr) |active| active.api_key.len > 0 or prev_active_source != null else false;
    if (clear_state) {
        state.api_key = &.{};
        state.credential_source = null;
        state.credential_refresh_after_ms = null;
        state.account_id = null;
        state.gateway_team = null;
    }
    if (active_ptr) |active| {
        const same_owner = clear_state and active.credential_source == prev_source;
        if (active.bound_source == null and active.credential_source != null and (active.account_id == null or same_owner)) {
            active.bound_source = active.credential_source;
            if (same_owner) {
                if (active.account_id != null and prev_account != null) {
                    active.bound_account_id = prev_account;
                    prev_account = null;
                }
                active.bound_gateway_team = prev_team;
                prev_team = null;
            }
        }
        active.api_key = &.{};
        active.credential_source = null;
        active.credential_refresh_after_ms = null;
        active.account_id = null;
        if (had_active) active.session_rt.invalidateCacheWarming("credential_changed", true);
        if (clear_state) pointWebSearchAtSession(state) else configureWebSearch(state, &.{}, null, null, active.model);
    } else if (had_state) {
        if (state.active_session) |*active| {
            if (active.credential_source == null or active.credential_source == prev_source) {
                configureWebSearch(state, &.{}, null, null, active.model);
            }
        } else {
            configureWebSearch(state, &.{}, null, null, "");
        }
    }
    if (clear_state) {
        if (prev_key.len > 0) secret.zeroAndFree(state.alloc, prev_key);
        if (prev_team) |team| state.alloc.free(team);
        if (prev_account) |account_id| state.alloc.free(account_id);
        if (prev_source) |source| auth_runtime.invalidateRequestPathCredentialVerification(source);
    }
    if (prev_active_source) |source| {
        if (!clear_state or prev_source != source) auth_runtime.invalidateRequestPathCredentialVerification(source);
    }
    if (had_state or had_active) traceAdmit(provider, "cleared");
}

noinline fn clearServerCredential(
    state: *ServerState,
    target_provider: ?model_provider.ProviderId,
    target_source: ?types.CredentialSource,
    expected_account_id: ?[]const u8,
) void {
    lockAuthority(state);
    defer unlockAuthority(state);
    const active_ptr = if (state.active_session) |*active| active else null;
    const state_matches = matchesClearTarget(target_provider, target_source, expected_account_id, state.credential_source, state.account_id);
    const active_matches = if (active_ptr) |active|
        matchesClearTarget(target_provider, target_source, expected_account_id, active.credential_source, active.account_id)
    else
        false;
    if (!state_matches and !active_matches) return;
    const provider = target_provider orelse if (active_ptr) |active| active.provider else state.provider;
    clearServerCredentialLocked(state, provider, state_matches, active_matches);
}

noinline fn rejectIfAuthorityChangedLocked(
    state: *ServerState,
    provider: model_provider.ProviderId,
    credential: *const credentials.Credential,
) bool {
    const active = if (state.active_session) |*session| session else return false;
    const expected_source = active.credential_source orelse active.bound_source orelse return false;
    if (!credentialMatchesProvider(expected_source, provider)) return false;
    if (!credentials.sourceRefreshable(expected_source)) return false;
    const expected_account = if (active.credential_source != null) active.account_id else active.bound_account_id;
    const expected_team = if (active.credential_source != null) state.gateway_team else active.bound_gateway_team;
    if (refreshableAuthorityMatches(expected_source, expected_account, expected_team, expected_source == .fx_login, credential)) {
        return false;
    }
    auth_runtime.invalidateRequestPathCredentialVerification(credential.source);
    clearServerCredentialLocked(state, provider, state.credential_source == expected_source, true);
    traceAdmit(provider, "authority_changed");
    return true;
}

noinline fn prepareForAdmission(
    state: *ServerState,
    provider: model_provider.ProviderId,
) RouteCredentialError!?credentials.Credential {
    var prepared = (prepareCredentialForProviderWithPolicy(state, provider, false) catch |err| {
        if (isTerminalCredentialError(err)) clearServerCredential(state, provider, null, null);
        return err;
    }) orelse return null;
    lockAuthority(state);
    const rejected = rejectIfAuthorityChangedLocked(state, provider, &prepared);
    unlockAuthority(state);
    if (rejected) {
        deinitCredential(state.alloc, &prepared);
        return error.CredentialAuthorityChanged;
    }
    return prepared;
}

fn configureWebSearch(
    state: *ServerState,
    api_key: []const u8,
    credential_source: ?types.CredentialSource,
    gateway_team: ?[]const u8,
    worker_model: []const u8,
) void {
    state.web_search_runtime.configure(.{
        .api_key = api_key,
        .credential_source = credential_source,
        .gateway_team = gateway_team,
        .worker_model = worker_model,
        .gateway_retry_count = state.cfg.gateway_retry_count,
        .gateway_chat_url = state.cfg.gateway_chat_url,
    });
}

/// Points the web search runtime at the active session's credential and
/// worker model again. The runtime borrows them, and a switch of the model or
/// of the credential frees what it borrowed. Call with
/// `subagent_authority_mutex` held.
fn pointWebSearchAtSession(state: *ServerState) void {
    const session = if (state.active_session) |*active| active else return;
    configureWebSearch(state, session.api_key, session.credential_source, state.gateway_team, session.model);
}

/// Ensures the process and active ACP session use a credential authorized for
/// the final model route. Returns false when that route has no credential.
pub noinline fn selectCredentialForProvider(
    state: *ServerState,
    provider: model_provider.ProviderId,
) !bool {
    if (state.cfg.auth_mode == .host_managed) {
        lockAuthority(state);
        defer unlockAuthority(state);
        state.credential_source = .host_managed;
        state.credential_refresh_after_ms = null;
        state.account_id = null;
        state.gateway_team = null;
        if (state.active_session) |*active| {
            clearActiveSessionBinding(state.alloc, active);
            const changed = active.credential_source != .host_managed;
            active.credential_source = .host_managed;
            active.credential_refresh_after_ms = null;
            active.api_key = &.{};
            active.account_id = null;
            if (changed) active.session_rt.invalidateCacheWarming("credential_changed", true);
        }
        return true;
    }
    var prepared = (prepareForAdmission(state, provider) catch |err| {
        if (err == error.ProviderCredentialUnavailable) {
            traceAdmit(provider, "missing");
            return false;
        }
        return err;
    }) orelse return true;
    defer deinitCredential(state.alloc, &prepared);
    lockAuthority(state);
    defer unlockAuthority(state);
    if (rejectIfAuthorityChangedLocked(state, provider, &prepared)) return error.CredentialAuthorityChanged;
    if (sameCredentialAuthority(
        state.credential_source,
        state.account_id,
        state.gateway_team,
        prepared.source,
        prepared.accountId(),
        prepared.gatewayTeam(),
    ) and std.mem.eql(u8, state.api_key, prepared.token) and
        state.credential_refresh_after_ms == prepared.refresh_after_ms and
        (if (state.active_session) |*active|
            active.bound_source == null and
                active.credential_source == prepared.source and
                active.api_key.ptr == state.api_key.ptr
        else
            true))
    {
        traceAdmit(provider, "revalidated_unchanged");
        return true;
    }
    adoptServerCredential(state, &prepared);
    traceAdmit(provider, "adopted");
    return true;
}

/// True when requests on the provider's route carry no credential from this
/// server because the host authorizes them at its fetch edge.
fn hostManagesRoute(cfg: Config, provider: model_provider.ProviderId) bool {
    return model_provider.hostManagesRoute(provider, hostManagesProviderRoutes(cfg));
}

/// True for a libfx host that adds provider credentials at its fetch edge.
fn hostManagesProviderRoutes(cfg: Config) bool {
    return cfg.provider_auth_mode == .host_managed;
}

/// A tokenless credential that marks a route as authorized by the host.
fn hostManagedCredential() credentials.Credential {
    return .{ .token = &.{}, .source = .host_managed };
}

const subagent_agent_adapter = @import("../core/subagent/agent_adapter.zig");
const RouteCredentialError = subagent_agent_adapter.RouteCredentialError;
const CredentialInUse = subagent_agent_adapter.CredentialInUse;

/// Stages authorization without changing any in-flight credential storage.
/// The caller owns a non-null credential; null retains the current authorization.
pub fn prepareCredentialForProvider(state: *ServerState, provider: model_provider.ProviderId) RouteCredentialError!?credentials.Credential {
    return prepareCredentialForProviderWithPolicy(state, provider, true);
}

noinline fn prepareCredentialForProviderWithPolicy(
    state: *ServerState,
    provider: model_provider.ProviderId,
    allow_verified_stamp: bool,
) RouteCredentialError!?credentials.Credential {
    if (hostDecision(state.cfg, provider)) |decision| return decision.credential();
    var in_use_source: ?types.CredentialSource = null;
    if (liveCredentialFits(state, provider, allow_verified_stamp, &in_use_source)) {
        traceAdmit(provider, "reused_live");
        return null;
    }
    return try makeCredentialForRoute(state, state.alloc, state.cfg.gateway_provider.oauth_transport, provider, in_use_source);
}

/// A subagent's credential for `provider`, by the main agent's rule, except
/// that it keeps only `copy`, the credential it would send, never the live
/// session's, which a client's switch can change after the copy was taken.
/// The caller owns a non-null credential, allocated with `alloc`; null keeps
/// `copy`. A sign-in it refreshes goes through `transport`.
pub noinline fn prepareChildCredentialForRoute(
    state: *ServerState,
    alloc: Allocator,
    transport: @import("../core/auth/oauth_transport.zig").Provider,
    provider: model_provider.ProviderId,
    copy: CredentialInUse,
) RouteCredentialError!?credentials.Credential {
    if (hostDecision(state.cfg, provider)) |decision| return decision.credential();
    if (credentialFits(&copy, provider, io_mod.milliTimestamp(), false)) return null;
    var route_source = copy.source;
    var check_bound = false;
    if (copy.source == null) {
        lockAuthority(state);
        defer unlockAuthority(state);
        if (state.active_session) |*active| if (active.bound_source) |bs| {
            if (credentialMatchesProvider(bs, provider) and credentials.sourceRefreshable(bs)) {
                route_source = bs;
                check_bound = true;
            }
        };
    }
    var prepared = try makeCredentialForRoute(state, alloc, transport, provider, route_source);
    const rejected = if (check_bound) blk: {
        lockAuthority(state);
        defer unlockAuthority(state);
        const active = if (state.active_session) |*session| session else break :blk false;
        const bs = active.bound_source orelse break :blk false;
        break :blk credentialMatchesProvider(bs, provider) and credentials.sourceRefreshable(bs) and
            !refreshableAuthorityMatches(bs, active.bound_account_id, active.bound_gateway_team, bs == .fx_login, &prepared);
    } else if (copy.source) |src|
        credentialMatchesProvider(src, provider) and credentials.sourceRefreshable(src) and
            !refreshableAuthorityMatches(src, copy.account_id, copy.gateway_team, src == .fx_login, &prepared)
    else
        false;
    if (rejected) {
        const source = prepared.source;
        deinitCredential(alloc, &prepared);
        auth_runtime.invalidateRequestPathCredentialVerification(source);
        return error.CredentialAuthorityChanged;
    }
    return prepared;
}

/// What the host decides for a route before fx looks at a credential of its own.
const HostDecision = enum {
    /// Host-managed auth: the turn keeps the host's credential.
    keep,
    /// A route the host manages: the turn sends the host marker.
    host_marker,

    fn credential(self: HostDecision) ?credentials.Credential {
        return switch (self) {
            .keep => null,
            .host_marker => hostManagedCredential(),
        };
    }
};

/// Null when fx decides the route's credential itself.
fn hostDecision(cfg: Config, provider: model_provider.ProviderId) ?HostDecision {
    if (cfg.auth_mode == .host_managed) return .keep;
    if (hostManagesRoute(cfg, provider)) return .host_marker;
    return null;
}

/// True when `in_use` fits `provider`'s route and needs no refresh. A
/// configured provider's credential is always made again. Refreshable sources
/// revalidate unless `allow_verified_stamp` is true and the stamp is fresh.
noinline fn credentialFits(
    in_use: *const CredentialInUse,
    provider: model_provider.ProviderId,
    now_ms: i64,
    allow_verified_stamp: bool,
) bool {
    if (provider == .configured or !credentialMatchesProvider(in_use.source, provider) or
        !credentialReadyAt(in_use.source, in_use.token, in_use.refresh_after_ms, now_ms))
    {
        return false;
    }
    if (in_use.source) |source| {
        if (credentials.sourceRefreshable(source) and
            !(allow_verified_stamp and auth_runtime.requestPathCredentialVerifiedRecently(source)))
        {
            return false;
        }
    }
    return true;
}

/// The main agent's check: the active session's credential, then the server's.
fn liveCredentialFits(
    state: *ServerState,
    provider: model_provider.ProviderId,
    allow_verified_stamp: bool,
    in_use_source: *?types.CredentialSource,
) bool {
    const now_ms = io_mod.milliTimestamp();
    // The credential in use is read under the lock a subagent's refresh publishes under.
    lockAuthority(state);
    defer unlockAuthority(state);
    const active_ptr = if (state.active_session) |*active| active else null;
    var live_source: ?types.CredentialSource = null;
    for ([3]?types.CredentialSource{
        state.credential_source,
        if (active_ptr) |active| active.credential_source else null,
        if (active_ptr) |active| active.bound_source else null,
    }) |candidate| {
        if (credentialMatchesProvider(candidate, provider)) {
            live_source = candidate;
            break;
        }
    }
    // Through a pointer: a copy would read the session's cancel flags,
    // which the reader stores without this lock on `session/cancel`.
    if (active_ptr) |active| {
        const active_in_use: CredentialInUse = .{
            .source = active.credential_source,
            .token = active.api_key,
            .refresh_after_ms = active.credential_refresh_after_ms,
        };
        if (credentialFits(&active_in_use, provider, now_ms, allow_verified_stamp)) {
            in_use_source.* = active.credential_source;
            return true;
        }
    }
    in_use_source.* = live_source;
    const state_in_use: CredentialInUse = .{
        .source = state.credential_source,
        .token = state.api_key,
        .refresh_after_ms = state.credential_refresh_after_ms,
    };
    return credentialFits(&state_in_use, provider, now_ms, allow_verified_stamp);
}

/// A new credential for `provider`'s route: the host's Gateway key, or a
/// sign-in, which prefers `in_use_source` when it fits the route. Owned by
/// the caller, allocated with `alloc`.
noinline fn makeCredentialForRoute(
    state: *ServerState,
    alloc: Allocator,
    transport: @import("../core/auth/oauth_transport.zig").Provider,
    provider: model_provider.ProviderId,
    in_use_source: ?types.CredentialSource,
) RouteCredentialError!credentials.Credential {
    if (provider == .gateway and state.cfg.credential_override != null) return .{
        .token = try alloc.dupe(u8, state.cfg.credential_override.?),
        .source = .ai_gateway_api_key,
    };
    if (state.cfg.minimalKernel()) return error.ProviderCredentialUnavailable;
    const matching = if (credentialMatchesProvider(in_use_source, provider)) in_use_source else null;
    const preferred: ?types.CredentialSource = if (provider == .gateway)
        state.gateway_source_preference orelse if (matching) |src| (if (credentials.sourceRefreshable(src)) src else null) else null
    else
        matching;
    return (try auth_runtime.prepareCredential(
        alloc,
        transport,
        state.cfg.secret_store,
        provider,
        preferred,
    )) orelse error.ProviderCredentialUnavailable;
}

test "a second initialize keeps the sandbox policy the first one loaded" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var state: ServerState = undefined;
    state.alloc = std.testing.allocator;
    var loaded: sandbox_policy.Policy = undefined;
    state.sandbox_policy = &loaded;
    loadSandboxPolicyOnce(&state);
    try std.testing.expect(state.sandbox_policy.? == &loaded);
}

test "ACP credential preparation preserves the existing borrowed credential" {
    const alloc = std.testing.allocator;
    var state: ServerState = undefined;
    state.alloc = alloc;
    state.subagent_authority_mutex = .init;
    state.cfg.auth_mode = .local;
    state.cfg.credential_override = "next-token";
    state.active_session = null;
    state.credential_source = .configured;
    state.api_key = try alloc.dupe(u8, "active-token");
    defer secret.zeroAndFree(alloc, state.api_key);
    const borrowed = state.api_key;
    var prepared = (try prepareCredentialForProvider(&state, .gateway)).?;
    defer prepared.deinit(alloc);
    try std.testing.expectEqualStrings("next-token", prepared.token);
    try std.testing.expectEqualStrings("active-token", borrowed);
    try std.testing.expect(state.api_key.ptr == borrowed.ptr);
    try std.testing.expectEqual(types.CredentialSource.configured, state.credential_source.?);
}

test "ACP provider routes are host-managed only when configured and never leak into Gateway" {
    const alloc = std.testing.allocator;
    var state: ServerState = undefined;
    state.alloc = alloc;
    state.subagent_authority_mutex = .init;
    state.cfg.auth_mode = .local;
    state.cfg.provider_auth_mode = .host_managed;
    state.cfg.credential_override = "gateway-key";
    state.active_session = null;
    state.api_key = &.{};
    state.credential_refresh_after_ms = null;
    state.account_id = null;
    state.gateway_team = null;

    // A Codex turn leaves the process host-managed with no token.
    var codex = (try prepareCredentialForProvider(&state, .codex)).?;
    try std.testing.expectEqual(types.CredentialSource.host_managed, codex.source);
    try std.testing.expectEqual(@as(usize, 0), codex.token.len);
    adoptServerCredential(&state, &codex);
    codex.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.host_managed, state.credential_source.?);

    // The next Gateway turn gets its own key, not the host-managed source.
    var gateway = (try prepareCredentialForProvider(&state, .gateway)).?;
    defer gateway.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.ai_gateway_api_key, gateway.source);
    try std.testing.expectEqualStrings("gateway-key", gateway.token);

    // A Grok turn is host-managed the same way.
    var grok = (try prepareCredentialForProvider(&state, .grok)).?;
    defer grok.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.host_managed, grok.source);
    try std.testing.expectEqual(@as(usize, 0), grok.token.len);

    // So is a configured provider: the host adds its API key, if any.
    const configured = model_provider.parse("local").?;
    var custom = (try prepareCredentialForProvider(&state, configured)).?;
    defer custom.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.host_managed, custom.source);
    try std.testing.expectEqual(@as(usize, 0), custom.token.len);

    // Without the policy each provider needs its own credential.
    state.cfg.provider_auth_mode = .local;
    try std.testing.expect(!hostManagesRoute(state.cfg, .codex));
    try std.testing.expect(!hostManagesRoute(state.cfg, .grok));
    try std.testing.expect(!hostManagesRoute(state.cfg, configured));
    try std.testing.expect(!hostManagesRoute(state.cfg, .gateway));
}

pub fn streamProviderFor(
    state: *const ServerState,
    provider: model_provider.ProviderId,
) @import("../core/agent/stream_provider.zig").Provider {
    return state.cfg.provider_set.select(provider).agent_stream_or_unavailable();
}

fn catalogProviderFor(
    state: *const ServerState,
    provider: model_provider.ProviderId,
) ?@import("../core/gateway/model_catalog.zig").Provider {
    return state.cfg.provider_set.select(provider).model_catalog;
}

pub noinline fn refreshModelCredential(
    raw: *anyopaque,
    alloc: Allocator,
    source: types.CredentialSource,
    mode: auth_runtime.CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    rejected_token: ?[]const u8,
) !?[]u8 {
    const state: *ServerState = @ptrCast(@alignCast(raw));
    var refreshed = (auth_runtime.refreshRequestPathCredential(
        state.cfg.gateway_provider.oauth_transport,
        state.alloc,
        source,
        mode,
        expected_account_id,
        rejected_token,
    ) catch |err| {
        if (isTerminalCredentialError(err)) clearServerCredential(state, null, source, expected_account_id);
        return err;
    }) orelse return null;
    defer deinitCredential(state.alloc, &refreshed);

    const worker_token = try alloc.dupe(u8, refreshed.token);
    errdefer secret.zeroAndFree(alloc, worker_token);
    publishRefreshedCredential(
        state,
        &refreshed,
        expected_account_id,
        source == .fx_login,
    ) catch |err| {
        if (isTerminalCredentialError(err)) {
            auth_runtime.invalidateRequestPathCredentialVerification(source);
            clearServerCredential(state, null, source, expected_account_id);
        }
        return err;
    };
    return worker_token;
}

fn publishRefreshedCredential(
    state: *ServerState,
    refreshed: *credentials.Credential,
    expected_account_id: ?[]const u8,
    check_team: bool,
) !void {
    // A subagent's turn refreshes from its own thread, and the server's credential, team and
    // account are what a switch of the provider replaces, so the checks, the reads of the team
    // included, and the adoption are one step under the lock.
    lockAuthority(state);
    defer unlockAuthority(state);
    if (state.credential_source != refreshed.source) {
        debug_trace.logf("auth", "ACP credential publication rejected stage=state_source", .{});
        return error.CredentialAuthorityChanged;
    }
    if (expected_account_id) |expected| {
        const refreshed_account = refreshed.accountId() orelse {
            debug_trace.logf("auth", "ACP credential publication rejected stage=refreshed_account_missing", .{});
            return error.ChatGptAccountChanged;
        };
        const state_account = state.account_id orelse {
            debug_trace.logf("auth", "ACP credential publication rejected stage=state_account_missing", .{});
            return error.ChatGptAccountChanged;
        };
        if (!std.mem.eql(u8, expected, refreshed_account)) {
            debug_trace.logf("auth", "ACP credential publication rejected stage=refreshed_account_changed", .{});
            return error.ChatGptAccountChanged;
        }
        if (!std.mem.eql(u8, expected, state_account)) {
            debug_trace.logf("auth", "ACP credential publication rejected stage=state_account_changed", .{});
            return error.ChatGptAccountChanged;
        }
    } else if (state.account_id) |state_account| {
        if (!optionalBytesEqual(state_account, refreshed.accountId())) {
            debug_trace.logf("auth", "ACP credential publication rejected stage=state_account_changed", .{});
            return error.CredentialAuthorityChanged;
        }
    }
    if (check_team) {
        const refreshed_team = refreshed.gatewayTeam() orelse return error.CredentialAuthorityChanged;
        const state_team = state.gateway_team orelse return error.CredentialAuthorityChanged;
        if (!std.mem.eql(u8, state_team, refreshed_team)) return error.CredentialAuthorityChanged;
    }
    if (state.active_session) |*active| {
        if (active.credential_source != refreshed.source) {
            debug_trace.logf("auth", "ACP credential publication rejected stage=active_source", .{});
            return error.CredentialAuthorityChanged;
        }
        if (expected_account_id) |expected| {
            const active_account = active.account_id orelse {
                debug_trace.logf("auth", "ACP credential publication rejected stage=active_account_missing", .{});
                return error.ChatGptAccountChanged;
            };
            if (!std.mem.eql(u8, expected, active_account)) {
                debug_trace.logf("auth", "ACP credential publication rejected stage=active_account_changed", .{});
                return error.ChatGptAccountChanged;
            }
        }
    }
    adoptServerCredential(state, refreshed);
}

/// The native session store; null when it could not open (no `HOME`). The
/// wasm host keeps sessions in the JS host's snapshot store instead.
pub fn sessionsStore(state: *ServerState) ?*session_adapter.Store {
    return if (state.sessions_v2) |*store| store else null;
}

pub fn releaseActiveSession(state: *ServerState) !void {
    clearPendingLegacyUrls(state);
    if (state.active_session == null) return;
    disableSubagentHost(state);
    destroyActiveSession(state);
}

fn closeActiveSession(state: *ServerState) !void {
    if (state.active_session == null) return;
    disableSubagentHost(state);
    destroyActiveSession(state);
}

/// The client leaves the active session for another, or closes it: its
/// subagents stop as cancelled and owe no report, and nothing they posted for
/// it stays for the session that follows (D41, D97; the app does the same in
/// `stopSet`). The tree closes first, so no work the stop ends owes a report,
/// and the host is joined before the queue is dropped, so nothing posts after
/// it. A quit leaves reports owed and loses no queue it could keep, so it calls
/// neither this nor `stopSubagentsForReopen`. A reload of the same session
/// under the same `cwd` keeps what the session holds and opens nothing again,
/// so it calls neither either. Call this before `releaseActiveSession` or
/// `closeActiveSession`.
pub fn stopSubagentsForSwitch(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    if (state.cfg.allowsNativeTools()) if (state.subagent_host) |host| host.closeTree();
    disableSubagentHost(state);
    dropQueuedMail(state, active.session_id, .all, "session_switch");
}

/// The client loads the active session again under another `cwd`: the session
/// is released and opened again from its log. It is the same session, so its
/// subagents stop as a quit stops them, and what they owe stays owed. The
/// open log hands each owed report out once, as a restart's does, so the
/// reports the host queued, before the load or while it stopped, are dropped
/// once the host is joined, and each runs once. A message or notice a child
/// sent is in no log, so it stays queued, in its order, and runs as a turn of
/// the reopened session. Call this before `releaseActiveSession`.
pub fn stopSubagentsForReopen(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    disableSubagentHost(state);
    dropQueuedMail(state, active.session_id, .owed_reports, "session_reload");
}

/// What a drop takes of the mail `postAcpReport` queued.
const DropScope = enum {
    /// Every item: the session goes, and its mail with it.
    all,
    /// The reports the session's log still owes, those with a work id. A
    /// message or notice, and a report with no work id, is in no log.
    owed_reports,

    fn takes(scope: DropScope, call: ?*const ReportCall) bool {
        return switch (scope) {
            .all => true,
            .owed_reports => if (call) |value| value.outcome != null and value.work_id.len > 0 else false,
        };
    }
};

/// Drops the mail `postAcpReport` queued for `session_id` that no prompt took
/// and `scope` names, and names each item in the trace with `reason`. A
/// report that was owed stays owed in the session's log, which posts it again
/// when the session opens. A message a child sent is in no log of the parent,
/// so a drop of it leaves only the child's own log and the trace line.
fn dropQueuedMail(state: *ServerState, session_id: []const u8, scope: DropScope, reason: []const u8) void {
    const alloc = std.heap.c_allocator;
    state.report_mutex.lockUncancelable(io_mod.getIo());
    defer state.report_mutex.unlock(io_mod.getIo());
    const Drop = struct {
        state: *ServerState,
        session_id: []const u8,
        scope: DropScope,
        reason: []const u8,

        fn decide(self: *@This(), place: usize, queued: *const worker_runtime.QueuedPrompt) bool {
            const call: ?*const ReportCall = if (place < self.state.report_calls.items.len) &self.state.report_calls.items[place] else null;
            if (!self.scope.takes(call)) return false;
            debug_trace.logf("acp", "event=subagent_mail_dropped session={s} kind={s} child={s} work={s} reason={s}", .{
                self.session_id,
                @tagName(queued.mail),
                if (call) |value| value.child_id else "",
                if (call) |value| value.work_id else "",
                self.reason,
            });
            return true;
        }
    };
    var drop: Drop = .{ .state = state, .session_id = session_id, .scope = scope, .reason = reason };
    _ = state.worker.discardQueuedWhere(alloc, &drop, Drop.decide);
    // The calls of the mail that stays keep their places, one for one.
    var kept: usize = 0;
    for (state.report_calls.items) |*call| {
        if (scope.takes(call)) {
            call.deinit(alloc);
        } else {
            state.report_calls.items[kept] = call.*;
            kept += 1;
        }
    }
    state.report_calls.shrinkRetainingCapacity(kept);
}

/// Loads the process's sandbox policy once. A second `initialize` keeps the policy the first one loaded:
/// active sessions hold its pointer, and loading again would leave the first policy unreleased.
fn loadSandboxPolicyOnce(state: *ServerState) void {
    if (comptime host_target.is_wasm) return;
    if (state.sandbox_policy != null) return;
    state.sandbox_policy = sandbox_policy.loadForProcess(state.alloc);
}

fn destroyActiveSession(state: *ServerState) void {
    if (state.active_session == null) return;
    // Before anything of the session goes: a command's call may still use it.
    endMcpCallAgent(state);
    const active = if (state.active_session) |*session| session else return;
    // Every ACP session end comes here, including a session that a new one replaces. The user's
    // SessionEnd hooks see it while its id is still alive.
    if (comptime experiment_build.included and !host_target.is_wasm) {
        if (state.hooksRuntime()) |rt| rt.endSession(active.session_id, if (state.ending) "exit" else "other", active.permission_mode.label());
    }
    if (active.title_task) |task| {
        debug_trace.logf("session", "event=title_generation_dropped reason=session_release", .{});
        task.destroy();
    }
    // `forgetSession` reads `active.session_id`, so clear its remote mark before freeing it.
    if (comptime experiment_build.included and !host_target.is_wasm) {
        if (state.sandbox_policy) |policy| policy.remote.forgetSession(active.session_id);
    }
    state.alloc.free(active.session_id);
    state.alloc.free(active.model);
    if (active.client_system_prompt.len > 0) state.alloc.free(active.client_system_prompt);
    active.tool_identities.deinit(state.alloc);
    active.steering.deinit(state.alloc);
    active.staged_images.deinit(state.alloc);
    active.staging_needed.deinit(state.alloc);
    types.freePermissionGrantSlice(state.alloc, active.session_grants);
    if (comptime !host_target.is_wasm) {
        if (state.cfg.allowsAcpMcp()) if (active.mcp_host) |h| {
            std.debug.assert(h.leases == 0);
            h.destroy();
        };
    }
    active.session_rt.deinit(state.alloc);
    // Before the session closes: a start capture still running uses it.
    active.turn_capture.deinit();
    active.sink.close();
    clearActiveSessionBinding(state.alloc, active);
    state.active_session = null;
}

/// When a new host posts the reports a restart left owed.
pub const OwedReports = enum {
    now,
    /// The caller posts them with `postOwedReports`: a paged load, once its
    /// newest page is sent, since finding them reads the whole log.
    later,
};

pub fn enableSubagentHostResuming(state: *ServerState, owed: OwedReports) void {
    if (!state.cfg.allowsNativeTools()) return;
    disableSubagentHost(state);
    const active = if (state.active_session) |*session| session else return;
    const children = subagent_child_state.V2Children.forSink(state.alloc, active.sink, active.workspace_root) orelse return;
    enableSubagentHostV2(state, active, children, owed);
}

/// Posts the reports the active session's log still owes, for a host enabled
/// with `.later`. They wait for the session's next prompt either way.
pub fn postOwedReports(state: *ServerState) void {
    if (state.subagent_host == null) return;
    resumeOwedReports(state, state.subagent_v2_children orelse return);
}

/// Subagents on v2 keep their state in the session's log (D22). A host that
/// cannot start leaves them off and says why, as on v1.
fn enableSubagentHostV2(state: *ServerState, active: *ActiveSessionState, children_value: subagent_child_state.V2Children, owed: OwedReports) void {
    const children = state.alloc.create(subagent_child_state.V2Children) catch |err| {
        debug_trace.logf("acp", "subagent host unavailable session={s} err={t}", .{ active.session_id, err });
        return;
    };
    children.* = children_value;
    state.subagent_host = subagent_tool_host.Runtime.create(
        state.alloc,
        children,
        .{ .context = state, .resolve_fn = resolveSubagentAuthority, .parent_permission_mode_fn = subagentParentPermissionMode },
        .{ .context = state, .run_fn = prompt_handler.runSubagentChild },
    ) catch |err| {
        debug_trace.logf("acp", "subagent host unavailable session={s} err={t}", .{ active.session_id, err });
        children.deinit();
        state.alloc.destroy(children);
        return;
    };
    // A child whose profile lists a tool kept behind toolbox keeps toolbox.
    state.subagent_host.?.authority_resolver.toolbox_behind = &state.toolbox_behind;
    // The client's person answers main's prompts, so a child's change that only a person may allow can reach them.
    state.subagent_host.?.managed.person_at_root = true;
    state.subagent_host.?.report_sink = .{ .context = state, .post_fn = postAcpReport };
    state.subagent_host.?.quiet_wake = catalog_update.subagentsQuietWakeFd(state);
    state.subagent_v2_children = children;
    // What a restart left owed reaches the session as its next turns.
    if (owed == .now) resumeOwedReports(state, children);
}

/// Posts the reports the log behind `children` still owes. The notice of a
/// subagent the host left out is held until the open sends it after the
/// history it replays (`prompt.sendHeldStoreNotices`).
fn resumeOwedReports(state: *ServerState, children: *subagent_child_state.V2Children) void {
    state.clearStoreNotices();
    state.subagent_host.?.resumeReportsWithNotice(children, .{ .context = state, .emit = holdStoreNotice });
}

/// Keeps a store notice in `ServerState.store_notices` until the open sends
/// it. One that can't be kept is dropped, with a trace.
fn holdStoreNotice(context: ?*anyopaque, text: []const u8) void {
    const state: *ServerState = @ptrCast(@alignCast(context.?));
    const copy = state.alloc.dupe(u8, text) catch {
        debug_trace.logf("acp", "dropped a store notice: bytes={d} reason=out_of_memory", .{text.len});
        return;
    };
    state.store_notices.append(state.alloc, copy) catch {
        state.alloc.free(copy);
        debug_trace.logf("acp", "dropped a store notice: bytes={d} reason=out_of_memory", .{text.len});
    };
}

/// The host's report sink: queues the report or message for the prompt,
/// which runs it as the session's next turn once its own turn ends.
fn postAcpReport(
    raw: ?*anyopaque,
    _: *subagent_tool_host.Runtime,
    delivery: subagent_tool_host.Delivery,
) subagent_tool_host.PostReportError!void {
    const state: *ServerState = @ptrCast(@alignCast(raw.?));
    const alloc = std.heap.c_allocator;
    const text = switch (delivery) {
        .report => |report| try subagent_reports.message(alloc, report, state.turn_settings.max_tool_result_bytes),
        .message => |message| try subagent_reports.messageText(alloc, message.agent, message.child_id, message.text, state.turn_settings.max_tool_result_bytes, null, message.user_typed),
    };
    var owns_text = true;
    defer if (owns_text) alloc.free(text);
    var call = try ReportCall.init(alloc, delivery);
    var owns_call = true;
    defer if (owns_call) call.deinit(alloc);
    state.report_mutex.lockUncancelable(io_mod.getIo());
    defer state.report_mutex.unlock(io_mod.getIo());
    try state.report_calls.append(alloc, call);
    owns_call = false;
    state.worker.postMail(alloc, .{
        .prompt = text,
        .images = &.{},
        .model = &.{},
        .api_key = &.{},
        .permission_mode = .ask,
        .history = &.{},
        .grants = &.{},
        .author = .child,
        .mail = if (delivery == .report) .report else .message,
    }) catch |err| {
        var dropped = state.report_calls.pop().?;
        dropped.deinit(alloc);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.QueueFull => error.QueueFull,
            else => error.AgentGone,
        };
    };
    owns_text = false;
}

/// What a queued report answers. All strings are owned (`std.heap.c_allocator`).
const ReportCall = struct {
    /// The subagent call that sent the work; empty for a message a child sent.
    call_id: []u8,
    child_id: []u8,
    work_id: []u8,
    /// How the work ended; null for a message.
    outcome: ?subagent_child_state.Outcome,

    fn init(alloc: Allocator, delivery: subagent_tool_host.Delivery) !ReportCall {
        const call_id = try alloc.dupe(u8, switch (delivery) {
            .report => |report| report.call_id,
            .message => "",
        });
        errdefer alloc.free(call_id);
        const child_id = try alloc.dupe(u8, switch (delivery) {
            .report => |report| report.child_id,
            .message => |message| message.child_id,
        });
        errdefer alloc.free(child_id);
        const work_id = try alloc.dupe(u8, switch (delivery) {
            .report => |report| report.work_id,
            .message => "",
        });
        return .{ .call_id = call_id, .child_id = child_id, .work_id = work_id, .outcome = switch (delivery) {
            .report => |report| report.outcome,
            .message => null,
        } };
    }

    pub fn deinit(self: *ReportCall, alloc: Allocator) void {
        alloc.free(self.call_id);
        alloc.free(self.child_id);
        alloc.free(self.work_id);
    }
};

/// One queued ACP report paired with the subagent call it answers. Both fields
/// are owned by the caller and freed with `std.heap.c_allocator`.
pub const QueuedReport = struct {
    prompt: worker_runtime.QueuedPrompt,
    call: ?ReportCall,

    pub fn deinit(self: *QueuedReport, alloc: Allocator) void {
        worker_runtime.freeQueuedPrompt(alloc, self.prompt);
        if (self.call) |*call| call.deinit(alloc);
    }
};

/// Fixed-capacity batch of trailing queued ACP reports returned by
/// `takeQueuedReportContinuations` without heap allocation, so popping after
/// copying can never fail mid-batch (`RULES.md` D9).
const QueuedReportBatch = struct {
    items: [worker_runtime.max_absorbed_continuations]QueuedReport = undefined,
    len: usize = 0,

    pub fn slice(self: *const QueuedReportBatch) []const QueuedReport {
        return self.items[0..self.len];
    }

    pub fn deinit(self: *QueuedReportBatch, alloc: Allocator) void {
        for (self.items[0..self.len]) |*entry| entry.deinit(alloc);
        self.len = 0;
    }
};

/// Trailing matching `.report` continuations copied into the turn's arena for
/// step-0 steering alongside their popped queue entries (released via
/// `batch.deinit(std.heap.c_allocator)`).
const DrainedReportContinuations = struct {
    messages: []worker_runtime.SteeringMessage = &.{},
    batch: QueuedReportBatch = .{},
};

/// Takes the oldest queued entry paired with its `ReportCall` atomically under
/// `state.report_mutex` (matching `postAcpReport`'s lock order
/// `report_mutex -> worker_mutex`). Returns null when no prompt waits.
/// Infallible: the caller owns the entry's fields and releases them via
/// `deinit(std.heap.c_allocator)`.
pub fn takeQueuedReport(state: *ServerState) ?QueuedReport {
    const prompt_alloc = std.heap.c_allocator;
    state.report_mutex.lockUncancelable(io_mod.getIo());
    defer state.report_mutex.unlock(io_mod.getIo());
    const lead = state.worker.takeQueuedPrompt(prompt_alloc) orelse return null;
    const lead_call: ?ReportCall = if (state.report_calls.items.len > 0) state.report_calls.orderedRemove(0) else null;
    return .{ .prompt = lead, .call = lead_call };
}

/// Copies up to `worker_runtime.max_absorbed_continuations` contiguous trailing
/// `.continuation` `.report` entries matching `lead_author` (within
/// `worker_runtime.max_absorbed_bytes`) into `arena`, then pops them together
/// with their `ReportCall` entries atomically under `state.report_mutex`
/// (matching `postAcpReport`'s lock order `report_mutex -> worker_mutex`).
/// Queued `.message` entries never coalesce with `.report` entries so each
/// message keeps its own ACP turn. An allocation failure in `arena` leaves both
/// the worker queue and `report_calls` untouched (`RULES.md` D9).
pub fn takeQueuedReportContinuations(
    state: *ServerState,
    arena: Allocator,
    lead_author: worker_runtime.MessageAuthor,
) Allocator.Error!DrainedReportContinuations {
    const prompt_alloc = std.heap.c_allocator;
    state.report_mutex.lockUncancelable(io_mod.getIo());
    defer state.report_mutex.unlock(io_mod.getIo());
    var popped: [worker_runtime.max_absorbed_continuations]worker_runtime.QueuedPrompt = undefined;
    const messages = try state.worker.takeMatchingContinuations(
        prompt_alloc,
        arena,
        lead_author,
        .report,
        worker_runtime.max_absorbed_bytes,
        &popped,
    );
    // Avoid default-initializing `DrainedReportContinuations` /
    // `QueuedReportBatch` with `.{}` so Zig does not emit a ~41.5 KiB (wasm32)
    // zeroed `.rodata` template or copy an extra `batch` on the stack.
    var drained: DrainedReportContinuations = undefined;
    drained.messages = messages;
    drained.batch.len = messages.len;
    for (popped[0..messages.len], 0..) |prompt, i| {
        const call: ?ReportCall = if (state.report_calls.items.len > 0) state.report_calls.orderedRemove(0) else null;
        drained.batch.items[i] = .{ .prompt = prompt, .call = call };
    }
    return drained;
}

test "takeQueuedReport and takeQueuedReportContinuations pair atomically, honor caps, and preserve queue on OOM" {
    const agent_frame = @import("../core/shared/agent_frame.zig");
    const alloc = std.testing.allocator;
    const prompt_alloc = std.heap.c_allocator;
    var state: ServerState = undefined;
    state.worker = .{};
    state.report_calls = .empty;
    state.report_mutex = .init;
    state.turn_settings = .{};
    defer {
        state.worker.deinit(prompt_alloc);
        for (state.report_calls.items) |*call| call.deinit(prompt_alloc);
        state.report_calls.deinit(prompt_alloc);
    }
    var host: subagent_tool_host.Runtime = undefined;

    try std.testing.expect(takeQueuedReport(&state) == null);

    const call_ids = [_][]const u8{ "call-1", "call-2", "call-3" };
    for (call_ids) |cid| {
        try postAcpReport(&state, &host, .{ .report = .{ .agent = "reviewer", .child_id = "c1", .work_id = cid, .call_id = cid, .outcome = .completed, .output = cid } });
    }
    var lead = takeQueuedReport(&state) orelse return error.TestExpectedQueuedReport;
    defer lead.deinit(prompt_alloc);
    try std.testing.expectEqualStrings("call-1", lead.call.?.call_id);
    try std.testing.expectEqual(@as(usize, 2), state.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 2), state.report_calls.items.len);

    // Allocation failures while copying trailing reports must leave both queues untouched.
    for ([_]usize{ 0, 1, 2 }) |fail_index| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, takeQueuedReportContinuations(&state, failing.allocator(), lead.prompt.author));
        try std.testing.expectEqual(@as(usize, 2), state.worker.queuedPromptCount());
        try std.testing.expectEqual(@as(usize, 2), state.report_calls.items.len);
        try std.testing.expectEqualStrings("call-2", state.report_calls.items[0].call_id);
        try std.testing.expectEqualStrings("call-3", state.report_calls.items[1].call_id);
    }

    var drained = try takeQueuedReportContinuations(&state, alloc, lead.prompt.author);
    defer worker_runtime.freeSteeringMessages(alloc, drained.messages);
    defer drained.batch.deinit(prompt_alloc);
    const entries = drained.batch.slice();
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqual(@as(usize, 2), drained.messages.len);
    for (call_ids[1..], 0..) |cid, i| {
        try std.testing.expectEqualStrings(cid, entries[i].call.?.call_id);
        const sender = (try agent_frame.reportSender(alloc, drained.messages[i].text)) orelse return error.TestExpectedReportSender;
        defer sender.deinit();
        try std.testing.expectEqualStrings("c1", sender.value.child_id);
        try std.testing.expectEqualStrings(cid, sender.value.work_id);
    }
    const joined = try std.mem.join(alloc, "\n\n", &.{ lead.prompt.prompt, drained.messages[0].text });
    defer alloc.free(joined);
    try std.testing.expect((try agent_frame.reportSender(alloc, joined)) == null);
    try std.testing.expectEqual(@as(usize, 0), state.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 0), state.report_calls.items.len);
    try std.testing.expect(!state.worker.isProcessing());

    const total = worker_runtime.max_absorbed_continuations + 5;
    for (0..total) |i| {
        var buf: [16]u8 = undefined;
        const cid = try std.mem.print(&buf, "burst-{d}", .{i});
        try postAcpReport(&state, &host, .{ .report = .{ .agent = "reviewer", .child_id = "c1", .work_id = cid, .call_id = cid, .outcome = .completed, .output = "ok" } });
    }
    var burst_lead = takeQueuedReport(&state) orelse return error.TestExpectedQueuedReport;
    defer burst_lead.deinit(prompt_alloc);
    var capped = try takeQueuedReportContinuations(&state, alloc, burst_lead.prompt.author);
    defer worker_runtime.freeSteeringMessages(alloc, capped.messages);
    defer capped.batch.deinit(prompt_alloc);
    try std.testing.expectEqual(worker_runtime.max_absorbed_continuations, capped.batch.slice().len);
    try std.testing.expectEqual(@as(usize, 4), state.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 4), state.report_calls.items.len);
    try std.testing.expectEqualStrings("burst-33", state.report_calls.items[0].call_id);
}

test "takeQueuedReportContinuations keeps queued child messages separate from reports while coalescing reports" {
    const alloc = std.testing.allocator;
    const prompt_alloc = std.heap.c_allocator;
    var state: ServerState = undefined;
    state.worker = .{};
    state.report_calls = .empty;
    state.report_mutex = .init;
    state.turn_settings = .{};
    defer {
        state.worker.deinit(prompt_alloc);
        for (state.report_calls.items) |*call| call.deinit(prompt_alloc);
        state.report_calls.deinit(prompt_alloc);
    }
    var host: subagent_tool_host.Runtime = undefined;

    try postAcpReport(&state, &host, .{ .message = .{ .to = .owner, .agent = "mailer", .child_id = "c1", .text = "note-1" } });
    try postAcpReport(&state, &host, .{ .report = .{ .agent = "mailer", .child_id = "c1", .work_id = "w1", .call_id = "call-1", .outcome = .completed, .output = "done-1" } });
    try postAcpReport(&state, &host, .{ .report = .{ .agent = "mailer", .child_id = "c1", .work_id = "w2", .call_id = "call-2", .outcome = .completed, .output = "done-2" } });
    try postAcpReport(&state, &host, .{ .message = .{ .to = .owner, .agent = "mailer", .child_id = "c1", .text = "note-2" } });

    var first = takeQueuedReport(&state) orelse return error.TestExpectedQueuedReport;
    defer first.deinit(prompt_alloc);
    try std.testing.expect(first.prompt.mail == .message);
    try std.testing.expectEqualStrings("", first.call.?.call_id);
    try std.testing.expect(first.call.?.outcome == null);

    var second = takeQueuedReport(&state) orelse return error.TestExpectedQueuedReport;
    defer second.deinit(prompt_alloc);
    try std.testing.expect(second.prompt.mail == .report);
    try std.testing.expectEqualStrings("call-1", second.call.?.call_id);
    var second_tail = try takeQueuedReportContinuations(&state, alloc, second.prompt.author);
    defer worker_runtime.freeSteeringMessages(alloc, second_tail.messages);
    defer second_tail.batch.deinit(prompt_alloc);
    try std.testing.expectEqual(@as(usize, 1), second_tail.batch.slice().len);
    try std.testing.expect(second_tail.batch.slice()[0].prompt.mail == .report);
    try std.testing.expectEqualStrings("call-2", second_tail.batch.slice()[0].call.?.call_id);

    var third = takeQueuedReport(&state) orelse return error.TestExpectedQueuedReport;
    defer third.deinit(prompt_alloc);
    try std.testing.expect(third.prompt.mail == .message);
    try std.testing.expectEqual(@as(usize, 0), state.worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 0), state.report_calls.items.len);
}

/// The permission mode session `session_id` runs in now, as its client last
/// chose it. Its turn reads it at each tool step, and its subagents follow
/// it, so a change during a turn applies at the next tool step
/// (`tests/tla/acp/AcpPermissionModes.tla` ToolStepEnforcesMode). Null when
/// `session_id` is not the active session.
pub fn livePermissionMode(state: *ServerState, session_id: []const u8) ?types.PermissionMode {
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    const active = if (state.active_session) |*value| value else return null;
    if (!std.mem.eql(u8, active.session_id, session_id)) return null;
    return active.permission_mode;
}

/// The mode the subagents of root `root_id` follow at each tool call: the
/// session's live mode (`livePermissionMode`).
fn subagentParentPermissionMode(raw: ?*anyopaque, _: Allocator, root_id: []const u8) ?types.PermissionMode {
    const state: *ServerState = @ptrCast(@alignCast(raw.?));
    return livePermissionMode(state, root_id);
}

fn resolveSubagentAuthority(
    raw: ?*anyopaque,
    alloc: Allocator,
    root_id: []const u8,
) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
    const state: *ServerState = @ptrCast(@alignCast(raw.?));
    const active = if (state.active_session) |*value| value else return error.HostAuthorityUnavailable;
    if (!std.mem.eql(u8, active.session_id, root_id)) {
        return error.HostAuthorityUnavailable;
    }
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    const host = if (state.cfg.allowsAcpMcp()) active.mcp_host else null;
    const integrations = if (host) |h|
        h.catalog.snapshotToolNames(alloc)
    else
        alloc.alloc([]u8, 0);
    const owned_integrations = integrations catch return error.OutOfMemory;
    defer {
        for (owned_integrations) |name| alloc.free(name);
        alloc.free(owned_integrations);
    }
    var mcp_view: ?mcp_access_policy.View = if (host) |h|
        try h.catalog.snapshotAccessView(alloc, root_id, root_id)
    else
        null;
    defer if (mcp_view) |*view| view.deinit(alloc);
    var permission_state = active.session_rt.snapshotPermissionState(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HostAuthorityUnavailable,
    };
    defer permission_state.deinit(alloc);
    return subagent_tool_host.captureHostAuthorityWithMcpView(
        alloc,
        .{
            .tool_set = builtin_tools.advertisement_set,
            .mode = .{
                .active = .{
                    .registry = state.cfg.mode_registry,
                    .id = active.mode,
                },
            },
        },
        owned_integrations,
        active.permission_rules,
        active.session_grants,
        permission_state,
        if (mcp_view) |*view| view else null,
    );
}

/// Joins the child threads before the session they append to can close
/// (`tests/tla/session_manager/Wiring.tla` ParentOutlivesChildren).
pub fn disableSubagentHost(state: *ServerState) void {
    // The host is never created when native tools are off, so nothing is left to free.
    if (!state.cfg.allowsNativeTools()) return;
    if (state.subagent_host) |host| {
        host.deinit();
        state.subagent_host = null;
    }
    if (state.subagent_v2_children) |children| {
        children.deinit();
        state.alloc.destroy(children);
        state.subagent_v2_children = null;
    }
}

/// `fx acp`: the server on stdin and stdout, in a process of its own.
pub fn run(alloc: Allocator, cfg: Config) !void {
    return serve(alloc, cfg, jsonrpc.Reader.init(), jsonrpc.Writer.init(), true);
}

pub fn runWithTransport(
    alloc: Allocator,
    cfg: Config,
    reader_value: jsonrpc.Reader,
    writer_value: jsonrpc.Writer,
) !void {
    return serve(alloc, cfg, reader_value, writer_value, false);
}

fn serve(
    alloc: Allocator,
    cfg: Config,
    reader_value: jsonrpc.Reader,
    writer_value: jsonrpc.Writer,
    owns_process: bool,
) !void {
    if (cfg.log_file) |path| {
        try debug_trace.configure(.{ .file_path = path });
    }

    var state = ServerState{
        .alloc = alloc,
        .cfg = cfg,
        .writer = writer_value,
        .owns_process = owns_process,
        .worker = undefined,
        .web_search_runtime = undefined,
        .terminal_client = terminal_client_runtime.Runtime.init(
            cfg.process_provider,
        ),
        .managed_executions = managed_execution.Runtime.init(alloc),
    };
    state.worker.initInto();
    state.web_search_runtime.initInto(.{
        .provider = cfg.provider_set.gateway.fx_search,
    });
    defer state.deinit();
    // The wasm host keeps its sessions in the JS host's store (D63), and
    // has no session log store.
    state.sessions_v2 = session_sink.openLogStore(alloc, cfg.home_override);

    var reader = reader_value;
    // Frees a buffer a read ahead grew when the input ends before its lines
    // are taken.
    defer reader.deinit();
    state.input_reader = &reader;
    catalog_update.openWake(&state, &reader);
    while (true) {
        reapActivePrompt(&state, false);
        takeEndedStartupRead(&state);
        catalog_update.sendLanded(&state, alloc);
        if (catalog_update.waitForInputOrLoad(&state, &reader)) continue;
        const line_result = reader.readLine(alloc) catch break;
        if (line_result == null) break;
        const line = switch (line_result.?) {
            .overflow => {
                // A frame over the limit is a request fx does not take.
                // ACP keeps -32000 to -32099 for codes of its own.
                state.writer.writeError(alloc, null, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Request frame too large",
                }) catch break;
                continue;
            },
            .line => |value| value,
        };
        defer alloc.free(line);

        const frame = jsonrpc.parseFrame(alloc, line) catch |err| {
            const code = switch (err) {
                error.ParseError => ErrorCode.parse_error,
                else => ErrorCode.invalid_request,
            };
            state.writer.writeError(alloc, null, .{ .code = code, .message = "Parse error" }) catch break;
            continue;
        };
        var msg = switch (frame) {
            .message => |message| message,
            .too_deep => |too_deep| {
                defer jsonrpc.freeTooDeep(alloc, too_deep);
                answerTooDeepFrame(&state, alloc, too_deep, line.len) catch break;
                continue;
            },
        };
        defer jsonrpc.freeMessage(alloc, &msg);

        if (msg.isResponse()) {
            handleClientResponse(&state, alloc, &msg);
            continue;
        }

        if (!shouldRespondToMessage(&msg)) {
            // JSON-RPC notifications have no id to reply to; ignore dispatch errors.
            dispatchNotification(&state, alloc, &msg) catch {};
            continue;
        }

        state.handled_request = &msg;
        dispatch(&state, alloc, &msg) catch |err| {
            answerDispatchFailure(&state, alloc, msg.id, err) catch break;
        };
        state.handled_request = null;
    }
    endOfInput(&state);
}

/// The error reply to a request whose handler failed with `err`.
fn answerDispatchFailure(state: *ServerState, alloc: Allocator, id: ?jsonrpc.RequestId, err: anyerror) !void {
    // A launch read that found no usable sign-in, as when there was none.
    if (signInRequiredError(alloc, err, state.provider)) |answer| return state.writer.writeError(alloc, id, answer);
    const auth_notice = auth_runtime.preparationFailureNotice(err);
    try state.writer.writeError(alloc, id, if (err == error.Cancelled) .{
        .code = ErrorCode.request_cancelled,
        .message = "Request cancelled",
    } else .{
        .code = if (auth_notice != null) ErrorCode.invalid_request else ErrorCode.internal_error,
        .message = auth_notice orelse @errorName(err),
    });
}

/// The reader's last step, once the client's input ends.
fn endOfInput(state: *ServerState) void {
    if (comptime !host_target.is_wasm) {
        if (state.owns_process and promptRuns(state)) closeOnEndOfInput();
    }
    // Close outbound admission before cancelling existing waiters so a prompt
    // entering `beginOutboundRequest` after the sweep cannot block forever
    // (`tests/tla/acp_eof/AcpEof.tla` NoWaitAfterEof).
    closeOutboundOnEof(state);
    handleCancel(state, false);
}

/// A prompt runs that the end of input closes: one the client has not
/// cancelled, which the close leaves open for the next launch, or one the
/// person cancelled, whose cancel mark the close writes, so nothing
/// continues it (`tests/tla/acp_eof/AcpEof.tla` CancelledNeverLeftOpen,
/// `tests/tla/recovery/HeadlessClose.tla` CloseKeepsCancel). A prompt whose
/// cancel flag fx set without the person's cancel, such as a steer that cut
/// its reply, is left to end on its own.
fn promptRuns(state: *ServerState) bool {
    const active = state.active_prompt orelse return false;
    if (active.reapable.load(.seq_cst)) return false;
    const session = if (state.active_session) |*value| value else return true;
    // A turn the client cancelled runs until its own end, which can take as
    // long as its slowest tool. The end of input closes it now instead: the
    // close writes its cancel mark within one bounded wait, so no later
    // start continues it (D108, `tests/tla/recovery/HeadlessClose.tla`
    // CloseKeepsCancel).
    if (session.turn_marks.requested(session.prompt_turn)) return true;
    return !session.cancel_flag.load(.seq_cst);
}

/// The client's input ended while a prompt runs: `fx acp` closes as a closed
/// window does. It saves the request in flight marked clean and ends at
/// once, so the turn stays open and a prompt with `continueRecovery`
/// continues it (`tests/tla/acp_eof/AcpEof.tla` EofLeavesRunningTurnOpen,
/// `tests/tla/recovery/HeadlessClose.tla` CloseResumes). Cancelling, as Esc
/// does, would end the turn for good.
fn closeOnEndOfInput() noreturn {
    // A close signal can come with the end of the input. Only one of the two
    // closes and ends fx: when the signal came first, this waits, and the
    // closer ends fx by it (`tests/tla/recovery/HeadlessClose.tla` OneEnd).
    closer.claimClose();
    const saved = closer.saveAndStop();
    debug_trace.logf("acp", "event=closing cause=end_of_input records_saved={d} turn=left_open", .{saved});
    std.c._exit(0);
}

/// Answers a frame whose value nests past the stringify limit. A request gets
/// an Invalid Request that keeps its id, so the client can match it. A
/// notification gets no answer, since JSON-RPC 2.0 forbids a reply to one, and
/// a trace line records it. A frame with no readable id gets a null id.
fn answerTooDeepFrame(state: *ServerState, alloc: Allocator, too_deep: jsonrpc.TooDeep, frame_len: usize) !void {
    switch (too_deep) {
        .notification => |method| {
            const shown = method[0..@min(method.len, 64)];
            debug_trace.logf("acp", "too-deep notification dropped method={s} bytes={d} reason=nests deeper than {d} levels", .{ shown, frame_len, jsonrpc.max_value_depth });
        },
        .answer => |id| try state.writer.writeError(alloc, id, .{
            .code = ErrorCode.invalid_request,
            .message = "Frame nests too deeply",
        }),
    }
}

fn shouldRespondToMessage(msg: *const jsonrpc.Message) bool {
    return !msg.isResponse() and msg.id != null;
}

pub fn handleClientResponse(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message) void {
    const id = msg.id orelse return;
    const numeric_id: u64 = switch (id) {
        .integer => |value| if (value > 0) @intCast(value) else return,
        else => return,
    };
    const result_copy = if (msg.result_raw) |raw| alloc.dupe(u8, raw) catch return else null;
    const error_copy = if (msg.error_raw) |raw| alloc.dupe(u8, raw) catch {
        if (result_copy) |value| alloc.free(value);
        return;
    } else null;

    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    const pending = state.pending_outbound.getPtr(numeric_id) orelse {
        if (result_copy) |value| alloc.free(value);
        if (error_copy) |value| alloc.free(value);
        return;
    };
    if (pending.response != null) {
        if (result_copy) |value| alloc.free(value);
        if (error_copy) |value| alloc.free(value);
        return;
    }
    pending.response = .{
        .result_json = result_copy,
        .error_json = error_copy,
    };
    state.outbound_cond.broadcast(io_mod.getIo());
}

fn parsePermissionDecision(root: std.json.Value) ?types.ToolPermissionDecision {
    if (root != .object) return null;
    const outcome = root.object.get("outcome") orelse return null;
    if (outcome != .object) return null;
    const kind = outcome.object.get("outcome") orelse return null;
    if (kind != .string) return null;
    if (std.mem.eql(u8, kind.string, "cancelled")) return .deny;
    if (!std.mem.eql(u8, kind.string, "selected")) return null;
    const option = outcome.object.get("optionId") orelse return null;
    if (option != .string) return null;
    if (std.mem.eql(u8, option.string, "allow_once")) return .once;
    if (std.mem.eql(u8, option.string, "allow_always")) return .always;
    if (std.mem.eql(u8, option.string, "reject_once")) return .deny;
    return null;
}

fn outboundRefusedLocked(state: *const ServerState) bool {
    if (state.outbound_closed) return true;
    const session = if (state.active_session) |*active| active else return false;
    // A steering interrupt sets only `cancel_flag`; only a real turn cancel
    // stops outbound requests such as journal barrier flushes.
    return session.turn_cancel.load(.seq_cst);
}

fn closeOutboundOnEof(state: *ServerState) void {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    state.outbound_closed = true;
}

pub fn outboundClosedOrCancelled(state: *ServerState) bool {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    return outboundRefusedLocked(state);
}

pub fn beginOutboundRequest(state: *ServerState, kind: OutboundKind) !?u64 {
    return beginOutboundRequestFrom(state, kind, false);
}

fn beginOutboundRequestFrom(state: *ServerState, kind: OutboundKind, from_bridge: bool) !?u64 {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    if (outboundRefusedLocked(state) or
        state.pending_outbound.count() >= max_pending_outbound or
        state.next_outbound_request_id > @as(u64, @intCast(std.math.maxInt(i64))))
    {
        return null;
    }
    const id = state.next_outbound_request_id;
    state.next_outbound_request_id += 1;
    try state.pending_outbound.put(state.alloc, id, .{ .kind = kind, .from_bridge = from_bridge });
    return id;
}

pub fn awaitOutboundResponse(state: *ServerState, id: u64, kind: OutboundKind) ?OutboundResponse {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    while (true) {
        const pending = state.pending_outbound.getPtr(id) orelse return null;
        if (pending.kind != kind) return null;
        if (pending.response) |response| {
            _ = state.pending_outbound.remove(id);
            return response;
        }
        state.outbound_cond.wait(io_mod.getIo(), &state.outbound_mutex) catch {
            _ = cancelOutboundRequestLocked(state, id);
        };
    }
}

/// Takes the event of an `awaitOutboundResponse` task in `select` after
/// `cancelOutboundRequest` made it return, and frees any response. Call when
/// that event is the only one outstanding; `select` then has nothing left to
/// cancel. `select` must hold a `response: ?OutboundResponse` event.
pub fn takeCancelledResponse(state: *ServerState, select: anytype) void {
    const item = select.queue.getOneUncancelable(select.io) catch |err| switch (err) {
        // Only Select.cancel and cancelDiscard close the queue, and they leave
        // nothing outstanding.
        error.Closed => return,
    };
    switch (item) {
        .response => |maybe_response| if (maybe_response) |owned| {
            var response = owned;
            response.deinit(state.alloc);
        },
        else => {},
    }
    std.debug.assert(select.cancel() == null);
}

/// Forgets a request that was never written to the client.
pub fn discardOutboundRequest(state: *ServerState, id: u64) void {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    if (state.pending_outbound.fetchRemove(id)) |entry| {
        if (entry.value.response) |response| {
            var owned = response;
            owned.deinit(state.alloc);
        }
    }
}

pub fn cancelOutboundRequest(state: *ServerState, id: u64) void {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    const changed = cancelOutboundRequestLocked(state, id);
    state.outbound_mutex.unlock(io_mod.getIo());
    if (changed) publishRequestCancellation(state, id);
}

fn cancelOutboundRequestLocked(state: *ServerState, id: u64) bool {
    const pending = state.pending_outbound.getPtr(id) orelse return false;
    if (pending.response != null) return false;
    pending.response = .{ .cancelled = true };
    state.outbound_cond.broadcast(io_mod.getIo());
    return true;
}

fn cancelPendingOutbound(state: *ServerState, notify_client: bool) void {
    var cancelled_ids: [max_pending_outbound]u64 = undefined;
    var cancelled_count: usize = 0;
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    var pending = state.pending_outbound.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.response != null) continue;
        entry.value_ptr.response = .{ .cancelled = true };
        cancelled_ids[cancelled_count] = entry.key_ptr.*;
        cancelled_count += 1;
    }
    state.outbound_cond.broadcast(io_mod.getIo());
    state.outbound_mutex.unlock(io_mod.getIo());

    if (!notify_client) return;
    for (cancelled_ids[0..cancelled_count]) |id| publishRequestCancellation(state, id);
}

fn publishRequestCancellation(state: *ServerState, id: u64) void {
    var params: std.Io.Writer.Allocating = .init(state.alloc);
    defer mem_utils.deinit_writer_allocating(&params);
    params.writer.print("{{\"requestId\":{d}}}", .{id}) catch |err| {
        debug_trace.logf("acp", "request cancellation serialization failed id={d} err={t}", .{ id, err });
        return;
    };
    state.writer.writeNotification(
        state.alloc,
        "$/cancel_request",
        params.writer.buffered(),
    ) catch |err| {
        debug_trace.logf("acp", "request cancellation publication failed id={d} err={t}", .{ id, err });
    };
}

pub fn reserveLegacyUrl(
    state: *ServerState,
    origin: tool_mcp_runtime.InputOrigin,
    source_id: []const u8,
    acp_id: []const u8,
    session_id: []const u8,
    tool_call_id: []const u8,
) !bool {
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer state.legacy_url_mutex.unlock(io_mod.getIo());
    const now_ms = serverAwakeMillis();
    var pending_index: usize = 0;
    while (pending_index < state.pending_legacy_urls.items.len) {
        const pending = &state.pending_legacy_urls.items[pending_index];
        const stale_generation = std.mem.eql(u8, pending.server_name, origin.server_name) and
            (pending.binding.runtime_generation != origin.runtime_generation or
                pending.binding.connection_generation != origin.connection_generation or
                pending.binding.client_generation != origin.client_generation or
                pending.binding.auth_generation != origin.auth_generation);
        if (pending.binding.deadline_ms >= now_ms and !stale_generation) {
            pending_index += 1;
            continue;
        }
        var expired = state.pending_legacy_urls.swapRemove(pending_index);
        expired.deinit(state.alloc);
    }
    if (state.pending_legacy_urls.items.len >= max_pending_outbound) return false;
    for (state.pending_legacy_urls.items) |pending| {
        if (std.mem.eql(u8, pending.server_name, origin.server_name) and
            std.mem.eql(u8, pending.source_id, source_id)) return false;
    }

    const server_name = try state.alloc.dupe(u8, origin.server_name);
    errdefer state.alloc.free(server_name);
    const owned_source_id = try state.alloc.dupe(u8, source_id);
    errdefer state.alloc.free(owned_source_id);
    const owned_acp_id = try state.alloc.dupe(u8, acp_id);
    errdefer state.alloc.free(owned_acp_id);
    const owned_session_id = try state.alloc.dupe(u8, session_id);
    errdefer state.alloc.free(owned_session_id);
    const owned_tool_call_id = try state.alloc.dupe(u8, tool_call_id);
    errdefer state.alloc.free(owned_tool_call_id);
    try state.pending_legacy_urls.append(state.alloc, .{
        .server_name = server_name,
        .source_id = owned_source_id,
        .acp_id = owned_acp_id,
        .session_id = owned_session_id,
        .tool_call_id = owned_tool_call_id,
        .binding = .{
            .server_name = server_name,
            .scope = .{ .acp_session = .{
                .session_id = owned_session_id,
                .tool_call_id = owned_tool_call_id,
            } },
            .runtime_generation = origin.runtime_generation,
            .connection_generation = origin.connection_generation,
            .client_generation = origin.client_generation,
            .catalog_generation = origin.catalog_generation,
            .request_generation = origin.request_generation,
            .auth_generation = origin.auth_generation,
            .deadline_ms = std.math.add(i64, now_ms, legacy_url_completion_timeout_ms) catch
                std.math.maxInt(i64),
        },
    });
    return true;
}

pub fn removeLegacyUrl(
    state: *ServerState,
    acp_id: []const u8,
) void {
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer state.legacy_url_mutex.unlock(io_mod.getIo());
    for (state.pending_legacy_urls.items, 0..) |pending, index| {
        if (!std.mem.eql(u8, pending.acp_id, acp_id)) continue;
        var removed = state.pending_legacy_urls.swapRemove(index);
        removed.deinit(state.alloc);
        return;
    }
}

fn acceptLegacyUrl(
    state: *ServerState,
    origin: tool_mcp_runtime.InputOrigin,
    acp_id: []const u8,
) tool_mcp_runtime.LegacyUrlAcceptTransition {
    var owned_acp_id: ?[]u8 = null;
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    const result = result: for (state.pending_legacy_urls.items, 0..) |*pending, index| {
        if (!std.mem.eql(u8, pending.acp_id, acp_id)) continue;
        if (pending.binding.runtime_generation != origin.runtime_generation or
            pending.binding.connection_generation != origin.connection_generation or
            pending.binding.client_generation != origin.client_generation or
            pending.binding.catalog_generation != origin.catalog_generation or
            pending.binding.request_generation != origin.request_generation or
            pending.binding.auth_generation != origin.auth_generation)
        {
            break :result tool_mcp_runtime.LegacyUrlAcceptTransition.missing;
        }
        pending.accepted = true;
        if (!pending.completed) {
            break :result tool_mcp_runtime.LegacyUrlAcceptTransition.awaiting_completion;
        }
        var removed = state.pending_legacy_urls.swapRemove(index);
        owned_acp_id = removed.acp_id;
        removed.acp_id = &.{};
        removed.deinit(state.alloc);
        break :result tool_mcp_runtime.LegacyUrlAcceptTransition{ .completed = owned_acp_id.? };
    } else tool_mcp_runtime.LegacyUrlAcceptTransition.missing;
    state.legacy_url_mutex.unlock(io_mod.getIo());
    return result;
}

fn clearPendingLegacyUrls(state: *ServerState) void {
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer state.legacy_url_mutex.unlock(io_mod.getIo());
    for (state.pending_legacy_urls.items) |*pending| pending.deinit(state.alloc);
    state.pending_legacy_urls.clearRetainingCapacity();
}

pub fn legacyUrlCompletionSink(state: *ServerState) tool_mcp_runtime.LegacyUrlCompletionSink {
    return .{
        .context = @ptrCast(state),
        .accept = acceptLegacyUrlFromSink,
        .consume = consumeLegacyUrlCompletion,
        .publish = publishLegacyUrlCompletionFromSink,
    };
}

fn acceptLegacyUrlFromSink(
    raw_context: *anyopaque,
    origin: tool_mcp_runtime.InputOrigin,
    acp_id: []const u8,
) tool_mcp_runtime.LegacyUrlAcceptTransition {
    const state: *ServerState = @ptrCast(@alignCast(raw_context));
    return acceptLegacyUrl(state, origin, acp_id);
}

fn consumeLegacyUrlCompletion(
    raw_context: *anyopaque,
    completion: tool_mcp_runtime.LegacyUrlCompletion,
) tool_mcp_runtime.LegacyUrlConsumeTransition {
    const state: *ServerState = @ptrCast(@alignCast(raw_context));
    var acp_id: ?[]u8 = null;
    var matched = false;
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    for (state.pending_legacy_urls.items, 0..) |*pending, index| {
        if (!std.mem.eql(u8, pending.server_name, completion.server_name) or
            !std.mem.eql(u8, pending.source_id, completion.elicitation_id)) continue;
        if (pending.binding.runtime_generation != completion.runtime_generation or
            pending.binding.connection_generation != completion.connection_generation or
            pending.binding.client_generation != completion.client_generation or
            pending.binding.auth_generation != completion.auth_generation) break;
        const transition = elicitation.decideTransition(
            .pending,
            pending.binding,
            .{
                .server_name = completion.server_name,
                .scope = pending.binding.scope,
                .runtime_generation = completion.runtime_generation,
                .connection_generation = completion.connection_generation,
                .client_generation = completion.client_generation,
                .catalog_generation = pending.binding.catalog_generation,
                .request_generation = pending.binding.request_generation,
                .auth_generation = completion.auth_generation,
            },
            serverAwakeMillis(),
            true,
        );
        matched = true;
        switch (transition) {
            .consume => {
                if (pending.accepted) {
                    var removed = state.pending_legacy_urls.swapRemove(index);
                    acp_id = removed.acp_id;
                    removed.acp_id = &.{};
                    removed.deinit(state.alloc);
                } else {
                    pending.completed = true;
                }
            },
            .reject => {
                var removed = state.pending_legacy_urls.swapRemove(index);
                removed.deinit(state.alloc);
            },
        }
        break;
    }
    state.legacy_url_mutex.unlock(io_mod.getIo());

    return if (matched)
        .{ .consumed = acp_id }
    else
        .missing;
}

fn publishLegacyUrlCompletionFromSink(raw_context: *anyopaque, id: []u8) void {
    const state: *ServerState = @ptrCast(@alignCast(raw_context));
    publishLegacyUrlCompletion(state, id);
}

fn publishLegacyUrlCompletion(state: *ServerState, id: []u8) void {
    defer state.alloc.free(id);
    var params: std.Io.Writer.Allocating = .init(state.alloc);
    defer mem_utils.deinit_writer_allocating(&params);
    params.writer.writeAll("{\"elicitationId\":") catch return;
    text_utils.writeJsonCompact(id, &params.writer) catch return;
    params.writer.writeByte('}') catch return;
    // Best-effort completion notification on a void callback.
    state.writer.writeNotification(
        state.alloc,
        "elicitation/complete",
        params.writer.buffered(),
    ) catch {};
}

fn serverAwakeMillis() i64 {
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const milliseconds = @divFloor(now.raw.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, milliseconds) orelse if (milliseconds < 0)
        std.math.minInt(i64)
    else
        std.math.maxInt(i64);
}

/// Permission compatibility wrapper over the shared outbound registry.
pub fn beginPermissionRequest(state: *ServerState) ?u64 {
    return beginOutboundRequest(state, .permission) catch null;
}

pub fn awaitPermissionDecision(state: *ServerState, id: u64) types.ToolPermissionDecision {
    var response = awaitOutboundResponse(state, id, .permission) orelse return .deny;
    defer response.deinit(state.alloc);
    if (response.cancelled or response.error_json != null) return .deny;
    const raw = response.result_json orelse return .deny;
    const parsed = std.json.parseFromSlice(std.json.Value, state.alloc, raw, .{}) catch return .deny;
    defer mem_utils.deinitParsed(parsed);
    return parsePermissionDecision(parsed.value) orelse .deny;
}

pub fn cancelPermissionRequest(state: *ServerState, id: u64) void {
    cancelOutboundRequest(state, id);
}

/// `beginPermissionRequest` for a command's `fx mcp call`, which the turn's
/// end takes back with `cancelBridgePermissionRequests`.
pub fn beginBridgePermissionRequest(state: *ServerState) ?u64 {
    return beginOutboundRequestFrom(state, .permission, true) catch null;
}

/// Takes back every `fx mcp call` permission request still open: each
/// waiting check hears no answer, and the client is told to close each one.
pub fn cancelBridgePermissionRequests(state: *ServerState) void {
    var cancelled_ids: [max_pending_outbound]u64 = undefined;
    var cancelled_count: usize = 0;
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    var pending = state.pending_outbound.iterator();
    while (pending.next()) |entry| {
        if (!entry.value_ptr.from_bridge or entry.value_ptr.response != null) continue;
        entry.value_ptr.response = .{ .cancelled = true };
        cancelled_ids[cancelled_count] = entry.key_ptr.*;
        cancelled_count += 1;
    }
    state.outbound_cond.broadcast(io_mod.getIo());
    state.outbound_mutex.unlock(io_mod.getIo());
    for (cancelled_ids[0..cancelled_count]) |id| publishRequestCancellation(state, id);
}

/// The open session ends, and with it the agent its commands' `fx mcp call`
/// acts for. Those commands can outlive it, so the bridge lets their
/// requests go, and this returns once none uses the session.
fn endMcpCallAgent(state: *ServerState) void {
    if (comptime !mcp_call_bridge.supported) return;
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    const id = state.mcp_call_lease.endAgent();
    state.subagent_authority_mutex.unlock(io_mod.getIo());
    if (id != 0) mcp_call_bridge.agentEnded(id);
}

fn dispatchNotification(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    reapActivePrompt(state, false);
    if (!state.initialized) return;
    switch (AcpMethod.parse(msg.method)) {
        .request_cancel => handleRequestCancellation(state, alloc, msg.params_raw),
        .session_cancel => {
            // A notification gets no answer, taken or not.
            if (notificationTargetsActiveSession(state, alloc, msg.params_raw)) {
                _ = handleUserCancel(state);
            }
        },
        .mcp_message => {
            // Request-scoped MCP notifications, such as progress, are not
            // delivered to the running operation yet.
            debug_trace.logf("acp", "dropped mcp/message notification bytes={d}", .{if (msg.params_raw) |raw| raw.len else 0});
        },
        else => {},
    }
}

fn dispatch(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    reapActivePrompt(state, false);
    const method = AcpMethod.parse(msg.method);
    takeTokenPassAnswer(state);

    if (method == .initialize) {
        return handleInitialize(state, alloc, msg);
    }

    if (!state.initialized) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Not initialized. Call initialize first.",
        });
    }

    if (method == .session_cancel) {
        if (!try requireActiveSessionTarget(state, alloc, msg)) return;
        if (handleUserCancel(state)) return state.writer.writeResponse(alloc, msg.id, "null");
        // fx never answers success for a cancel it did not take, and the
        // client hears why at once, before the closer ends fx.
        return state.writer.writeError(alloc, msg.id, cancel_not_taken_closing);
    }

    if (method.isLibfx() and !state.cfg.minimalKernel()) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.method_not_found,
            .message = "Method not found",
        });
    }

    if (method == .session_prompt and state.active_prompt != null) {
        return handleSteeringPrompt(state, alloc, msg);
    }

    if (method.waitsForActivePrompt() and state.active_prompt != null and
        !(method == .session_set_config_option and isModeConfigChange(alloc, msg.params_raw)))
    {
        return writePromptInProgress(state, alloc, msg.id);
    }

    if (comptime builtin.is_test or build_options.libfx_kernel) {
        switch (method) {
            .libfx_checkpoint => return handleKernelCheckpoint(state, alloc, msg),
            .libfx_restore => return handleKernelRestore(state, alloc, msg),
            .libfx_new => return sessions.handleNewLibfxSession(state, alloc, msg),
            .libfx_steer => return handleKernelSteer(state, alloc, msg),
            .libfx_withdraw => return handleKernelWithdraw(state, alloc, msg),
            .libfx_handoff => return handleKernelHandoff(state, alloc, msg),
            .libfx_yield => return handleKernelYield(state, alloc, msg),
            .libfx_follow_up => return handleKernelFollowUp(state, alloc, msg),
            .libfx_snapshot => return handleKernelSnapshot(state, alloc, msg),
            .libfx_journal_open => return handleKernelJournalOpen(state, alloc, msg),
            .libfx_journal_images => return handleKernelJournalImages(state, alloc, msg),
            else => {},
        }
    }

    if (comptime host_target.is_wasm) {
        return switch (method) {
            .authenticate => handleAuthenticate(state, alloc, msg),
            .session_new => sessions.handleNewWasmSession(state, alloc, msg),
            .session_load => sessions.handleLoadWasmSession(state, alloc, msg),
            .session_list => sessions.handleListWasmSessions(state, alloc, msg),
            .session_remove => sessions.handleRemoveWasmSession(state, alloc, msg),
            .session_prompt => startPrompt(state, alloc, msg),
            .session_set_config_option => handleSetConfigOption(state, alloc, msg),
            .session_set_mode => handleSetMode(state, alloc, msg),
            else => state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.method_not_found,
                .message = "Method not available in the web core yet",
            }),
        };
    }

    return switch (method) {
        .authenticate => handleAuthenticate(state, alloc, msg),
        .session_new => sessions.handleNewSession(state, alloc, msg),
        .session_load => sessions.handleLoadSession(state, alloc, msg),
        .session_resume => sessions.handleResumeSession(state, alloc, msg),
        .session_close => handleCloseSession(state, alloc, msg),
        .session_list => sessions.handleListSessions(state, alloc, msg),
        .session_prompt => startPrompt(state, alloc, msg),
        .session_set_config_option => handleSetConfigOption(state, alloc, msg),
        .session_set_mode => handleSetMode(state, alloc, msg),
        .fx_session_history => history_pages.handleHistory(state, alloc, msg),
        .fx_session_usage => handleSessionUsage(state, alloc, msg),
        .initialize,
        .request_cancel,
        .session_cancel,
        .session_remove,
        .mcp_message,
        .libfx_checkpoint,
        .libfx_restore,
        .libfx_new,
        .libfx_steer,
        .libfx_withdraw,
        .libfx_handoff,
        .libfx_yield,
        .libfx_follow_up,
        .libfx_snapshot,
        .libfx_journal_open,
        .libfx_journal_images,
        .unknown,
        => state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.method_not_found,
            .message = "Method not found",
        }),
    };
}

fn handleSessionUsage(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const report = state.cfg.google_usage orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.method_not_found,
        .message = "Method not found",
    });
    if (!try requireActiveSessionTarget(state, alloc, msg)) return;
    const account = account: {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        const active = &state.active_session.?;
        if (state.cfg.auth_mode != .local or active.provider != .google or active.credential_source != .google_subscription) break :account null;
        break :account if (active.account_id) |id| try alloc.dupe(u8, id) else null;
    } orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "Usage requires an active Google AI Ultra plan session.",
    });
    defer alloc.free(account);
    var watch = inputWatch(state);
    watch.start();
    defer watch.stop();
    const result = report(alloc, account, &watch.cancelled) catch |err| {
        try stopWatchAfterWait(&watch);
        if (err == error.Cancelled or err == error.OutOfMemory) return err;
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Google plan usage is unavailable. Check the session's Google sign-in.",
        });
    };
    defer alloc.free(result);
    try stopWatchAfterWait(&watch);
    try state.writer.writeResponse(alloc, msg.id, result);
}

fn handleRequestCancellation(
    state: *ServerState,
    alloc: Allocator,
    params: ?[]const u8,
) void {
    const raw = params orelse return;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return;
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return;
    const value = parsed.value.object.get("requestId") orelse return;
    const requested = jsonrpc.RequestId.fromJson(value) orelse return;
    if (state.active_prompt) |active| {
        if (active.msg.id) |active_id| {
            if (active_id.eql(requested)) {
                // `$/cancel_request` is a notification: no answer either way.
                _ = handleUserCancel(state);
                return;
            }
        }
    }
    const session = if (state.active_session) |*active| active else return;
    if (state.cfg.minimalKernel()) return;
    const withdrawn = withdrawn: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const queued = session.steering.findQueuedRequest(requested) orelse {
            debug_trace.logf("acp", "event=cancel_steering_not_queued", .{});
            break :withdrawn false;
        };
        if (queued.v2_input_id) |input_id| {
            session.sink.inputWithdrawn(.{ .numbered = input_id }) catch |err| {
                debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={t}", .{ input_id, err });
                break :withdrawn false;
            };
        }
        if (!session.steering.withdrawRequest(state.alloc, requested)) {
            debug_trace.logf("acp", "event=cancel_steering_not_queued", .{});
            break :withdrawn false;
        }
        break :withdrawn true;
    };
    if (!withdrawn) return;
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&response);
    acp_types.writeSteeringPromptResponse(&response.writer, .cancelled, .dropped, .of(state.cfg.minimalKernel())) catch |err| {
        debug_trace.logf("acp", "event=cancel_steering_response_encode_failed err={t}", .{err});
        return;
    };
    state.writer.writeResponse(alloc, requested, response.written()) catch |err| {
        debug_trace.logf("acp", "event=cancel_steering_response_failed err={t}", .{err});
    };
}

fn libfxSessionId(alloc: Allocator, msg: *const jsonrpc.Message) !std.json.Parsed(std.json.Value) {
    const raw = msg.params_raw orelse return error.InvalidLibfxParams;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return error.InvalidLibfxParams;
    if (parsed.value != .object) {
        mem_utils.deinitParsed(parsed);
        return error.InvalidLibfxParams;
    }
    return parsed;
}

fn activeLibfxSession(
    state: *ServerState,
    params: std.json.Value,
) ?*ActiveSessionState {
    const session_id = params.object.get("sessionId") orelse return null;
    if (session_id != .string) return null;
    const active = if (state.active_session) |*session| session else return null;
    if (!std.mem.eql(u8, active.session_id, session_id.string)) return null;
    return active;
}

/// Queues libfx steering. A journaled input is recorded as accepted under
/// the session write mutex, which every progress that places an input also
/// takes, so its acceptance always reaches the host first.
fn queueLibfxSteering(
    state: *ServerState,
    active: *ActiveSessionState,
    text: []const u8,
    input_id: ?[]const u8,
) !void {
    const id = input_id orelse return active.steering.enqueue(state.alloc, text);
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    try active.steering.enqueueInput(state.alloc, text, id);
    if (!active.sink.keeps(.inputs)) return;
    _ = active.sink.inputAccepted(text, id, .steer) catch |err| {
        _ = active.steering.withdraw(state.alloc, id);
        return err;
    };
}

/// Takes back a libfx steer the running turn has not handed to the model:
/// `withdrawn`, recorded in the journal, or `already_placed`.
fn handleKernelWithdraw(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx withdraw params",
    });
    defer mem_utils.deinitParsed(parsed);
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const id = parsed.value.object.get("id") orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing input id",
        });
    if (id != .string or !libfx_steering.validInputId(id.string)) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid input id",
    });
    const withdrawn = withdrawn: {
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        if (!active.steering.hasInput(id.string)) break :withdrawn false;
        try active.sink.inputWithdrawn(.{ .named = id.string });
        break :withdrawn active.steering.withdraw(state.alloc, id.string);
    };
    try state.writer.writeResponse(alloc, msg.id, if (withdrawn) "{\"result\":\"withdrawn\"}" else "{\"result\":\"already_placed\"}");
}

/// A libfx steer that cannot join the running turn, such as one with images,
/// ends that turn at its next safe point so the host can run it next.
fn handleKernelHandoff(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx handoff params",
    });
    defer mem_utils.deinitParsed(parsed);
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    if (active.steering.requestHandoff(&active.cancel_flag)) {
        debug_trace.logf("acp", "libfx handoff interrupts the streaming reply", .{});
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

/// A host asks the running libfx turn to stop at its next safe point, the save
/// before a model request after the turn's first, so a later process continues
/// it (`tests/tla/sdk/DurableHandOff.tla` Yield). Only a journal can keep the
/// turn, so a session without one cannot yield.
fn handleKernelYield(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx yield params",
    });
    defer mem_utils.deinitParsed(parsed);
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const journaled = journaled: {
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        break :journaled active.sink.keeps(.checkpoints);
    };
    if (!journaled) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "libfx/yield needs a journal to keep the turn in",
    });
    active.yield_requested.store(true, .seq_cst);
    debug_trace.logf("acp", "libfx yield requested", .{});
    try state.writer.writeResponse(alloc, msg.id, "null");
}

pub fn takeSteering(
    state: *ServerState,
    result_alloc: Allocator,
    close_if_empty: bool,
) Allocator.Error!libfx_steering.Drained {
    const active = if (state.active_session) |*session| session else return .{ .texts = &.{}, .request_ids = &.{} };
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    return active.steering.takeAll(state.alloc, result_alloc, close_if_empty);
}

/// Whether `params` of a `session/set_config_option` name the `mode` option.
/// Such a change is answered while a turn runs, as `session/set_mode` is, and
/// the turn takes the new mode at its next tool step.
fn isModeConfigChange(alloc: Allocator, params: ?[]const u8) bool {
    const raw = params orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return false;
    const config_id = parsed.value.object.get("configId") orelse return false;
    return config_id == .string and std.mem.eql(u8, config_id.string, "mode");
}

/// The places in `source` that copy the active session: a capture of the
/// optional by value, or an `orelse` on it.
/// The prompt's thread, the reader, and subagent threads each write some of
/// its fields, so code borrows it (`|*session|`) and reads the fields it needs.
fn activeSessionCopies(source: []const u8) usize {
    var count: usize = 0;
    var at: usize = 0;
    while (std.mem.findPos(u8, source, at, by_value_capture)) |found| {
        const after = found + by_value_capture.len;
        if (after < source.len and source[after] != '*') count += 1;
        at = after;
    }
    at = 0;
    while (std.mem.findPos(u8, source, at, by_value_orelse)) |found| {
        count += 1;
        at = found + by_value_orelse.len;
    }
    return count;
}

// Split, so this file's own text does not match.
const by_value_capture = "active_" ++ "session) |";
const by_value_orelse = "active_" ++ "session orelse";

test "ACP code borrows the active session and never copies it" {
    const files = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "catalog_update.zig", .source = @embedFile("catalog_update.zig") },
        .{ .name = "history_pages.zig", .source = @embedFile("history_pages.zig") },
        .{ .name = "prompt.zig", .source = @embedFile("prompt.zig") },
        .{ .name = "server.zig", .source = @embedFile("server.zig") },
        .{ .name = "sessions.zig", .source = @embedFile("sessions.zig") },
        .{ .name = "workspace_binding.zig", .source = @embedFile("workspace_binding.zig") },
    };
    for (files) |file| {
        std.testing.expectEqual(@as(usize, 0), activeSessionCopies(file.source)) catch |err| {
            std.debug.print("{s} copies the active session\n", .{file.name});
            return err;
        };
    }
    try std.testing.expectEqual(@as(usize, 2), activeSessionCopies("if (s." ++ by_value_capture ++ "a| {} const b = s." ++ by_value_orelse ++ " c;"));
    try std.testing.expectEqual(@as(usize, 0), activeSessionCopies("if (s." ++ by_value_capture ++ "*a| {} const b = &s.active_session.?;"));
}

test "isModeConfigChange finds only the mode option" {
    const alloc = std.testing.allocator;
    try std.testing.expect(isModeConfigChange(alloc, "{\"sessionId\":\"s\",\"configId\":\"mode\",\"value\":\"ask\"}"));
    try std.testing.expect(!isModeConfigChange(alloc, "{\"configId\":\"model\",\"value\":\"mode\"}"));
    try std.testing.expect(!isModeConfigChange(alloc, "{\"configId\":7}"));
    try std.testing.expect(!isModeConfigChange(alloc, "[\"mode\"]"));
    try std.testing.expect(!isModeConfigChange(alloc, "{"));
    try std.testing.expect(!isModeConfigChange(alloc, null));
}

fn writePromptInProgress(state: *ServerState, alloc: Allocator, id: ?jsonrpc.RequestId) !void {
    return state.writer.writeError(alloc, id, .{
        .code = ErrorCode.invalid_request,
        .message = "Prompt already in progress",
    });
}

fn writeSteeringEnqueueError(
    state: *ServerState,
    alloc: Allocator,
    id: ?jsonrpc.RequestId,
    err: libfx_steering.EnqueueError,
) !void {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SteeringNotActive => unreachable,
        error.EmptySteeringMessage => state.writer.writeError(alloc, id, .{
            .code = ErrorCode.invalid_params,
            .message = "Steering prompt text cannot be empty",
        }),
        error.SteeringMessageTooLarge => state.writer.writeError(alloc, id, .{
            .code = ErrorCode.invalid_params,
            .message = "Steering prompt text exceeds the 64 KiB limit",
        }),
        error.SteeringQueueFull => state.writer.writeError(alloc, id, .{
            .code = ErrorCode.invalid_request,
            .message = "Steering queue is full",
        }),
    };
}

/// Joins a `session/prompt` that sets `_meta.fx.steer` to the running turn at
/// its next safe boundary. The response is deferred until that turn ends. A
/// prompt without the opt-in keeps the in-progress rejection. Steering closes
/// only after the turn has fully returned, so joining the finishing worker
/// here never waits on work that needs this reader.
fn handleSteeringPrompt(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message) !void {
    // libfx kernel hosts steer through `libfx/steer`.
    if (state.cfg.minimalKernel()) return writePromptInProgress(state, alloc, msg.id);
    if (state.active_prompt) |active| if (!active.accepts_steering) {
        return writePromptInProgress(state, alloc, msg.id);
    };
    const params = msg.params_raw orelse return writePromptInProgress(state, alloc, msg.id);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return writePromptInProgress(state, alloc, msg.id);
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object or !(acp_types.fxMetaBool(parsed.value.object, "steer") orelse false)) {
        return writePromptInProgress(state, alloc, msg.id);
    }
    if (!try requireParsedActiveSessionTarget(state, alloc, msg.id, parsed.value)) return;
    const text = steeringPromptText(alloc, parsed.value.object) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedSteeringContent => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Steering prompts accept text content blocks only",
        }),
    };
    defer alloc.free(text);
    const session = if (state.active_session) |*active| active else unreachable;
    session.steering.validateEnqueue(text.len) catch |err| switch (err) {
        error.SteeringNotActive => {
            // The running turn already stopped taking input. Let it answer,
            // then run this prompt as the next turn instead of rejecting it.
            debug_trace.logf("acp", "steering prompt arrived after the turn closed input; starting next turn", .{});
            reapActivePrompt(state, true);
            return startPrompt(state, alloc, msg);
        },
        else => return writeSteeringEnqueueError(state, alloc, msg.id, err),
    };
    if (std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "/compact")) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Compaction cannot steer a running turn",
        });
    }
    // A session that keeps a title runs `/rename` as fx's own command
    // (`prompt_handler.promptCommand`), never as text for the model.
    const steered_command = prompt_handler.commandOfText(std.mem.trim(u8, text, " \t\r\n"));
    if (steered_command != null and steered_command.?.renames() and session.sink.keeps(.title)) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Rename cannot steer a running turn",
        });
    }

    const enqueue_result: struct { err: ?libfx_steering.EnqueueError, accepted_id: ?u64 } = blk: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const accepted_id: ?u64 = accept_blk: {
            // The session log numbers the steer; a journal keeps only the
            // inputs its host names (`libfx/steer`).
            if (session.sink.keeps(.inputs)) {
                break :accept_blk session.sink.inputAccepted(text, null, .steer) catch |err| err_blk: {
                    debug_trace.logf("session", "event=input_accepted_write_failed surface=acp kind=steer bytes={d} err={t}", .{ text.len, err });
                    break :err_blk null;
                };
            }
            break :accept_blk null;
        };
        session.steering.enqueueRequestWithV2Id(state.alloc, text, msg.id, accepted_id) catch |err| {
            if (err != error.SteeringNotActive) {
                if (accepted_id) |id| {
                    session.sink.inputWithdrawn(.{ .numbered = id }) catch |w_err| {
                        debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={t}", .{ id, w_err });
                    };
                }
            }
            break :blk .{ .err = err, .accepted_id = accepted_id };
        };
        break :blk .{ .err = null, .accepted_id = accepted_id };
    };
    if (enqueue_result.err) |err| switch (err) {
        error.SteeringNotActive => {
            debug_trace.logf("acp", "steering prompt arrived after the turn closed input; starting next turn", .{});
            reapActivePrompt(state, true);
            return startPromptWithInputId(
                state,
                alloc,
                msg,
                enqueue_result.accepted_id,
            );
        },
        else => return writeSteeringEnqueueError(state, alloc, msg.id, err),
    };
    debug_trace.logf("acp", "queued steering prompt bytes={d}", .{text.len});
}

/// Joins the text blocks of a steering prompt. Caller owns the result.
fn steeringPromptText(
    alloc: Allocator,
    params: std.json.ObjectMap,
) (Allocator.Error || error{UnsupportedSteeringContent})![]u8 {
    const prompt = params.get("prompt") orelse return error.UnsupportedSteeringContent;
    if (prompt != .array) return error.UnsupportedSteeringContent;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    for (prompt.array.items) |block| {
        if (block != .object) return error.UnsupportedSteeringContent;
        const kind = block.object.get("type") orelse return error.UnsupportedSteeringContent;
        const value = block.object.get("text") orelse return error.UnsupportedSteeringContent;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text") or value != .string) {
            return error.UnsupportedSteeringContent;
        }
        if (text.items.len > 0) try text.append(alloc, '\n');
        try text.appendSlice(alloc, value.string);
    }
    return text.toOwnedSlice(alloc);
}

/// The host's `checkpointMeta` in libfx `params`, borrowed from them: what a
/// checkpoint records about the agent that saves it. Params without one
/// record none; null when it is malformed.
fn checkpointMetaParam(params: std.json.Value) ?agent_checkpoint.Meta {
    const value = params.object.get("checkpointMeta") orelse return .{};
    return agent_checkpoint.metaFromJson(value) catch null;
}

const invalid_checkpoint_meta: jsonrpc.RpcError = .{
    .code = ErrorCode.invalid_params,
    .message = "Invalid libfx checkpoint meta",
};

fn handleKernelCheckpoint(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx checkpoint params",
    });
    defer mem_utils.deinitParsed(parsed);
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const unavailable: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_request,
        .message = "libfx checkpoint is unavailable",
    };
    const meta = checkpointMetaParam(parsed.value) orelse return state.writer.writeError(alloc, msg.id, invalid_checkpoint_meta);
    const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, unavailable);
    const bytes = active.session_rt.agent.checkpoint(alloc, meta) catch
        return state.writer.writeError(alloc, msg.id, unavailable);
    defer alloc.free(bytes);
    // The checkpoint leaves as raw bytes beside the response frame.
    const attachment = store.put(bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AttachmentStoreFull => return state.writer.writeError(alloc, msg.id, unavailable),
    };
    var response: [64]u8 = undefined;
    const written = try std.mem.print(&response, "{{\"checkpointAttachment\":{d}}}", .{attachment});
    try state.writer.writeResponse(alloc, msg.id, written);
}

fn handleKernelRestore(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx restore params",
    });
    defer mem_utils.deinitParsed(parsed);
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const reference = parsed.value.object.get("checkpointAttachment") orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing libfx checkpoint",
        });
    const invalid: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx checkpoint",
    };
    const attachment = host_attachments.idFromJson(reference) orelse
        return state.writer.writeError(alloc, msg.id, invalid);
    const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
    const bytes = store.take(alloc, attachment, agent_checkpoint.max_checkpoint_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AttachmentUnavailable => return state.writer.writeError(alloc, msg.id, invalid),
        error.AttachmentTooLarge => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "libfx checkpoint is too large",
        }),
    };
    defer alloc.free(bytes);
    // A journaled session's history changes only through its journal.
    if (active.sink.keeps(.checkpoints)) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "A journaled libfx session cannot restore a checkpoint",
    });
    const saved = active.session_rt.agent.restoreCheckpoint(alloc, bytes) catch |err|
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            // The host reports a newer checkpoint as it reports a newer journal.
            .message = if (err == error.UnsupportedCheckpointVersion)
                "libfx checkpoint was written by a newer fx"
            else
                "Invalid or non-fresh libfx checkpoint",
        });
    defer saved.free(alloc);
    if (saved.isEmpty()) return state.writer.writeResponse(alloc, msg.id, "null");
    // What the checkpoint recorded about the agent that saved it, for the
    // host to compare with its own.
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&response);
    try response.writer.writeAll("{\"checkpointMeta\":");
    try saved.writeJson(&response.writer);
    try response.writer.writeByte('}');
    try state.writer.writeResponse(alloc, msg.id, response.written());
}

/// Opens a new libfx session's journal from the events its host stored,
/// passed as one JSON array attachment. No attachment is an empty journal.
fn handleKernelJournalOpen(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx journal params",
    });
    defer mem_utils.deinitParsed(parsed);
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    // A session opens one journal, and only when no other store keeps it.
    if (active.sink.hasStore()) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "A libfx journal opens only on a session that no store keeps yet",
    });
    const invalid: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx journal",
    };
    const too_large: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "libfx journal is too large",
    };
    var events: ?[]u8 = null;
    defer if (events) |bytes| alloc.free(bytes);
    if (parsed.value.object.get("journalAttachment")) |reference| {
        const attachment = host_attachments.idFromJson(reference) orelse
            return state.writer.writeError(alloc, msg.id, invalid);
        const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
        events = store.take(alloc, attachment, session_sink.max_journal_load_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return state.writer.writeError(alloc, msg.id, invalid),
            error.AttachmentTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        };
    }

    var snapshot: ?[]u8 = null;
    defer if (snapshot) |bytes| alloc.free(bytes);
    if (parsed.value.object.get("snapshotAttachment")) |reference| {
        const attachment = host_attachments.idFromJson(reference) orelse
            return state.writer.writeError(alloc, msg.id, invalid);
        const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
        snapshot = store.take(alloc, attachment, journal_events.max_snapshot_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return state.writer.writeError(alloc, msg.id, invalid),
            error.AttachmentTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        };
    }

    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    if (active.sink.hasStore()) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "libfx journal is already open",
    });
    // A host that stores every input before handing it in, as libfx's
    // session executor does, needs no wait before a request carries one.
    const inputs_durable = if (parsed.value.object.get("inputsDurable")) |value| switch (value) {
        .bool => |durable| durable,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid libfx journal params",
        }),
    } else false;
    // A host with an image store stores each prompt image before it sends
    // it, so the journal names stored images instead of holding their bytes.
    const image_store = if (parsed.value.object.get("imageStore")) |value| switch (value) {
        .bool => |enabled| enabled,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid libfx journal params",
        }),
    } else false;
    const window = imageWindowParam(parsed.value.object.get("imageWindow")) orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx journal params",
    });
    active.staging_needed.deinit(state.alloc);
    active.staging_needed = .empty;
    var images: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &active.staged_images };
    defer images.deinit();
    const opened = active.sink.openJournal(
        alloc,
        state.alloc,
        active.session_id,
        prompt_handler.journalWire(state),
        &active.session_rt,
        events orelse "[]",
        snapshot,
        inputs_durable,
        &images,
        image_store,
        window,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The host stages them from its store, then opens again.
        error.ImagesMissing => {
            var missing_bytes: usize = 0;
            for (images.missing.values()) |size| missing_bytes +|= size;
            if (active.staged_images.images.count() +| images.missing.count() > max_open_staged_images or
                active.staged_images.bytes +| missing_bytes > max_staged_image_bytes)
            {
                return state.writer.writeError(alloc, msg.id, too_large);
            }
            for (images.missing.keys()) |name| try active.staging_needed.put(state.alloc, name, {});
            return writeImagesNeeded(state, alloc, msg.id, images.missing.keys());
        },
        error.AgentNotFresh => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "A libfx journal opens only on a new session",
        }),
        error.UnsupportedJournalVersion => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "libfx journal was written by a newer fx",
        }),
        error.OutOfOrderJournalEvent => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "libfx journal events are out of order",
        }),
        error.JournalTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        error.JournalTooManyTurns => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = std.fmt.comptimePrint("libfx journal holds more than {d} turns", .{journal_events.max_history_turns}),
        }),
        error.InvalidJournal => return state.writer.writeError(alloc, msg.id, invalid),
        error.SessionHasStore => return err,
    };
    defer opened.checkpoint_meta.free(alloc);
    defer types.freeRuntimeContext(alloc, opened.open_input_ids);
    try active.steering.seedInputIds(state.alloc, opened.open_input_ids);
    // The history holds its own copies of every staged image it named.
    active.staged_images.clear(state.alloc);
    // The host runs the follow-ups the journal held, after any resume.
    const follow_ups = active.sink.takeHeldFollowUps();
    defer journal_events.freePendingInputs(state.alloc, follow_ups);
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&response);
    try response.writer.print("{{\"turns\":{d},\"resumable\":{s}", .{
        opened.turns,
        if (opened.resumable) "true" else "false",
    });
    // The open turn stopped at the host's time, not in a crash.
    if (opened.yielded) try response.writer.writeAll(",\"yielded\":true");
    // The host cancelled the open turn: its resume ends it as cancelled.
    if (opened.cancelled) try response.writer.writeAll(",\"cancelled\":true");
    if (!opened.checkpoint_meta.isEmpty()) {
        try response.writer.writeAll(",\"checkpointMeta\":");
        try opened.checkpoint_meta.writeJson(&response.writer);
    }
    // The host's ids for the open turn and the last one, so a retried prompt
    // can continue or skip its turn instead of running it twice.
    if (opened.open_turn_id.slice()) |id| {
        try response.writer.writeAll(",\"openTurnId\":");
        try writeJsonStr(id, &response.writer);
    }
    if (opened.last_turn_id.slice()) |id| {
        try response.writer.writeAll(",\"lastTurnId\":");
        try writeJsonStr(id, &response.writer);
    }
    // The calls the open turn left running, which the host may have the
    // resume run again instead of leaving them to the model. A cancelled
    // turn's resume runs none.
    const running: []const types.ToolCall = if (opened.cancelled) &.{} else active.sink.leftRunningCalls();
    if (running.len > 0) {
        try response.writer.writeAll(",\"runningCalls\":[");
        for (running, 0..) |call, index| {
            if (index > 0) try response.writer.writeByte(',');
            try response.writer.writeAll("{\"id\":");
            try writeJsonStr(call.id, &response.writer);
            try response.writer.writeAll(",\"name\":");
            try writeJsonStr(call.name, &response.writer);
            try response.writer.writeAll(",\"arguments\":");
            try writeJsonStr(call.arguments_json, &response.writer);
            try response.writer.writeByte('}');
        }
        try response.writer.writeByte(']');
    }
    if (opened.open_input_ids.len > 0) {
        try response.writer.writeAll(",\"openInputIds\":[");
        for (opened.open_input_ids, 0..) |id, index| {
            if (index > 0) try response.writer.writeByte(',');
            try writeJsonStr(id, &response.writer);
        }
        try response.writer.writeByte(']');
    }
    try response.writer.writeAll(",\"followUps\":[");
    for (follow_ups, 0..) |follow_up, index| {
        if (index > 0) try response.writer.writeByte(',');
        try response.writer.writeAll("{\"id\":");
        try writeJsonStr(follow_up.id, &response.writer);
        try response.writer.writeAll(",\"text\":");
        try writeJsonStr(follow_up.text, &response.writer);
        try response.writer.writeByte('}');
    }
    try response.writer.writeAll("]}");
    try state.writer.writeResponse(alloc, msg.id, response.written());
}

/// Answers an open whose saved history names images the host has not
/// staged: every such name, so one round of staging serves the next open.
fn writeImagesNeeded(state: *ServerState, alloc: Allocator, id: ?jsonrpc.RequestId, names: []const session_codec.ImageName) !void {
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&response);
    try response.writer.writeAll("{\"imagesNeeded\":[");
    for (names, 0..) |name, index| {
        if (index > 0) try response.writer.writeByte(',');
        try response.writer.print("\"{s}\"", .{&name});
    }
    try response.writer.writeAll("]}");
    try state.writer.writeResponse(alloc, id, response.written());
}

/// The most images, and image bytes, a host may stage for one open: those of
/// the largest image window, the newest images a session keeps, and those of
/// the open turn, which the window leaves out and which holds one prompt's
/// images at most.
/// An open that needs more, because its open turn's tools returned images
/// beyond one prompt's, may stage the exact names it reported missing
/// (`ActiveSessionState.staging_needed`) up to `max_open_staged_images` and
/// within `max_staged_image_bytes`.
const max_staged_images = (session_codec.ImageWindow{}).max_images + image_attachments.max_libfx_prompt_images;
const max_open_staged_images = max_staged_images * 2;
const max_staged_image_bytes = session_codec.max_staged_image_bytes;

/// The image window an open asks for, `{images, bytes}`, each at most the
/// default: a host may keep fewer images, never more than an open stages.
/// Null when the value is not one.
fn imageWindowParam(value: ?std.json.Value) ?session_codec.ImageWindow {
    const defaults: session_codec.ImageWindow = .{};
    const object = switch (value orelse return defaults) {
        .object => |object| object,
        else => return null,
    };
    var window = defaults;
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const limit = switch (entry.value_ptr.*) {
            .integer => |integer| std.math.cast(usize, integer) orelse return null,
            else => return null,
        };
        if (limit == 0) return null;
        if (std.mem.eql(u8, entry.key_ptr.*, "images")) {
            window.max_images = @min(limit, defaults.max_images);
        } else if (std.mem.eql(u8, entry.key_ptr.*, "bytes")) {
            window.max_bytes = @min(limit, defaults.max_bytes);
        } else return null;
    }
    return window;
}

/// Stages images from the host's store for the journal the session opens
/// next. `images` is `[{name, attachment}]`; each attachment holds the bytes
/// whose SHA-256 is the name.
fn handleKernelJournalImages(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const invalid: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx journal images",
    };
    const too_large: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "libfx journal images are too large",
    };
    const parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, invalid);
    defer mem_utils.deinitParsed(parsed);
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
    const list = parsed.value.object.get("images") orelse return state.writer.writeError(alloc, msg.id, invalid);
    if (list != .array or list.array.items.len == 0) return state.writer.writeError(alloc, msg.id, invalid);

    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    if (active.sink.hasStore()) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "libfx journal is already open",
    });
    for (list.array.items) |item| {
        if (item != .object) return state.writer.writeError(alloc, msg.id, invalid);
        const name_value = item.object.get("name") orelse return state.writer.writeError(alloc, msg.id, invalid);
        if (name_value != .string) return state.writer.writeError(alloc, msg.id, invalid);
        const name = session_codec.imageName(name_value.string) orelse return state.writer.writeError(alloc, msg.id, invalid);
        const reference = item.object.get("attachment") orelse return state.writer.writeError(alloc, msg.id, invalid);
        const attachment = host_attachments.idFromJson(reference) orelse return state.writer.writeError(alloc, msg.id, invalid);
        const staged_count = active.staged_images.images.count();
        if (staged_count >= max_staged_images and (staged_count >= max_open_staged_images or !active.staging_needed.contains(name))) {
            return state.writer.writeError(alloc, msg.id, too_large);
        }
        const bytes = store.take(state.alloc, attachment, image_attachments.max_image_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return state.writer.writeError(alloc, msg.id, invalid),
            error.AttachmentTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        };
        if (bytes.len > max_staged_image_bytes -| active.staged_images.bytes) {
            state.alloc.free(bytes);
            return state.writer.writeError(alloc, msg.id, too_large);
        }
        active.staged_images.add(state.alloc, name, bytes) catch |err| {
            state.alloc.free(bytes);
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.ImageNameMismatch => state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_params,
                    .message = "libfx image does not match its name",
                }),
            };
        };
    }
    const written = try alloc.print("{{\"staged\":{d}}}", .{active.staged_images.images.count()});
    defer alloc.free(written);
    try state.writer.writeResponse(alloc, msg.id, written);
}

/// A snapshot of the session for its journal to store, when it is quiet (no
/// turn open and no follow-up waiting) or at a turn that yielded with nothing
/// waiting for it, which the snapshot then carries. `null` otherwise; the
/// host asks again after a later turn. The snapshot covers every event
/// through `atSeq`.
fn handleKernelSnapshot(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx snapshot params",
    });
    defer mem_utils.deinitParsed(parsed);
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "libfx snapshot is unavailable",
    });
    const meta = checkpointMetaParam(parsed.value) orelse return state.writer.writeError(alloc, msg.id, invalid_checkpoint_meta);
    const none = "{\"snapshotAttachment\":null}";
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    // A session past a snapshot's bounds gets none until compaction brings it
    // back within them; the host learns why. Images the host stored are
    // named, not held.
    const taken = switch (try active.sink.snapshot(alloc, &active.session_rt, meta)) {
        .none => return state.writer.writeResponse(alloc, msg.id, none),
        .skipped => |reason| return writeSnapshotSkipped(state, alloc, msg.id, reason),
        .taken => |value| value,
    };
    defer alloc.free(taken.bytes);
    // A snapshot travels back as one host attachment.
    const attachment = store.put(taken.bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AttachmentStoreFull => return state.writer.writeResponse(alloc, msg.id, none),
    };
    if (taken.yielded) active.sink.snapshotSent();
    const written = try alloc.print("{{\"snapshotAttachment\":{d},\"atSeq\":{d}}}", .{ attachment, taken.at_seq });
    defer alloc.free(written);
    try state.writer.writeResponse(alloc, msg.id, written);
}

fn writeSnapshotSkipped(state: *ServerState, alloc: Allocator, id: ?jsonrpc.RequestId, reason: session_sink.SnapshotSkip) !void {
    debug_trace.logf("session", "event=libfx_snapshot_skipped reason={s}", .{@tagName(reason)});
    const body = try alloc.print("{{\"snapshotAttachment\":null,\"skipped\":\"{s}\"}}", .{@tagName(reason)});
    defer alloc.free(body);
    try state.writer.writeResponse(alloc, id, body);
}

/// Records a follow-up the host queued behind the running turn, so a journal
/// keeps it across a crash. The host runs it; its turn places it.
fn handleKernelFollowUp(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx follow-up params",
    });
    defer mem_utils.deinitParsed(parsed);
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const id = parsed.value.object.get("id");
    const text = parsed.value.object.get("text");
    const valid_id = if (id) |value| value == .string and libfx_steering.validInputId(value.string) else false;
    const valid_text = if (text) |value| value == .string and value.string.len > 0 and value.string.len <= libfx_steering.max_message_bytes else false;
    if (!valid_id or !valid_text) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "A follow-up needs a valid id and 1 byte to 64 KiB of text",
    });
    {
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        if (active.sink.keeps(.inputs)) _ = try active.sink.inputAccepted(text.?.string, id.?.string, .follow_up);
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

fn handleKernelSteer(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx steer params",
    });
    defer mem_utils.deinitParsed(parsed);
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const text = parsed.value.object.get("text") orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing steering text",
        });
    if (text != .string) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid steering text",
    });
    const input_id: ?[]const u8 = if (parsed.value.object.get("id")) |value| switch (value) {
        .string => |id| id,
        .null => null,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid input id",
        }),
    } else null;
    queueLibfxSteering(state, active, text.string, input_id) catch |err| {
        return state.writer.writeError(alloc, msg.id, .{
            .code = switch (err) {
                error.SteeringQueueFull, error.SteeringNotActive => ErrorCode.invalid_request,
                error.EmptySteeringMessage, error.SteeringMessageTooLarge, error.InvalidInputId => ErrorCode.invalid_params,
                else => ErrorCode.internal_error,
            },
            .message = switch (err) {
                error.EmptySteeringMessage => "Steering text cannot be empty",
                error.SteeringMessageTooLarge => "Steering text exceeds the 64 KiB libfx limit",
                error.SteeringQueueFull => "Steering queue is full",
                error.SteeringNotActive => "No prompt is running",
                error.InvalidInputId => "Invalid or repeated input id",
                error.OutOfMemory => "Failed to queue steering text",
                else => "Failed to record steering in the journal",
            },
        });
    };
    // While the model streams a reply, the steer cuts it short, as in the fx
    // CLI. The turn shows the steer when a boundary places it.
    if (active.steering.claimInterrupt(&active.cancel_flag)) {
        debug_trace.logf("acp", "libfx steer interrupts the streaming reply bytes={d}", .{text.string.len});
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

/// Records that the input a prompt carried never ran, for a prompt that ends
/// before its turn starts.
fn withdrawUnstartedInput(state: *ServerState, input_id: ?u64) void {
    const active_session = if (state.active_session) |*session| session else return;
    withdrawUnusedV2Input(active_session, input_id);
}

/// Records that `session`'s input `maybe_id` never ran.
pub fn withdrawUnusedV2Input(session: *ActiveSessionState, maybe_id: ?u64) void {
    const id = maybe_id orelse return;
    if (!session.sink.keeps(.inputs)) return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.inputWithdrawn(.{ .numbered = id }) catch |err| {
        debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={t}", .{ id, err });
    };
}

/// What a prompt's turn takes before it starts, on the reader's thread: the
/// launch credential, which the setup replies did not wait for, and the
/// catalog. Once the turn runs, the reader leaves both alone.
fn prepareTurn(state: *ServerState, alloc: Allocator) !void {
    try settleStartupCredential(state);
    try catalog_update.beforePrompt(state, alloc);
}

/// What a prompt takes before it starts. A turn and `/compact` take
/// `prepareTurn`. `/rename <title>` asks no model, so it waits for neither the
/// launch credential nor the catalog. A bare `/rename` takes only the launch
/// credential, for its title request; a read that gives no sign-in keeps the
/// title, and `prompt_handler.titleFromRecentMessages` says why.
/// Returns why the launch credential gave a bare `/rename` no sign-in, which
/// the prompt reports without reading the sign-in again. A bare `/rename`
/// with nothing to name, or no title model, reads none at all.
fn preparePrompt(state: *ServerState, alloc: Allocator, command: ?prompt_handler.PromptCommand, session: *const ActiveSessionState) !?anyerror {
    switch (command orelse {
        try prepareTurn(state, alloc);
        return null;
    }) {
        .compact => try prepareTurn(state, alloc),
        .rename => {},
        .rename_from_messages => {
            if (!prompt_handler.renameAsksModel(state, session)) return null;
            settleStartupCredential(state) catch |err| switch (err) {
                error.Cancelled, error.OutOfMemory => return err,
                else => {
                    debug_trace.logf("acp", "event=rename_without_sign_in err={t}", .{err});
                    const failure: ?anyerror = err;
                    return failure;
                },
            };
        },
    }
    return null;
}

fn startPrompt(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message) !void {
    return startPromptWithInputId(state, alloc, msg, null);
}

fn startPromptWithInputId(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
    v2_input_id: ?u64,
) !void {
    var unused_v2_input_id = v2_input_id;
    errdefer withdrawUnstartedInput(state, unused_v2_input_id);
    if (!try requireActiveSessionTarget(state, alloc, msg)) return;
    try awaitSkills(state);
    const session = if (state.active_session) |*active| active else unreachable;
    // fx's own commands run no turn a steer could join.
    const command = try prompt_handler.promptCommand(state, session, alloc, msg.params_raw);
    const launch_sign_in_failure = preparePrompt(state, alloc, command, session) catch |err| switch (err) {
        // EOF, a `session/cancel` of the session or a `$/cancel_request` of
        // the prompt ended the wait (`input_watch`). The turn never starts,
        // so no model request goes out after the cancel, and EOF finds no
        // turn running. The prompt ends cancelled, as a cancelled turn does.
        error.Cancelled => {
            debug_trace.logf("acp", "event=prompt_cancelled_before_turn reason=catalog_wait_ended", .{});
            withdrawUnstartedInput(state, unused_v2_input_id);
            // A failed write below must not withdraw it a second time.
            unused_v2_input_id = null;
            var response: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinit_writer_allocating(&response);
            try acp_types.writePromptResponseWithUsage(&response.writer, .cancelled, .{}, .of(state.cfg.minimalKernel()));
            return state.writer.writeResponse(alloc, msg.id, response.writer.buffered());
        },
        else => return err,
    };
    const accepts_steering = command == null;
    const active = try alloc.create(ActivePrompt);
    errdefer alloc.destroy(active);
    active.* = .{
        .state = state,
        .alloc = alloc,
        .msg = try cloneMessage(alloc, msg),
        .mode = session.mode,
        .permission_mode = session.permission_mode,
        .accepts_steering = accepts_steering,
        .command = command,
        .launch_sign_in_failure = launch_sign_in_failure,
        .v2_input_id = unused_v2_input_id,
    };
    errdefer jsonrpc.freeMessage(alloc, &active.msg);

    session.turn_cancel.store(false, .seq_cst);
    session.prompt_turn +|= 1;
    session.sink.turnBegins(session.prompt_turn);
    session.cancel_flag.store(false, .seq_cst);
    if (session.yield_requested.swap(false, .seq_cst)) {
        debug_trace.logf("session", "event=libfx_yield_request_cleared session={s} reason=new_prompt", .{session.session_id});
    }
    if (accepts_steering) {
        const has_left = session.sink.leftTurn() != null;
        const parsed = if (has_left) try std.json.parseFromSlice(std.json.Value, alloc, msg.params_raw.?, .{}) else null;
        defer if (parsed) |p| mem_utils.deinitParsed(p);
        const resuming = if (parsed) |p| p.value == .object and (acp_types.fxMetaBool(p.value.object, "continueRecovery") orelse false) else false;
        session.steering.openWith(state.alloc, has_left, !has_left or resuming);
    }
    if (comptime host_target.is_wasm) {
        unused_v2_input_id = null;
        promptWorkerMain(active);
        jsonrpc.freeMessage(active.alloc, &active.msg);
        active.alloc.destroy(active);
    } else {
        active.thread = std.Thread.spawn(.{}, promptWorkerMain, .{active}) catch |err| {
            if (accepts_steering) session.steering.close(state.alloc, "spawn_failed");
            return err;
        };
        unused_v2_input_id = null;
        state.active_prompt = active;
    }
}

fn parsedSessionTargetDecision(state: *const ServerState, root: std.json.Value) SessionTargetDecision {
    // Only the id: a request answered while a turn runs must not copy the
    // session, whose fields the turn's thread writes.
    const active_id = if (state.active_session) |*session| session.session_id else null;
    const supplied = if (root == .object) root.object.get("sessionId") else null;
    return decideSessionTarget(active_id, supplied);
}

fn writeSessionTargetError(
    state: *ServerState,
    alloc: Allocator,
    id: ?jsonrpc.RequestId,
    decision: SessionTargetDecision,
) !void {
    const message: []const u8 = switch (decision) {
        .exact => return,
        .inactive => "No active session",
        .missing => "Missing sessionId",
        .mismatch => "Session is not active",
    };
    try state.writer.writeError(alloc, id, .{
        .code = ErrorCode.invalid_params,
        .message = message,
    });
}

fn requireParsedActiveSessionTarget(
    state: *ServerState,
    alloc: Allocator,
    id: ?jsonrpc.RequestId,
    root: std.json.Value,
) !bool {
    const decision = parsedSessionTargetDecision(state, root);
    if (decision == .exact) return true;
    try writeSessionTargetError(state, alloc, id, decision);
    return false;
}

fn requireActiveSessionTarget(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !bool {
    const params = msg.params_raw orelse {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing params",
        });
        return false;
    };
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
        return false;
    };
    defer mem_utils.deinitParsed(parsed);
    return requireParsedActiveSessionTarget(state, alloc, msg.id, parsed.value);
}

fn notificationTargetsActiveSession(
    state: *const ServerState,
    alloc: Allocator,
    params: ?[]const u8,
) bool {
    const raw = params orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer mem_utils.deinitParsed(parsed);
    const decision = parsedSessionTargetDecision(state, parsed.value);
    if (decision != .exact) {
        debug_trace.logf("acp", "ignored session notification target reason={s}", .{@tagName(decision)});
        return false;
    }
    return true;
}

fn promptWorkerMain(active: *ActivePrompt) void {
    // A prompt that sends no model request waits for no Token Pass answer.
    if (active.state.active_session) |*session| {
        if (prompt_handler.promptAsksModel(active.state, session, active.command, active.launch_sign_in_failure)) {
            awaitTokenPassForPrompt(active.state, &session.cancel_flag);
        }
    }
    const outcome: prompt_handler.TerminalOutcome = prompt_handler.handlePromptWithInputId(
        active.state,
        active.alloc,
        &active.msg,
        active.mode,
        active.permission_mode,
        &active.usage,
        active.v2_input_id,
        if (active.command) |command| .{ .command = command } else .turn,
        active.launch_sign_in_failure,
    ) catch |err| .{
        .rpc_error = .{
            .code = ErrorCode.internal_error,
            // A storage fault is named (D29); the wasm host keeps the error name.
            .message = if (active.state.sessions_v2 != null)
                sessions.v2StorageFaultMessage("Session could not be saved", err) orelse @errorName(err)
            else
                @errorName(err),
        },
    };
    const finished_steering: ?libfx_steering.Finished = if (active.state.active_session) |*session| blk: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        if (session.sink.keeps(.inputs)) {
            var chunk_buf: [32]u64 = undefined;
            var cursor: usize = 0;
            while (true) {
                const ids = session.steering.collectV2InputIdsChunk(&cursor, &chunk_buf);
                if (ids.len == 0) break;
                session.sink.inputsWithdrawn(ids) catch |err| {
                    debug_trace.logf("session", "event=input_withdrawn_batch_failed surface=acp count={d} err={t}", .{ ids.len, err });
                };
            }
        }
        if (session.sink.keeps(.input_placement)) {
            if (outcome == .stop_reason and outcome.stop_reason == .yielded) {
                var items: [libfx_steering.max_messages]journal_events.PendingInput = undefined;
                var count: usize = 0;
                while (session.steering.takeUnplacedInput()) |pair| : (count += 1) items[count] = .{ .id = pair[0], .text = pair[1] };
                session.sink.keepYieldedInputs(items[0..count]) catch |err| debug_trace.logf("session", "event=yielded_inputs_drop_failed surface=acp err={t}", .{err});
                for (items[0..count]) |item| {
                    active.state.alloc.free(item.id);
                    active.state.alloc.free(item.text);
                }
            } else prompt_handler.handBackUnplacedSteersLocked(active.alloc, active.state.alloc, session) catch |err| debug_trace.logf("session", "event=input_withdrawn_failed surface=acp err={t}", .{err});
        }
        break :blk session.steering.finishTurn(active.state.alloc, active.alloc, "turn_finished") catch |err| {
            debug_trace.logf("acp", "failed to collect steering prompts at turn end err={t}", .{err});
            break :blk null;
        };
    } else null;
    defer if (finished_steering) |finished| finished.deinit(active.alloc);
    active.reapable.store(true, .seq_cst);
    // The turn is already reapable; a write error means the client transport is gone.
    publishPromptOutcome(active, outcome) catch {};
    if (finished_steering) |finished| publishSteeringOutcomes(active, outcome, finished) catch {};
    catalog_update.wakeReader(active.state);
    prompt_test_controls.pauseAfterTerminalWrite();
}

/// At a cancel boundary of a libfx turn: whether steering, not the user,
/// cancelled it, and why. A steer's cancel is spent so the turn goes on.
pub fn takeSteeringInterrupt(state: *ServerState) ?libfx_steering.Runtime.Interrupt {
    const active = if (state.active_session) |*session| session else return null;
    return active.steering.takeInterrupt(&active.cancel_flag);
}

/// Spends a steer's interrupt the running libfx turn no longer needs, so its
/// cancel flag reports only a user cancel.
pub fn releaseSteeringInterrupt(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    active.steering.releaseInterrupt(&active.cancel_flag);
}

/// Records that the running libfx turn's step works on an announced tool call.
pub fn noteSteeringToolsPhase(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    active.steering.noteToolsPhase();
}

/// Whether the running libfx turn ends at this boundary for a handoff.
pub fn steeringHandoffPending(state: *ServerState) bool {
    const active = if (state.active_session) |*session| session else return false;
    return active.steering.handoffPending();
}

/// Records what the running libfx turn's current step does, which decides
/// whether a queued steer interrupts it.
pub fn noteSteeringPhase(state: *ServerState, step: u64, phase: libfx_steering.Phase) void {
    const active = if (state.active_session) |*session| session else return;
    if (active.steering.notePhase(step, phase, &active.cancel_flag)) {
        debug_trace.logf("acp", "queued libfx steer interrupts the streaming reply step={d}", .{step});
    }
}

/// Records that the running libfx turn's step `step` no longer works on the
/// tool calls its model streamed, which decides whether a queued steer
/// interrupts it.
pub fn noteSteeringToolsPhaseEnded(state: *ServerState, step: u64) void {
    const active = if (state.active_session) |*session| session else return;
    if (active.steering.noteToolsPhaseEnded(step, &active.cancel_flag)) {
        debug_trace.logf("acp", "queued libfx steer interrupts the step once its tools phase ends step={d}", .{step});
    }
}

/// Whether the `queued` steers a web host holds should interrupt the running
/// libfx turn's streaming reply now; if so the turn's cancel flag is set.
pub fn claimHostSteeringInterrupt(state: *ServerState, queued: usize) bool {
    const active = if (state.active_session) |*session| session else return false;
    return active.steering.claimHostInterrupt(queued, &active.cancel_flag);
}

/// A handoff a web host holds for the running libfx turn: the turn ends at its
/// next safe point, as with `libfx/handoff`.
pub fn noteHostSteeringHandoff(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    _ = active.steering.requestHandoff(&active.cancel_flag);
}

/// A boundary of a libfx turn whose web host keeps the steering queue.
pub fn noteSteeringBoundary(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    active.steering.noteBoundary();
}

/// Records a libfx turn's tool call `call_id` starting or ending.
pub fn noteSteeringTool(state: *ServerState, call_id: []const u8, started: bool) void {
    const active = if (state.active_session) |*session| session else return;
    if (started) {
        active.steering.noteToolStarted(state.alloc, call_id);
    } else {
        active.steering.noteToolEnded(state.alloc, call_id);
    }
}

fn publishPromptOutcome(active: *ActivePrompt, outcome: prompt_handler.TerminalOutcome) !void {
    switch (outcome) {
        .stop_reason => |stop_reason| {
            var response: std.Io.Writer.Allocating = .init(active.alloc);
            defer mem_utils.deinit_writer_allocating(&response);
            try acp_types.writePromptResponseWithUsage(
                &response.writer,
                stop_reason,
                active.usage,
                .of(active.state.cfg.minimalKernel()),
            );
            try active.state.writer.writeResponse(active.alloc, active.msg.id, response.writer.buffered());
        },
        .rpc_error => |rpc_error| {
            try active.state.writer.writeError(active.alloc, active.msg.id, rpc_error);
        },
    }
}

/// Answers steering prompts once the turn that received them has answered.
/// Delivered steering shares the turn's outcome. Undelivered steering is
/// reported as cancelled when the turn was cancelled, otherwise as an error
/// so the client can send it again.
fn publishSteeringOutcomes(
    active: *ActivePrompt,
    outcome: prompt_handler.TerminalOutcome,
    finished: libfx_steering.Finished,
) !void {
    const cancelled = outcome == .stop_reason and outcome.stop_reason == .cancelled;
    for (finished.absorbed) |id| try writeSteeringOutcome(active, id, outcome, .absorbed);
    for (finished.dropped) |id| {
        if (cancelled) {
            try writeSteeringOutcome(active, id, outcome, .dropped);
        } else {
            try active.state.writer.writeError(active.alloc, id, .{
                .code = ErrorCode.invalid_request,
                .message = "Steering prompt was not delivered because the turn ended first; send it as a new prompt",
            });
        }
    }
}

fn writeSteeringOutcome(
    active: *ActivePrompt,
    id: jsonrpc.RequestId,
    outcome: prompt_handler.TerminalOutcome,
    delivery: acp_types.SteeringDelivery,
) !void {
    switch (outcome) {
        .stop_reason => |stop_reason| {
            var response: std.Io.Writer.Allocating = .init(active.alloc);
            defer mem_utils.deinit_writer_allocating(&response);
            try acp_types.writeSteeringPromptResponse(
                &response.writer,
                stop_reason,
                delivery,
                .of(active.state.cfg.minimalKernel()),
            );
            try active.state.writer.writeResponse(active.alloc, id, response.written());
        },
        .rpc_error => |rpc_error| try active.state.writer.writeError(active.alloc, id, rpc_error),
    }
}

fn reapActivePrompt(state: *ServerState, wait: bool) void {
    if (!host_target.is_wasm) {
        const active = state.active_prompt orelse return;
        if (!wait and !active.reapable.load(.seq_cst)) return;
        prompt_test_controls.noteReapBeforeJoin();
        active.thread.join();
        jsonrpc.freeMessage(active.alloc, &active.msg);
        active.alloc.destroy(active);
        state.active_prompt = null;
    }
}

fn cloneMessage(alloc: Allocator, msg: *const jsonrpc.Message) !jsonrpc.Message {
    var copy = jsonrpc.Message{
        .method = try alloc.dupe(u8, msg.method),
    };
    errdefer jsonrpc.freeMessage(alloc, &copy);
    if (msg.params_raw) |params| copy.params_raw = try alloc.dupe(u8, params);
    if (msg.id) |id| {
        copy.id = switch (id) {
            .integer => |value| .{ .integer = value },
            .string => |value| .{ .string = try alloc.dupe(u8, value) },
            .null => .null,
        };
    }
    return copy;
}

const InitializeRequest = struct {
    /// False when the client presents fx inside an application rather than a
    /// terminal, set through `_meta.fx.terminal`.
    terminal_ui: bool = true,
    /// The client runs terminal auth methods (`clientCapabilities.auth.terminal`,
    /// or `_meta.terminal-auth` in clients that predate that field).
    client_terminal_auth: bool = false,
    /// The client shows ACP v1 Session Notices (`session.notices`).
    client_notices: bool = false,
    client_config_option_updates: bool = false,
    client_elicitation: elicitation.Capabilities = .{},
    host_tools: host_tool_runtime.Runtime = .{},
    host_instructions: []u8 = &.{},

    fn deinit(self: *InitializeRequest, alloc: Allocator) void {
        self.host_tools.deinit();
        if (self.host_instructions.len > 0) alloc.free(self.host_instructions);
        self.* = .{};
    }
};

fn parseInitializeRequest(
    alloc: Allocator,
    params: ?[]const u8,
    allow_libfx: bool,
) !InitializeRequest {
    const raw = params orelse return error.InvalidInitializeParams;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidInitializeParams,
    };
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return error.InvalidInitializeParams;

    const version = parsed.value.object.get("protocolVersion") orelse
        return error.InvalidInitializeParams;
    if (version != .integer) return error.InvalidInitializeParams;
    if (version.integer < 0 or version.integer > std.math.maxInt(u16))
        return error.InvalidInitializeParams;

    var request = InitializeRequest{
        .terminal_ui = acp_types.fxMetaBool(parsed.value.object, "terminal") orelse true,
    };
    const capabilities = parsed.value.object.get("clientCapabilities") orelse
        return request;
    if (capabilities != .object) return request;
    if (capabilities.object.get("session")) |session| {
        // ACP v1 advertises notices with an object, `{}`. Omitted, null,
        // and any value v1 doesn't define, such as `false`, all mean no.
        if (session == .object) if (session.object.get("notices")) |notices| {
            request.client_notices = notices == .object;
        };
    }
    if (capabilities.object.get("auth")) |auth| {
        if (auth == .object) if (auth.object.get("terminal")) |value| {
            request.client_terminal_auth = value == .bool and value.bool;
        };
    }
    // Clients that predate `auth.terminal` mark the same support here.
    if (capabilities.object.get("_meta")) |meta| {
        if (meta == .object) if (meta.object.get("terminal-auth")) |value| {
            if (value == .bool and value.bool) request.client_terminal_auth = true;
        };
    }
    request.client_config_option_updates = acp_types.fxMetaBool(capabilities.object, "configOptionUpdates") orelse false;
    request.client_elicitation = elicitation.parseAcpCapabilities(capabilities);
    if (allow_libfx) {
        if (capabilities.object.get("libfx")) |libfx| {
            if (libfx != .object) return error.InvalidInitializeParams;
            request.host_tools = try host_tool_runtime.Runtime.initWithProviderRegistry(
                alloc,
                libfx.object.get("tools"),
                libfx_provider_tool_registry,
            );
            errdefer request.host_tools.deinit();
            if (libfx.object.get("instructions")) |instructions| {
                if (instructions != .string or instructions.string.len > 64 * 1024) {
                    return error.InvalidInitializeParams;
                }
                request.host_instructions = try alloc.dupe(u8, instructions.string);
            }
        }
    }
    return request;
}

test "ACP initialize owns libfx tools and instructions" {
    const alloc = std.testing.allocator;
    var request = try parseInitializeRequest(
        alloc,
        \\{"protocolVersion":1,"clientCapabilities":{"libfx":{"tools":[{"name":"lookup","description":"Lookup","inputSchema":{"type":"object"}}],"instructions":"Be concise."}}}
    ,
        true,
    );
    defer request.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), request.host_tools.tools.len);
    try std.testing.expectEqualStrings("lookup", request.host_tools.tools[0].name);
    try std.testing.expectEqualStrings("Be concise.", request.host_instructions);
}

test "ACP initialize accepts registered provider-executed libfx tools" {
    const alloc = std.testing.allocator;
    var request = try parseInitializeRequest(
        alloc,
        \\{"protocolVersion":1,"clientCapabilities":{"libfx":{"tools":[{"name":"web_search","providerExecuted":true}]}}}
    ,
        true,
    );
    defer request.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), request.host_tools.tools.len);
    try std.testing.expectEqual(@as(usize, 0), request.host_tools.dynamic_tools.len);
    try std.testing.expect(request.host_tools.tools[0].provider_executed);
    try std.testing.expect(request.host_tools.tools[0].write_provider_advertisement_fn != null);
}

test "ordinary ACP ignores private libfx capabilities" {
    const alloc = std.testing.allocator;
    var request = try parseInitializeRequest(
        alloc,
        \\{"protocolVersion":1,"clientCapabilities":{"libfx":"ignored"}}
    ,
        false,
    );
    defer request.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), request.host_tools.tools.len);
    try std.testing.expectEqual(@as(usize, 0), request.host_instructions.len);
}

/// Asks whether the credential's team has Token Pass. A team with Token Pass
/// starts new sessions on the Token Pass default when nothing chose the
/// model. `initialize` never waits for the check; a new session and a prompt
/// do (`awaitTokenPassForSessionStart`, `awaitTokenPassForPrompt`).
fn startTokenPassCheck(state: *ServerState, alloc: Allocator, model_source: config_runtime.ModelSource) void {
    if (state.provider != .gateway) return;
    const source = state.credential_source orelse return;
    const api_key: ?[]const u8 = if (state.api_key.len > 0) state.api_key else null;
    // A client that sends `initialize` again replaces the earlier check. Only
    // an `initialize` that failed comes again, so no prompt waits on it.
    if (state.token_pass_run) |*earlier| earlier.finish(alloc, "initialize_retried");
    state.token_pass_run = null;
    state.token_pass_start = null;
    const named = token_pass_check.name(alloc, source, api_key, state.account_id, state.gateway_team) orelse return;
    state.token_pass_run = .{ .named = named, .home = state.cfg.home_override orelse io_mod.homeDir() };
    state.token_pass_run.?.begin(
        alloc,
        state.cfg.provider_set.select(.gateway).credits orelse gateway_provider.unavailable_credits_provider,
        .{ .credential = api_key, .credential_source = source, .tenant = state.gateway_team },
    );
    if (model_source != .compiled_default or state.process_model_override) return;
    state.token_pass_start = .{};
    applyTokenPassStartModel(state);
}

/// For every request: takes the answer if it has arrived, and never waits.
fn takeTokenPassAnswer(state: *ServerState) void {
    settleTokenPassAnswer(state);
}

/// Whether `initialize` found that nothing chose the model for the launch
/// workspace, so its new sessions start on the start model: the Token Pass
/// check runs for it, or waits for the launch credential read or the first
/// sign-in to start (`adoptFirstSignIn`).
fn launchStartModel(state: *const ServerState) bool {
    if (state.token_pass_start != null) return true;
    const model_source = if (state.startup_credential) |pending| pending.model_source else state.awaiting_first_sign_in orelse return false;
    return state.provider == .gateway and model_source == .compiled_default and !state.process_model_override;
}

/// Before a new session replaces the active one: settles the launch
/// credential that `awaitTokenPassForSessionStart` will wait for, so a read
/// that fails, EOF, or a cancel refuses the request while the active prompt
/// still runs (RULES D6, RULES D9). A start model that nothing chose follows the
/// team's Token Pass check, and a client that reads the models only from the
/// reply waits for the catalog; both need the credential.
pub fn settleStartupCredentialForSessionStart(state: *ServerState, start_model: bool) !void {
    if (state.client_config_option_updates and !start_model) return;
    try settleStartupCredential(state);
}

/// Waits for the Token Pass check and catalog for a session whose own pair says
/// whether nothing chose its model (`PairPlan.waitsForTeam`), in any workspace.
/// `credential` is the server provider's credential that the session takes
/// once it starts, when the server holds another provider's, as after
/// opening that provider's saved chat; null for the server's own.
pub fn awaitTokenPassForSessionStart(state: *ServerState, start_model: bool, credential: ?*const credentials.Credential) !void {
    if (comptime host_target.is_wasm) return;
    std.debug.assert(state.active_prompt == null);
    // A start model that nothing chose follows the check, which needs the
    // credential. A chosen one answers now, and the check starts once the
    // launch credential read ends.
    if (start_model and startModelWaitsForStartupCredential(state)) try settleStartupCredential(state);
    // For a client that applies `config_option_update`, only a start model
    // that nothing chose waits: the catalog's Token Pass marks can choose it.
    // A chosen model's session answers with what fx holds, and its options
    // follow the catalog (`catalog_update`).
    if (state.client_config_option_updates and !start_model) return settleTokenPassAnswer(state);
    try awaitFirstCatalogLoad(state, credential);
    if (start_model) {
        if (state.token_pass_run) |*check| {
            var watch = inputWatch(state);
            watch.start();
            defer watch.stop();
            check.awaitAnswer(state.alloc, &watch.cancelled);
            try stopWatchAfterWait(&watch);
        }
    }
    settleTokenPassAnswer(state);
}

fn settleTokenPassAnswer(state: *ServerState) void {
    const check = if (state.token_pass_run) |*value| value else return;
    check.takeAnswer(state.alloc);
    // A prompt's thread can take the answer too; new sessions follow it here.
    const start = state.token_pass_start orelse return;
    if (check.hasPass() != start.has_pass) applyTokenPassStartModel(state);
}

/// A prompt's side calls, such as its title, run on Token Pass models only
/// for a team with Token Pass (`token_pass_team.modelForSideCall`), so a
/// prompt waits for a check that has not answered. It waits on the prompt's
/// thread, so the reader still reads `session/cancel` and EOF, and a cancel
/// ends the wait.
fn awaitTokenPassForPrompt(state: *ServerState, cancel: *const std.atomic.Value(bool)) void {
    if (comptime host_target.is_wasm) return;
    const check = if (state.token_pass_run) |*value| value else return;
    check.awaitAnswer(state.alloc, cancel);
}

/// Puts new sessions on the team's start model, unless a client chose
/// another model since, at the speeds the rule gives it
/// (`session_pair.runSpeeds`).
fn applyTokenPassStartModel(state: *ServerState) void {
    const start = if (state.token_pass_start) |*value| value else return;
    const has_pass = if (state.token_pass_run) |*check| check.hasPass() else false;
    start.has_pass = has_pass;
    const target = token_pass.startModelFor(state.selected_model, state.configured_model, has_pass) orelse return;
    if (!std.mem.eql(u8, state.selected_model, target)) {
        const owned = state.alloc.dupe(u8, target) catch |err| {
            debug_trace.logf("token_pass", "start model not applied err={t}", .{err});
            return;
        };
        if (state.selected_model.len > 0) state.alloc.free(state.selected_model);
        state.selected_model = owned;
        debug_trace.logf("token_pass", "start model={s}", .{target});
    }
    const speeds = session_pair.runSpeeds(speedInputs(state), has_pass);
    state.turn_settings.fast_mode = speeds.fast_mode;
    state.turn_settings.ultrafast_mode = speeds.ultrafast_mode;
}

/// What a new session's speeds come from (`session_pair.SpeedInputs`): the
/// settings' speeds as `initialize` read them, with the environment's
/// ultrafast mode, and `fx acp`'s speed flags. Only `initialize` sets them,
/// so they hold for every new session.
fn speedInputs(state: *const ServerState) session_pair.SpeedInputs {
    return .{
        .settings = .{
            .fast_mode = state.configured_fast_mode,
            .ultrafast_mode = state.process_ultrafast_override orelse state.configured_ultrafast_mode,
        },
        .fast_flag = state.cfg.fast_override,
        .ultrafast_flag = state.cfg.ultrafast_override,
    };
}

/// `speedInputs` without the environment's ultrafast mode: what a new
/// session's saved speeds come from. A flag still counts, since the person
/// chose it.
fn savedSpeedInputs(state: *const ServerState) session_pair.SpeedInputs {
    var inputs = speedInputs(state);
    inputs.settings.ultrafast_mode = state.configured_ultrafast_mode;
    return inputs;
}

test "savedSpeedInputs leaves out FX_ULTRAFAST and keeps the settings and the flags" {
    var state = ServerState{
        .alloc = std.testing.allocator,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
        .configured_fast_mode = true,
        .configured_ultrafast_mode = false,
        .process_ultrafast_override = true,
    };
    state.cfg.fast_override = null;
    state.cfg.ultrafast_override = null;
    // FX_ULTRAFAST=1 runs ultrafast, and the session saves the settings' fast mode.
    try std.testing.expect(session_pair.runSpeeds(speedInputs(&state), false).ultrafast_mode);
    try std.testing.expectEqualDeep(session_pair.SpeedInputs{ .settings = .{ .fast_mode = true, .ultrafast_mode = false } }, savedSpeedInputs(&state));
    try std.testing.expect(session_pair.runSpeeds(savedSpeedInputs(&state), false).fast_mode);
    // `--ultrafast` is the person's choice and still counts.
    state.cfg.fast_override = false;
    state.cfg.ultrafast_override = true;
    try std.testing.expectEqualDeep(session_pair.SpeedInputs{ .settings = .{ .fast_mode = true, .ultrafast_mode = false }, .fast_flag = false, .ultrafast_flag = true }, savedSpeedInputs(&state));
}

test "speedInputs takes the settings' speeds, the environment's ultrafast mode, and fx acp's speed flags" {
    const Case = struct {
        name: []const u8,
        configured_fast: bool = false,
        configured_ultrafast: bool = false,
        /// As `configureUltrafastStartup` sets it: the flag, else the environment.
        process_ultrafast: ?bool = null,
        fast_flag: ?bool = null,
        ultrafast_flag: ?bool = null,
        expect: session_pair.SpeedInputs,
    };
    const cases = [_]Case{
        .{ .name = "the settings alone", .configured_fast = true, .expect = .{ .settings = .{ .fast_mode = true, .ultrafast_mode = false } } },
        .{ .name = "FX_ULTRAFAST counts as a setting, not a flag", .process_ultrafast = true, .expect = .{ .settings = .{ .fast_mode = false, .ultrafast_mode = true } } },
        .{ .name = "FX_ULTRAFAST=0 over the settings' ultrafast mode", .configured_ultrafast = true, .process_ultrafast = false, .expect = .{ .settings = .{ .fast_mode = false, .ultrafast_mode = false } } },
        .{ .name = "--no-ultrafast over FX_ULTRAFAST", .process_ultrafast = false, .ultrafast_flag = false, .expect = .{ .settings = .{ .fast_mode = false, .ultrafast_mode = false }, .ultrafast_flag = false } },
        .{ .name = "--fast also sets --no-ultrafast", .configured_ultrafast = true, .process_ultrafast = false, .fast_flag = true, .ultrafast_flag = false, .expect = .{ .settings = .{ .fast_mode = false, .ultrafast_mode = false }, .fast_flag = true, .ultrafast_flag = false } },
        .{ .name = "--ultrafast also sets --no-fast", .configured_fast = true, .process_ultrafast = true, .fast_flag = false, .ultrafast_flag = true, .expect = .{ .settings = .{ .fast_mode = true, .ultrafast_mode = true }, .fast_flag = false, .ultrafast_flag = true } },
    };
    for (cases) |case| {
        var state = ServerState{
            .alloc = std.testing.allocator,
            .cfg = undefined,
            .writer = jsonrpc.Writer.init(),
            .configured_fast_mode = case.configured_fast,
            .configured_ultrafast_mode = case.configured_ultrafast,
            .process_ultrafast_override = case.process_ultrafast,
        };
        state.cfg.fast_override = case.fast_flag;
        state.cfg.ultrafast_override = case.ultrafast_flag;
        errdefer std.debug.print("case {s}\n", .{case.name});
        try std.testing.expectEqualDeep(case.expect, speedInputs(&state));
    }
}

const FakeAwakeClock = @import("../core/shared/awake_clock_testing.zig").FakeAwakeClock;
const HeldCredits = @import("../core/gateway/credits_lookup_testing.zig").HeldCredits;

/// A server signed in with an AI Gateway key whose team has no saved Token
/// Pass answer, on the built-in default model and, unless `clock` is
/// `.real`, the fake awake clock. Its credits endpoint says the team has
/// Token Pass once the test releases it. The state points into the fixture,
/// so it stays where `init` put it.
const TokenPassFixture = struct {
    home: std.testing.TmpDir,
    home_path: []u8,
    api_key: [11]u8,
    credits: HeldCredits,
    clock: ?FakeAwakeClock,
    state: ServerState,

    fn init(self: *TokenPassFixture, alloc: Allocator, clock: enum { fake, real }) !void {
        self.home = std.testing.tmpDir(.{});
        errdefer self.home.cleanup();
        self.home_path = try io_mod.dirRealpathAlloc(alloc, self.home.dir, ".");
        errdefer alloc.free(self.home_path);
        self.api_key = "vck_example".*;
        self.credits = .{ .has_pass = true };
        self.state = .{
            .alloc = alloc,
            .cfg = undefined,
            .writer = jsonrpc.Writer.init(),
            .api_key = &self.api_key,
            .credential_source = .ai_gateway_api_key,
        };
        self.state.cfg.home_override = self.home_path;
        self.state.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(.{ .credits = self.credits.provider() });
        self.state.configured_model = try alloc.dupe(u8, "example/built-in-default");
        errdefer alloc.free(self.state.configured_model);
        self.state.selected_model = try alloc.dupe(u8, self.state.configured_model);
        self.clock = if (clock == .fake) FakeAwakeClock.install() else null;
    }

    fn deinit(self: *TokenPassFixture) void {
        const alloc = self.state.alloc;
        self.credits.release();
        if (self.state.token_pass_run) |*started| started.finish(alloc, "test_finished");
        if (self.clock) |*fake| fake.deinit();
        alloc.free(self.state.selected_model);
        alloc.free(self.state.configured_model);
        alloc.free(self.home_path);
        self.home.cleanup();
        @import("../core/gateway/token_pass_team.zig").clear();
    }

    fn check(self: *TokenPassFixture) *token_pass_check.Check {
        return &self.state.token_pass_run.?;
    }

    /// Lets the credits endpoint answer, and waits until its reply is in.
    fn answer(self: *TokenPassFixture) void {
        self.credits.release();
        const task = self.check().lookup.task.?;
        // A failed yield only spins once more.
        while (!task.done.isSet()) std.Thread.yield() catch {};
    }

    /// The event the lookup sets once the credits reply is in.
    fn lookupDone(self: *TokenPassFixture) *std.Io.Event {
        return &self.check().lookup.task.?.done;
    }

    /// How many threads sleep on the lookup.
    fn lookupSleepers(self: *TokenPassFixture) *std.atomic.Value(u32) {
        return &self.check().lookup.task.?.sleepers;
    }

    /// Gives the server an active session, as a prompt has, with its cancel
    /// flags clear.
    fn openSession(self: *TokenPassFixture) *ActiveSessionState {
        self.state.cfg.minimal_kernel = false;
        var active: ActiveSessionState = undefined;
        active.cancel_flag = .init(false);
        active.turn_cancel = .init(false);
        self.state.active_session = active;
        return &self.state.active_session.?;
    }
};

/// The reader's side of a prompt's Token Pass wait: once the fake clock
/// reaches the time `FakeAwakeClock.releaseAt` set inside the wait, it reads
/// `session/cancel` or the end of the client's input on its own thread, as
/// the reader does.
const ReaderDuringWait = struct {
    state: *ServerState,
    input: enum { session_cancel, end_of_input },
    due: std.atomic.Value(bool) = .init(false),

    /// How long, in real time, the reader waits for the release before it
    /// gives up, for a wait that never reaches the release time.
    const give_up_ms: i64 = 10_000;

    fn run(self: *ReaderDuringWait) void {
        // The real clock, which the fake awake clock leaves alone.
        const deadline_ms = io_mod.milliTimestamp() + give_up_ms;
        while (!self.due.load(.seq_cst)) {
            if (io_mod.milliTimestamp() > deadline_ms) return;
            // A failed yield only spins once more.
            std.Thread.yield() catch {};
        }
        switch (self.input) {
            .session_cancel => handleCancel(self.state, true),
            .end_of_input => endOfInput(self.state),
        }
    }
};

test "ACP initialize starts the Token Pass check without waiting for its answer" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;

    startTokenPassCheck(state, state.alloc, .compiled_default);

    // fx has no saved answer and the credits endpoint has not replied, yet
    // `initialize` goes on at once and leaves the check running.
    try std.testing.expectEqual(@as(i64, 0), FakeAwakeClock.elapsedMs());
    try std.testing.expect(fixture.check().lookup.task != null);
    try std.testing.expectEqualStrings("example/built-in-default", state.selected_model);
}

test "ACP's reader waits for an unanswered Token Pass check only in a new session nothing chose a model for" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    // Every request takes what has arrived; a prompt waits on its own
    // thread (`awaitTokenPassForPrompt`).
    takeTokenPassAnswer(state);
    try std.testing.expectEqual(@as(i64, 0), FakeAwakeClock.elapsedMs());
    // A model that the profile or a flag chose does not wait on the answer.
    const start = state.token_pass_start;
    state.token_pass_start = null;
    try awaitTokenPassForSessionStart(state, launchStartModel(state), null);
    try std.testing.expectEqual(@as(i64, 0), FakeAwakeClock.elapsedMs());
    state.token_pass_start = start;
}

test "ACP session/new waits for an unanswered Token Pass check until the wait from the check's start runs out" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    // The client lists its sessions first; on the fake clock this sleep
    // only moves the time on.
    io_mod.sleep(500 * std.time.ns_per_ms);
    try awaitTokenPassForSessionStart(state, launchStartModel(state), null);

    try std.testing.expectEqual(token_pass_check.first_prompt_wait_ms, FakeAwakeClock.elapsedMs());
    try std.testing.expect(fixture.check().lookup.task != null);
    try std.testing.expectEqualStrings("example/built-in-default", state.selected_model);
    // The wait does not start again for the prompt that follows.
    var not_cancelled = std.atomic.Value(bool).init(false);
    awaitTokenPassForPrompt(state, &not_cancelled);
    try std.testing.expectEqual(token_pass_check.first_prompt_wait_ms, FakeAwakeClock.elapsedMs());
}

test "ACP session/new takes a Token Pass answer that arrived after initialize and starts on the Token Pass default" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    state.configured_fast_mode = true;
    state.turn_settings.fast_mode = true;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    fixture.answer();
    try awaitTokenPassForSessionStart(state, launchStartModel(state), null);

    try std.testing.expectEqual(@as(i64, 0), FakeAwakeClock.elapsedMs());
    try std.testing.expectEqualStrings(token_pass.default_model, state.selected_model);
    // Token Pass credit pays only for standard speed.
    try std.testing.expect(!state.turn_settings.fast_mode);
    try std.testing.expectEqual(token_pass.Answer.has_pass, @import("../core/gateway/token_pass_memory.zig").load(state.alloc, fixture.home_path, &fixture.check().named.saved_as.?).?);
}

test "ACP session/new takes the catalog's Token Pass marks without waiting for the check" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    // The catalog that loaded at `initialize` marks a model paid by the
    // team's Token Pass, which AI Gateway does only for a team with one.
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast(token_pass.default_model), .model_type = @constCast("language"), .token_pass = true },
    };
    @import("../core/gateway/token_pass_team.zig").publishCatalog(&entries);
    try awaitTokenPassForSessionStart(state, launchStartModel(state), null);

    try std.testing.expectEqual(@as(i64, 0), FakeAwakeClock.elapsedMs());
    try std.testing.expect(fixture.check().lookup.task != null);
    try std.testing.expectEqualStrings(token_pass.default_model, state.selected_model);
}

test "ACP prompt's Token Pass wait ends at once when the prompt is cancelled" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    var cancelled = std.atomic.Value(bool).init(true);
    awaitTokenPassForPrompt(state, &cancelled);
    try std.testing.expectEqual(@as(i64, 0), FakeAwakeClock.elapsedMs());
    try std.testing.expect(fixture.check().lookup.task != null);

    // Not cancelled, the same prompt waits the check out.
    cancelled.store(false, .seq_cst);
    awaitTokenPassForPrompt(state, &cancelled);
    try std.testing.expectEqual(token_pass_check.first_prompt_wait_ms, FakeAwakeClock.elapsedMs());
}

test "ACP prompt's Token Pass wait ends as soon as session/cancel arrives, not when it next looks at its cancel flag" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);
    const session = fixture.openSession();

    // The client cancels 3 ms into the prompt's wait.
    var reader: ReaderDuringWait = .{ .state = state, .input = .session_cancel };
    FakeAwakeClock.releaseAt(3, &reader.due);
    const thread = try std.Thread.spawn(.{}, ReaderDuringWait.run, .{&reader});
    awaitTokenPassForPrompt(state, &session.cancel_flag);
    thread.join();

    try std.testing.expectEqual(@as(i64, 3), FakeAwakeClock.elapsedMs());
    try std.testing.expect(fixture.check().lookup.task != null);
}

test "ACP prompt's Token Pass wait ends as soon as the client's input ends, not when it next looks at its cancel flag" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);
    const session = fixture.openSession();

    // The client closes its input 3 ms into the prompt's wait.
    var reader: ReaderDuringWait = .{ .state = state, .input = .end_of_input };
    FakeAwakeClock.releaseAt(3, &reader.due);
    const thread = try std.Thread.spawn(.{}, ReaderDuringWait.run, .{&reader});
    awaitTokenPassForPrompt(state, &session.cancel_flag);
    thread.join();

    try std.testing.expectEqual(@as(i64, 3), FakeAwakeClock.elapsedMs());
    try std.testing.expect(fixture.check().lookup.task != null);
}

test "ACP's reader moves new sessions to the Token Pass default when a prompt's thread took the answer" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    fixture.answer();
    // The prompt's thread takes the answer before the reader's next request.
    var not_cancelled = std.atomic.Value(bool).init(false);
    awaitTokenPassForPrompt(state, &not_cancelled);
    try std.testing.expectEqualStrings("example/built-in-default", state.selected_model);
    takeTokenPassAnswer(state);

    try std.testing.expectEqual(@as(i64, 0), FakeAwakeClock.elapsedMs());
    try std.testing.expectEqualStrings(token_pass.default_model, state.selected_model);
}

test "ACP's reader and a prompt's thread take the Token Pass answer at the same time" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    const Prompt = struct {
        fn wait(server: *ServerState, done: *std.atomic.Value(bool)) void {
            var not_cancelled = std.atomic.Value(bool).init(false);
            awaitTokenPassForPrompt(server, &not_cancelled);
            done.store(true, .release);
        }
    };
    var prompt_done = std.atomic.Value(bool).init(false);
    const prompt = try std.Thread.spawn(.{}, Prompt.wait, .{ state, &prompt_done });
    fixture.credits.release();
    while (!prompt_done.load(.acquire) or !fixture.check().hasPass()) {
        takeTokenPassAnswer(state);
        // A failed yield only spins once more.
        std.Thread.yield() catch {};
    }
    prompt.join();
    takeTokenPassAnswer(state);

    try std.testing.expectEqualStrings(token_pass.default_model, state.selected_model);
}

test "ACP session/new wakes as soon as the Token Pass answer arrives, not at its next poll" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    // The credits reply comes 3 ms into the new session's wait.
    FakeAwakeClock.deliverAt(3, &fixture.credits.released, fixture.lookupDone());
    try awaitTokenPassForSessionStart(state, launchStartModel(state), null);

    try std.testing.expectEqual(@as(i64, 3), FakeAwakeClock.elapsedMs());
    try std.testing.expectEqualStrings(token_pass.default_model, state.selected_model);
}

test "ACP prompt's Token Pass wait wakes as soon as the answer arrives, not when it next looks at its cancel flag" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .fake);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    // The credits reply comes 3 ms into the prompt's wait.
    FakeAwakeClock.deliverAt(3, &fixture.credits.released, fixture.lookupDone());
    var not_cancelled = std.atomic.Value(bool).init(false);
    awaitTokenPassForPrompt(state, &not_cancelled);

    try std.testing.expectEqual(@as(i64, 3), FakeAwakeClock.elapsedMs());
    try std.testing.expect(fixture.check().hasPass());
}

test "ACP session/new wakes on the Token Pass answer with the real clock" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: TokenPassFixture = undefined;
    try fixture.init(std.testing.allocator, .real);
    defer fixture.deinit();
    const state = &fixture.state;
    startTokenPassCheck(state, state.alloc, .compiled_default);

    const releaser = try std.Thread.spawn(.{}, HeldCredits.releaseOnceWaiting, .{ &fixture.credits, fixture.lookupSleepers(), 2 * token_pass_check.first_prompt_wait_ms });
    const started_ms = io_mod.awakeMilliTimestamp();
    const waited = awaitTokenPassForSessionStart(state, launchStartModel(state), null);
    const waited_ms = io_mod.awakeMilliTimestamp() - started_ms;
    // Joined before the wait's error returns, since the thread reads the
    // fixture, which the deinit frees.
    releaser.join();
    try waited;

    // The reply goes out once the new session waits on the lookup, which
    // then wakes it long before the 2 s limit.
    if (waited_ms >= @divTrunc(token_pass_check.first_prompt_wait_ms, 2)) {
        std.debug.print("session/new waited {d} ms for an answer sent once it waited\n", .{waited_ms});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings(token_pass.default_model, state.selected_model);
}

fn loadConfiguredStartupState(state: *const ServerState, alloc: Allocator) !startup_state.StartupState {
    if (state.cfg.minimalKernel()) {
        var startup = try startup_state.loadLibfxStartupState(
            alloc,
            state.cfg.workspace_root_override orelse "/",
            state.cfg.model_override orelse state.cfg.default_model,
            state.cfg.default_model,
            state.cfg.default_agent_step_limit,
        );
        errdefer startup.deinit(alloc);
        if (state.cfg.configured_providers_json) |json| {
            startup.configured_providers = try @import("../core/config/configured_provider.zig").Registry.parse_json(alloc, json);
        }
        return startup;
    }
    if (state.cfg.home_override) |home_dir| {
        if (state.cfg.workspace_root_override) |workspace_root| {
            var startup = try startup_state.loadEmbeddedStartupState(
                alloc,
                home_dir,
                workspace_root,
                state.cfg.default_model,
                state.cfg.default_agent_step_limit,
                state.cfg.provider_override,
                state.cfg.model_override,
            );
            startup.auth_mode = state.cfg.auth_mode;
            return startup;
        }
    }
    // A credential the Keychain holds is read beside the request loop
    // (`settleStartupCredential`).
    return startup_state.loadStartupStateLeavingKeychainRead(
        alloc,
        state.cfg.gateway_provider.oauth_transport,
        state.cfg.secret_store,
        state.cfg.default_model,
        state.cfg.default_agent_step_limit,
        state.cfg.auth_mode,
        state.cfg.provider_override,
        state.cfg.model_override,
        &.{},
    );
}

fn configureUltrafastStartup(state: *ServerState, startup: *const startup_state.StartupState) void {
    state.configured_ultrafast_mode = startup.configured_ultrafast_mode;
    state.process_ultrafast_override = state.cfg.ultrafast_override orelse startup.ultrafast_process_override;
    state.turn_settings.ultrafast_mode = state.process_ultrafast_override orelse state.configured_ultrafast_mode;
}

fn handleInitialize(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    if (state.initialized) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Already initialized",
        });
    }

    var request = parseInitializeRequest(
        alloc,
        msg.params_raw,
        state.cfg.minimalKernel(),
    ) catch {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid initialize params",
        });
    };
    defer request.deinit(alloc);

    var startup = loadConfiguredStartupState(state, alloc) catch |err| {
        if (err == error.UnknownConfiguredProvider) if (state.cfg.provider_override) |override| {
            return writeUnknownProvider(state, alloc, msg, override);
        };
        // The same words fx ask and the terminal say for an FX_* value startup refuses.
        const refusal_message = if (types.RefusedEnvOverride.fromErrorName(@errorName(err))) |override| override.rule() else null;
        const static_message = refusal_message orelse config_runtime.modelNotSelectedMessage(err);
        const settings_message = if (static_message == null) try config_runtime.configuredProviderMessage(alloc, err) else null;
        defer if (settings_message) |message| alloc.free(message);
        return state.writer.writeError(alloc, msg.id, .{
            .code = if (static_message != null or settings_message != null) ErrorCode.invalid_request else ErrorCode.internal_error,
            .message = static_message orelse settings_message orelse "Failed to load startup state",
        });
    };
    defer startup.deinit(alloc);
    if (state.cfg.auth_mode == .local and startup.credential == null and
        !(startup.provider == .gateway and state.cfg.credential_override != null))
    {
        if (startup.credential_load_failure) |failure| {
            const classified = auth_runtime.classifyCredentialFailure(failure.source, failure.err);
            // A damaged Google login is one to make again, so the reply
            // offers the login and `session/new` names it (`signInRequiredError`).
            if (!classified.damaged_google_session) {
                if (auth_runtime.preparationError(classified)) |err| return err;
            }
        }
    }
    if (!state.cfg.minimalKernel()) {
        try startup_state.applyWorkspaceLaunch(
            &startup,
            alloc,
            state.cfg.additional_directories,
            state.cfg.saved_directories_suppressed,
        );
    }
    state.clearStartupNotes();
    var providers = state.cfg.provider_set;
    providers.definitions = startup.configured_providers.definitions;
    for (startup.config_diagnostics) |diagnostic| {
        if (diagnostic.cause == .removed_review_model and providers.select(startup.provider).permission_reviewer == null) continue;
        if (diagnostic.note()) |text| {
            const copy = try state.alloc.dupe(u8, text);
            errdefer state.alloc.free(copy);
            try state.startup_notes.append(state.alloc, .{ .text = copy, .warning = diagnostic.isWarning() });
        } else if (diagnostic.reportAtStartup() and diagnostic.isVisibleWarning()) {
            const copy = try config_runtime.allocDiagnosticLine(state.alloc, diagnostic);
            errdefer state.alloc.free(copy);
            try state.startup_notes.append(state.alloc, .{ .text = copy, .warning = true });
        }
        if (diagnostic.recovery_path != null) {
            debug_trace.logf("config", "acp startup diagnostic layer={s} cause={s} recovery_available=true", .{
                @tagName(diagnostic.layer),
                @tagName(diagnostic.cause),
            });
        } else {
            debug_trace.logf("config", "acp startup diagnostic layer={s} cause={s}", .{
                @tagName(diagnostic.layer),
                @tagName(diagnostic.cause),
            });
        }
    }

    // An `initialize` that a cancel or an error reply ended before
    // `state.initialized` left its values in the state, and the client can
    // send it again: each value below frees the one it replaces.
    const launch_root = try state.alloc.dupe(u8, startup.workspace_root);
    if (state.launch_workspace_root.len > 0) state.alloc.free(state.launch_workspace_root);
    state.launch_workspace_root = launch_root;
    if (state.workspace_root.len > 0) state.alloc.free(state.workspace_root);
    state.workspace_root = startup.takeWorkspaceRoot();
    state.workspace_access.deinit(state.alloc);
    state.workspace_access = startup.takeWorkspaceAccess();
    state.requested_directories_bound = false;

    if (comptime experiment_build.included and !host_target.is_wasm) {
        if (state.user_hooks) |*old| old.deinit();
        state.user_hooks = hooks_host.Runtime.init(std.heap.c_allocator, .{
            .enabled = startup.experimental_hooks and !state.cfg.minimalKernel(),
            .home = state.cfg.home_override orelse io_mod.homeDir(),
            .workspace_root = state.workspace_root,
        }) catch |err| blk: {
            debug_trace.logf("hooks", "could not start hooks: {t}", .{err});
            break :blk null;
        };
    }

    if (state.selected_model.len > 0) state.alloc.free(state.selected_model);
    state.selected_model = &.{};
    if (state.cfg.model_override) |override| {
        state.selected_model = try alloc.dupe(u8, override);
        alloc.free(startup.takeSelectedModel());
        state.process_model_override = true;
    } else {
        state.selected_model = startup.takeSelectedModel();
        state.process_model_override = startup.model_source == .process_override;
    }
    // Startup picks `--provider`'s pair, bound to its connection, as it does
    // for `fx ask`; a libfx host reads no settings, so its startup keeps
    // AI Gateway and the name binds to the host's connections below.
    state.provider = startup.provider;
    state.process_provider_override = state.cfg.provider_override != null or config_runtime.providerEnvOverride() != null;
    state.configured_providers.deinit(alloc);
    state.configured_providers = startup.configured_providers;
    startup.configured_providers = .{};
    state.cfg.provider_set.definitions = state.configured_providers.definitions;
    if (state.cfg.minimalKernel()) if (state.cfg.provider_override) |override| {
        // A session saves only a bound connection (`session_codec.validateSessionMetadata`).
        state.provider = override.bind(state.configured_providers) catch
            return writeUnknownProvider(state, alloc, msg, override);
    };
    state.gateway_source_preference = startup.credential_source_preference;
    if (state.configured_model.len > 0) state.alloc.free(state.configured_model);
    state.configured_model = &.{};
    state.configured_model = try alloc.dupe(u8, startup.configured_model);
    if (state.seed_model.len > 0) state.alloc.free(state.seed_model);
    state.seed_model = &.{};
    state.seed_model = try alloc.dupe(u8, startup.seed_model);
    if (state.flag_provider_model) |model| state.alloc.free(model);
    state.flag_provider_model = null;
    if (startup.durable_provider_model) |model| state.flag_provider_model = try state.alloc.dupe(u8, model);
    state.seed_provider = startup.seed_provider;

    // An `initialize` that failed after it started a read can come again.
    dropStartupCredential(state);
    if (state.cfg.auth_mode == .host_managed or hostManagesRoute(state.cfg, state.provider)) {
        // No session exists before `initialize` succeeds, so nothing borrows
        // a sign-in an earlier try adopted.
        if (state.api_key.len > 0) secret.zeroAndFree(state.alloc, state.api_key);
        if (state.account_id) |account_id| state.alloc.free(account_id);
        if (state.gateway_team) |team| state.alloc.free(team);
        state.api_key = &.{};
        state.credential_source = .host_managed;
        state.credential_refresh_after_ms = null;
        state.account_id = null;
        state.gateway_team = null;
    } else {
        const startup_credential_is_final = if (startup.credential) |credential|
            credentialMatchesProvider(credential.source, state.provider) and
                !credentials.sourceRefreshable(credential.source)
        else
            false;
        var startup_credential = if (startup_credential_is_final) startup.takeCredential() else null;
        defer if (startup_credential) |*credential| credential.deinit(alloc);
        var routed_credential: ?credentials.Credential = null;
        defer if (routed_credential) |*credential| credential.deinit(alloc);
        const found: ?*credentials.Credential = if (state.provider == .gateway and state.cfg.credential_override != null) override: {
            routed_credential = .{
                .token = try alloc.dupe(u8, state.cfg.credential_override.?),
                .source = .ai_gateway_api_key,
            };
            break :override &routed_credential.?;
        } else if (startup_credential_is_final)
            &startup_credential.?
        else routed: {
            const preferred = if (model_provider.authorizesCredential(state.provider, startup.credential_source_preference))
                startup.credential_source_preference
            else
                null;
            if (comptime !host_target.is_wasm) {
                if (startup.deferred_credential) |deferred| if (deferred.answers(state.provider, preferred, .refresh_if_needed)) {
                    // The reply needs only to know that a credential may be
                    // there, which asks nothing of the person; the Keychain
                    // read runs beside the request loop.
                    if (!credentials.savedCredentialMayExist(state.cfg.secret_store, state.provider, preferred)) {
                        break :routed null;
                    }
                    state.startup_credential = .{
                        .read = try startup_credential_read.Read.start(state.alloc, state.cfg.gateway_provider.oauth_transport, state.cfg.secret_store, deferred, catalog_update.startupReadEndedFd(state)),
                        .preferred = preferred,
                        .model_source = startup.model_source,
                    };
                    break :routed null;
                };
            }
            // Startup has usually just read this credential; preparing that
            // read spares a second Keychain helper before the reply.
            var startup_read = startup.takeCredentialRead(state.provider, preferred, .refresh_if_needed);
            const prepared = if (startup_read) |*read|
                auth_runtime.prepareReadCredential(alloc, state.provider, read)
            else
                auth_runtime.prepareCredential(
                    alloc,
                    state.cfg.gateway_provider.oauth_transport,
                    state.cfg.secret_store,
                    state.provider,
                    preferred,
                );
            // No usable sign-in yet: the reply offers the login, and the
            // first request that needs one names it (`signInRequiredError`).
            routed_credential = prepared catch |err| switch (err) {
                error.GoogleSignInRequired, error.GoogleSessionDamaged => break :routed null,
                else => return err,
            };
            if (routed_credential == null) break :routed null;
            break :routed &routed_credential.?;
        };
        if (found) |credential| {
            if (credential.token.len != 0 or credential.source == .configured) {
                adoptServerCredential(state, credential);
            }
        }
    }

    state.permission_mode = startup.permission_mode;
    state.permission_rules.deinit(state.alloc);
    state.permission_rules = startup.takePermissionRules();
    state.agent_step_limit = startup.agent_step_limit;
    state.context_limits = startup.context_limits;
    state.context_limits.applyCommandLine(state.cfg.context_limit_overrides);
    state.toolbox_behind = config_runtime.tool_placement.behindToolbox(startup.tool_placement, state.cfg.tool_placement_overrides);
    const turn_settings = try AgentTurnSettings.fromStartup(&startup).clone(state.alloc);
    state.turn_settings.deinit(state.alloc);
    state.turn_settings = turn_settings;
    state.turn_settings.fast_mode = startup.fast_mode and
        (state.cfg.model_override == null or startup.fast_mode_source != .compiled_default);
    state.configured_effort = state.turn_settings.effort;
    state.configured_fast_mode = state.turn_settings.fast_mode;
    state.process_effort_override = null;
    state.process_fast_override = null;
    configureUltrafastStartup(state, &startup);
    // A check below that reads the catalog needs the credential, and a
    // `--fast` value applies over the Token Pass start model, so with either
    // this reply waits for the read, as every reply did before.
    if (state.startup_credential != null and (startupChecksReadCatalog(state) or state.cfg.fast_override != null)) {
        settleStartupCredential(state) catch |err| {
            // A read that found no usable sign-in leaves this launch signed
            // out, so the reply offers the login.
            if (signInRequiredError(alloc, err, state.provider) == null) return err;
            dropStartupCredential(state);
        };
    }
    // Whether a sign-in is in hand, so the catalog and Token Pass starts
    // below can use it. A launch read still running leaves this false until
    // it ends (`adoptStartupCredential` starts them).
    const credential_ready = state.credential_source != null;
    // With no sign-in and no launch read, the first sign-in starts them
    // (`adoptFirstSignIn`), and only the person's own catalog can verify a
    // launch override, so each one stands until a turn checks it.
    const signed_out = !credential_ready and state.startup_credential == null;
    state.awaiting_first_sign_in = if (signed_out and !state.cfg.minimalKernel()) startup.model_source else null;
    const override_check: OverrideCheck = if (signed_out) .after_sign_in else .catalog;
    if (comptime !host_target.is_wasm) {
        // Else the check starts once the read ends (`adoptStartupCredential`).
        if (!state.cfg.minimalKernel() and state.startup_credential == null and credential_ready) startTokenPassCheck(state, alloc, startup.model_source);
    }
    state.context_enabled = startup.context_enabled;
    state.session_titles = startup.session_title_generation;
    state.cache_warming = startup.cache_warming;
    if (comptime experiment_build.included) state.workspace_capture = startup.workspace_capture;
    if (comptime experiment_build.included and !host_target.is_wasm) {
        if (startup.sandbox_execution) loadSandboxPolicyOnce(state);
    }

    if (comptime !host_target.is_wasm) {
        if (!state.cfg.minimalKernel()) try startSkillsLoad(state, state.workspace_root);
    }

    if (!state.cfg.minimalKernel()) {
        const startup_catalog = catalogProviderFor(state, state.provider) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_request,
                .message = "Selected provider is unavailable in this host",
            });
        // Nothing in the reply needs the catalog, so its first load runs
        // while the client goes on (`awaitFirstCatalogLoad`). The load needs
        // the credential: while the read runs, it starts once the read ends
        // (`adoptStartupCredential`).
        if (state.startup_credential == null and credential_ready) {
            startFirstCatalogLoad(state, startup_catalog, request.client_config_option_updates);
            // The checks below read the start model, which the catalog's Token
            // Pass marks can change, so a check that reads the catalog takes its
            // first load and the answer first.
            if (startupChecksReadCatalog(state)) {
                _ = try resolveSelectedModelCapabilities(state, startup_catalog);
                if (comptime !host_target.is_wasm) takeTokenPassAnswer(state);
            }
        }
    }

    if (state.cfg.effort_override) |raw| {
        const effort = types.ReasoningEffort.parse(raw) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid reasoning effort",
            });
        if (!try applyEffortOverride(state, alloc, msg, effort, override_check)) return;
    }

    if (state.cfg.fast_override) |fast| {
        if (!try applyFastOverride(state, alloc, msg, fast, override_check)) return;
    }
    if (!try applyUltrafastOverride(state, alloc, msg, state.turn_settings.ultrafast_mode, override_check)) return;

    state.terminal_ui = request.terminal_ui;
    state.client_notices = request.client_notices;
    state.client_config_option_updates = request.client_config_option_updates;
    state.client_elicitation = request.client_elicitation;
    state.host_tools.deinit();
    state.host_tools = request.host_tools;
    request.host_tools = .{};
    if (state.host_instructions.len > 0) alloc.free(state.host_instructions);
    state.host_instructions = request.host_instructions;
    request.host_instructions = &.{};
    debug_trace.logf("acp", "libfx host capabilities tools={d} instructions_bytes={d}", .{
        state.host_tools.tools.len,
        state.host_instructions.len,
    });
    state.initialized = true;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    try acp_types.writeInitializeResponse(&out.writer, .{
        .image_prompts = !host_target.is_wasm,
        .mcp_servers = state.cfg.allowsAcpMcp(),
        .steering = !host_target.is_wasm and !state.cfg.minimalKernel(),
        .system_prompt = !host_target.is_wasm and !state.cfg.minimalKernel(),
        .additional_directories = workspace_binding.acceptsAdditionalDirectories(state),
        .history_pages = session_sink.hostReadsHistoryPages(),
        .session_usage = state.cfg.google_usage != null and state.cfg.auth_mode == .local,
        // A host that manages auth supplies the credential itself, so the
        // login fx runs in a terminal would change nothing for it.
        .terminal_auth = request.client_terminal_auth and state.cfg.auth_mode != .host_managed,
        .google_login = googleLoginMethods(state, request.client_terminal_auth),
    });
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

/// ACP's `auth_required` error for a route with no sign-in, with the text
/// that names the login to run. Every request that needs a sign-in answers
/// a missing one with it, so the client can offer the login there.
pub fn missingSignInError(alloc: Allocator, provider: model_provider.ProviderId) jsonrpc.RpcError {
    return .{ .code = ErrorCode.authentication_required, .message = missingCredentialMessage(alloc, provider) };
}

/// `missingSignInError`, or a Google sign-in that must be made again, when
/// `err` says the route has no usable sign-in; null for any other error.
pub noinline fn signInRequiredError(alloc: Allocator, err: anyerror, provider: model_provider.ProviderId) ?jsonrpc.RpcError {
    if (auth_runtime.isGoogleSessionDamagedError(err)) {
        return .{ .code = ErrorCode.authentication_required, .message = credentials.google_session_damaged_message };
    }
    const message = switch (err) {
        error.ProviderCredentialUnavailable,
        error.StartupCredentialMissing,
        error.CredentialRefreshUnavailable,
        error.CredentialRefreshRejected,
        error.InvalidGrant,
        error.ExpiredToken,
        error.InvalidClient,
        error.NoRefreshToken,
        => return missingSignInError(alloc, provider),
        error.CredentialAuthorityChanged,
        error.ChatGptAccountChanged,
        error.GrokAccountChanged,
        error.GoogleAccountChanged,
        error.SessionChanged,
        => auth_runtime.preparationFailureNotice(error.CredentialAuthorityChanged).?,
        error.GoogleSignInRequired => credentials.google_sign_in_required_message,
        // The account signed out with no account active: choosing one is a sign-in.
        error.GoogleNoActiveAccount => credentials.no_active_google_account_message,
        // An older fx changed the fx login this one shares, and fx could not
        // check it is still the person's account: a sign-in confirms it.
        error.OldFxLoginChanged => credentials.older_fx_changed_login_message,
        else => return null,
    };
    return .{ .code = ErrorCode.authentication_required, .message = message };
}

fn localGoogleTerminalAuth(state: *const ServerState) bool {
    return state.provider == .google and
        state.cfg.auth_mode == .local and
        !state.cfg.minimalKernel() and
        !host_target.is_wasm;
}

fn googleLoginMethods(state: *const ServerState, client_terminal_auth: bool) acp_types.GoogleLoginMethods {
    if (!client_terminal_auth or !localGoogleTerminalAuth(state)) return .none;
    return if (google_oauth.clientConfigured()) .plan_and_key else .key_only;
}

fn acceptedAuthMethod(state: *const ServerState, method_id: []const u8) bool {
    if (localGoogleTerminalAuth(state)) {
        if (std.mem.eql(u8, method_id, acp_types.google_api_key_auth_method_id)) return true;
        return google_oauth.clientConfigured() and std.mem.eql(u8, method_id, acp_types.google_plan_auth_method_id);
    }
    return std.mem.eql(u8, method_id, acp_types.terminal_auth_method_id);
}

/// `authenticate` for the terminal method fx advertises. ACP v1 clients run
/// the method's args in a terminal and reconnect instead of calling this, so
/// the answer takes a sign-in saved since `initialize`, for a client that
/// sends the request anyway.
fn handleAuthenticate(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const method_id = parseAuthenticateMethodId(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid authenticate params",
        }),
    };
    defer alloc.free(method_id);
    if (!acceptedAuthMethod(state, method_id)) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown authentication method",
        });
    }
    // The sign-in runs in another process, so the launch's read is stale.
    supersedeStartupCredential(state);
    var credential = (prepareForAdmission(state, state.provider) catch |err|
        return state.writer.writeError(alloc, msg.id, signInRequiredError(alloc, err, state.provider) orelse return err)) orelse
        return state.writer.writeResponse(alloc, msg.id, "{}");
    defer deinitCredential(state.alloc, &credential);
    if (!adoptFirstSignIn(state, state.provider, &credential)) {
        const rejected = blk: {
            lockAuthority(state);
            defer unlockAuthority(state);
            if (rejectIfAuthorityChangedLocked(state, state.provider, &credential)) break :blk true;
            adoptServerCredential(state, &credential);
            break :blk false;
        };
        if (rejected) {
            const rpc_err = signInRequiredError(alloc, error.CredentialAuthorityChanged, state.provider).?;
            return state.writer.writeError(alloc, msg.id, rpc_err);
        }
    }
    return state.writer.writeResponse(alloc, msg.id, "{}");
}

fn parseAuthenticateMethodId(alloc: Allocator, params: ?[]const u8) error{ InvalidAuthenticateParams, OutOfMemory }![]u8 {
    const raw = params orelse return error.InvalidAuthenticateParams;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidAuthenticateParams,
    };
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return error.InvalidAuthenticateParams;
    const id = parsed.value.object.get("methodId") orelse return error.InvalidAuthenticateParams;
    if (id != .string) return error.InvalidAuthenticateParams;
    return alloc.dupe(u8, id.string);
}

/// Loads wake the reader only for a client that applies `config_option_update`.
fn startFirstCatalogLoad(state: *ServerState, provider: model_catalog.Provider, config_option_updates: bool) void {
    state.capability_resolver.load_ended_fd = catalog_update.loadEndedFd(state, config_option_updates);
    state.capability_resolver.startLoad(state.alloc, provider, serverCatalogInput(state, null));
}

/// What `initialize` left when the launch credential is in the macOS
/// Keychain: the read it started beside the request loop, for the server's
/// provider, and what the checks the credential opens need. The request loop
/// takes the read once it ends (`takeEndedStartupRead`), and a step that uses
/// the credential first waits for it (`settleStartupCredential`). A request
/// that needs no credential, such as `session/load`, never waits for it.
const PendingStartupCredential = struct {
    /// Null once the read ended.
    read: ?*startup_credential_read.Read,
    /// What an ended read gave instead of a credential, for the first use to
    /// answer with. Null once that use took it: the use after it reads again,
    /// as a new `initialize` would have.
    failure: ?anyerror = null,
    preferred: ?credentials.Source,
    model_source: config_runtime.ModelSource,
};

/// How often a step that waits for the launch credential read checks for
/// EOF or a cancel. The read's end wakes it at once.
const startup_credential_poll_ns: u64 = 10 * std.time.ns_per_ms;

/// Whether the launch credential `initialize` left to its read is not the
/// server's yet.
pub fn startupCredentialPending(state: *const ServerState) bool {
    return state.startup_credential != null;
}

/// Where the launch credential read is, for the request loop's wait
/// (`catalog_update.waitForInputOrLoad`): one the loop has not taken stays
/// until it does, even once it ended.
pub fn startupReadProgress(state: *const ServerState) catalog_update.Progress {
    const pending = state.startup_credential orelse return .none;
    const read = pending.read orelse return .none;
    return if (read.isFinished()) .ended else .running;
}

/// Whether the launch credential read is the credential `provider` takes:
/// the server's provider, whose sign-in it reads.
pub fn startupCredentialCovers(state: *const ServerState, provider: model_provider.ProviderId) bool {
    return state.startup_credential != null and provider.same_authority(state.provider);
}

/// Whether a `session/new` start model waits for the launch credential: it
/// does when nothing chose the model, since the team's Token Pass and the
/// catalog's marks then choose it (`startTokenPassCheck`, D867).
fn startModelWaitsForStartupCredential(state: *const ServerState) bool {
    if (state.startup_credential == null) return false;
    return state.provider == .gateway and !state.process_model_override;
}

/// From the request loop, with no wait: takes a launch credential read that
/// has ended. A credential becomes the server's and the active session's,
/// and the Token Pass check and the catalog's first load start; anything
/// else waits for the first step that uses the credential. It also frees an
/// ended read that another credential replaced.
fn takeEndedStartupRead(state: *ServerState) void {
    if (comptime host_target.is_wasm) return;
    if (state.abandoned_startup_read) |read| if (read.isFinished()) {
        state.abandoned_startup_read = null;
        read.deinit();
    };
    // A prompt's thread reads the server's credential; a prompt takes the
    // read before its turn starts (`prepareTurn`), so none waits here then.
    if (state.active_prompt != null) return;
    takeStartupRead(state);
}

/// Makes what the launch credential read found the server's once the read
/// ended, or keeps why it found none for the first use to answer with.
/// `settleStartupCredential` takes it also while a prompt that needs no
/// sign-in, such as `/rename` with a title, runs.
fn takeStartupRead(state: *ServerState) void {
    const pending = if (state.startup_credential) |*value| value else return;
    const read = pending.read orelse return;
    if (!read.isFinished()) return;
    pending.read = null;
    var credential = (auth_runtime.prepareCredentialRead(state.alloc, state.provider, pending.preferred, read.finish()) catch |err| {
        debug_trace.logf("auth", "acp launch credential read failed err={t}; the first use answers with it", .{err});
        pending.failure = err;
        return;
    }) orelse {
        pending.failure = error.StartupCredentialMissing;
        return;
    };
    defer credential.deinit(state.alloc);
    if (credential.token.len == 0 and credential.source != .configured) {
        pending.failure = error.StartupCredentialMissing;
        return;
    }
    adoptStartupCredential(state, &credential);
}

/// For a step that uses the server's credential: waits for the launch
/// credential read, and makes what it found the server's. EOF or a cancel of
/// the request ends the wait with `error.Cancelled`, and the read goes on.
/// A read that failed gives its error, with the code and text `initialize`
/// gave before it read beside the request loop; the next use reads again.
/// No credential gives `error.StartupCredentialMissing`
/// (`answerDispatchFailure`).
pub fn settleStartupCredential(state: *ServerState) !void {
    if (comptime host_target.is_wasm) return;
    const read = (state.startup_credential orelse return).read;
    if (read) |running| {
        try awaitStartupCredentialRead(state, running);
        takeStartupRead(state);
    }
    const pending = if (state.startup_credential) |*value| value else return;
    if (pending.failure) |err| {
        pending.failure = null;
        return err;
    }
    var credential = (try auth_runtime.prepareCredential(
        state.alloc,
        state.cfg.gateway_provider.oauth_transport,
        state.cfg.secret_store,
        state.provider,
        pending.preferred,
    )) orelse return error.StartupCredentialMissing;
    defer credential.deinit(state.alloc);
    if (credential.token.len == 0 and credential.source != .configured) return error.StartupCredentialMissing;
    adoptStartupCredential(state, &credential);
}

/// Makes `credential` the server's, then starts what it opens. Inside
/// `initialize`, which starts them in its own order, it starts nothing.
fn adoptStartupCredential(state: *ServerState, credential: *credentials.Credential) void {
    const model_source = state.startup_credential.?.model_source;
    state.startup_credential = null;
    {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        adoptServerCredential(state, credential);
    }
    if (state.cfg.minimalKernel() or !state.initialized) return;
    startSignInChecks(state, model_source);
}

/// Makes `credential` the server's when it is the first sign-in for the
/// server's provider since an `initialize` that found none, then starts the
/// checks that `initialize` left for it, as `adoptStartupCredential` does for
/// the launch read. Returns false, and takes nothing, otherwise. Call it with
/// no prompt running, since the active session takes the credential too.
pub fn adoptFirstSignIn(state: *ServerState, provider: model_provider.ProviderId, credential: *credentials.Credential) bool {
    const model_source = takeAwaitedSignIn(state, provider) orelse return false;
    {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        adoptServerCredential(state, credential);
    }
    startSignInChecks(state, model_source);
    return true;
}

/// The model source `initialize` left for the first sign-in, taken once a
/// sign-in for the server's own provider arrives; null when it left none or
/// the sign-in is for another provider.
fn takeAwaitedSignIn(state: *ServerState, provider: model_provider.ProviderId) ?config_runtime.ModelSource {
    const model_source = state.awaiting_first_sign_in orelse return null;
    if (!provider.same_authority(state.provider)) return null;
    state.awaiting_first_sign_in = null;
    return model_source;
}

/// What a sign-in opens: the team's Token Pass check and the catalog's first
/// load, which a client that applies `config_option_update` hears about.
fn startSignInChecks(state: *ServerState, model_source: config_runtime.ModelSource) void {
    startTokenPassCheck(state, state.alloc, model_source);
    const provider = catalogProviderFor(state, state.provider) orelse return;
    startFirstCatalogLoad(state, provider, state.client_config_option_updates);
}

/// Before another credential becomes the server's, such as the one a
/// session on another provider loads with: the launch credential read is
/// no longer the server's, so nothing takes it. A read that still runs is
/// freed once it ends (`takeEndedStartupRead`) or at shutdown.
pub fn supersedeStartupCredential(state: *ServerState) void {
    const pending = state.startup_credential orelse return;
    state.startup_credential = null;
    // The server's own sign-in is still to come, so the first one starts
    // what the read would have.
    if (state.initialized and !state.cfg.minimalKernel()) state.awaiting_first_sign_in = pending.model_source;
    debug_trace.logf("auth", "acp launch credential read replaced by another credential", .{});
    const read = pending.read orelse return;
    if (read.isFinished()) return read.deinit();
    std.debug.assert(state.abandoned_startup_read == null);
    state.abandoned_startup_read = read;
}

/// Waits for `read` to end, or for EOF or a cancel of the request.
fn awaitStartupCredentialRead(state: *ServerState, read: *startup_credential_read.Read) !void {
    if (read.isFinished()) return;
    debug_trace.logf("auth", "acp request waits for the launch credential read", .{});
    var watch = inputWatch(state);
    watch.start();
    defer watch.stop();
    while (!read.isFinished()) {
        if (watch.cancelled.load(.seq_cst)) return error.Cancelled;
        read.waitFor(startup_credential_poll_ns);
    }
    try stopWatchAfterWait(&watch);
}

/// Ends a launch credential read that nothing took, at shutdown or when
/// `initialize` comes again. A Keychain read cannot be interrupted, so this
/// waits for it.
fn dropStartupCredential(state: *ServerState) void {
    if (state.abandoned_startup_read) |read| {
        state.abandoned_startup_read = null;
        read.deinit();
    }
    const pending = state.startup_credential orelse return;
    state.startup_credential = null;
    if (pending.read) |read| read.deinit();
}

/// Starts loading the skills of `workspace_root` beside the request loop, so
/// no reply waits for them; a prompt waits for them first (`awaitSkills`).
/// The newest folder wins: a load still running scans this folder as soon as
/// its own scan ends, on the load's thread, so a session's skills load before
/// its first prompt even when no other request comes.
fn startSkillsLoad(state: *ServerState, workspace_root: []const u8) !void {
    return startSkillsLoadFor(state, workspace_root, state.workspace_access.entries);
}

/// `startSkillsLoad` for a workspace whose additional directories are `entries`.
pub fn startSkillsLoadFor(state: *ServerState, workspace_root: []const u8, entries: []const workspace_access.Entry) !void {
    if (state.cfg.minimalKernel()) return;
    // A load that cannot start leaves the prompt to load the skills itself.
    errdefer state.skills_load_failed = true;
    const alloc = state.alloc;
    if (state.skills.dir.len == 0) {
        // An empty catalog records the managed directory the load scans.
        if (try skill_loading.resolveManagedSkillsDir(alloc)) |dir| {
            state.skills.replaceLoaded(alloc, dir, &.{}, &.{}) catch |err| {
                alloc.free(dir);
                return err;
            };
        }
    }
    const home = try skill_loading.resolveSkillsHome(alloc);
    defer if (home) |value| alloc.free(value);
    var additional: skill_runtime.AdditionalDirectories = .{};
    _ = try state.skills.requestWorkspaceRefresh(alloc, workspace_root, home, additional.policy(builtin_skills.root_policy, entries));
}

/// Waits for the skills load that `startSkillsLoad` started, so a prompt sees
/// every skill of its workspace. When the newest load failed or could not
/// start, the prompt loads the skills itself, as `initialize` did before it
/// loaded skills beside the request loop; a prompt whose own load fails gets
/// the error, and the next prompt tries again.
fn awaitSkills(state: *ServerState) !void {
    if (comptime host_target.is_wasm) return;
    if (state.cfg.minimalKernel()) return;
    const alloc = state.alloc;
    var additional: skill_runtime.AdditionalDirectories = .{};
    const policy = additional.policy(builtin_skills.root_policy, state.workspace_access.entries);
    while (state.skills.refreshActive()) {
        switch (try state.skills.awaitRefresh(alloc, state.workspace_root, policy)) {
            .adopted => {
                state.skills_load_failed = false;
                skill_runtime.traceDiagnostics("acp_skills", state.skills.diagnostics);
            },
            .unchanged => state.skills_load_failed = false,
            .failed => state.skills_load_failed = true,
            .none => {},
        }
    }
    // Only once no load runs, so this never scans a folder a load also scans.
    if (!state.skills_load_failed) return;
    debug_trace.logf("skills", "acp skills load failed; loading them before the prompt", .{});
    var loaded = try skill_loading.loadSkills(alloc, state.workspace_root, policy);
    errdefer loaded.deinit(alloc);
    skill_runtime.traceDiagnostics("acp_skills", loaded.diagnostics);
    try state.skills.replaceLoaded(alloc, loaded.dir, loaded.skills, loaded.diagnostics);
    loaded = .{};
    state.skills_load_failed = false;
}

/// The selected model's capabilities from `provider`'s catalog, loading it
/// first if needed. A first load whose request cannot connect gives up after
/// `gateway_provider.catalog_connect_wait_ms`, as `fx ask`'s does, so a
/// dead network doesn't hold up the reply for the 20 to 30 seconds its DNS
/// lookup or connect takes to fail (`CapabilityResolver.resolveWithin`).
/// EOF or a cancel of the request ends the wait with `error.Cancelled`.
fn resolveSelectedModelCapabilities(
    state: *ServerState,
    provider: model_catalog.Provider,
) !model_capabilities.Capabilities {
    try settleStartupCredential(state);
    var watch = inputWatch(state);
    // Only a catalog the server does not hold yet waits (`resolveWithin`).
    if (!holdsServerCatalog(state, provider)) watch.start();
    defer watch.stop();
    const capabilities = try state.capability_resolver.resolveWithin(
        state.alloc,
        provider,
        serverCatalogInput(state, &watch.cancelled),
        state.selected_model,
        state.cfg.provider_set.select(state.provider).fallbackModelCapabilities(state.selected_model),
        gateway_provider.catalog_connect_wait_ms,
    );
    try stopWatchAfterWait(&watch);
    return capabilities;
}

/// Stops `watch` once the wait it watched ended, and returns
/// `error.Cancelled` when it saw EOF or a cancel of the request. The load can
/// end just after the watch saw one, and then the wait ends as if the load
/// ended first: the catalog is kept, but the request is still cancelled. The
/// watch stops before the check, so a cancel it read up to then is not missed
/// (`tests/tla/acp_eof/CatalogUpdate.tla` `NoTurnAfterWaitEnded`).
fn stopWatchAfterWait(watch: *input_watch.Watch) model_capabilities.ResolveError!void {
    watch.stop();
    if (watch.cancelled.load(.seq_cst)) return error.Cancelled;
}

/// Watches the client's input while the reader's thread waits for the
/// request it handles, so EOF or a cancel of that request ends the wait. A
/// wait outside the read loop gets a watch that starts nothing.
fn inputWatch(state: *const ServerState) input_watch.Watch {
    return .{ .alloc = state.alloc, .reader = state.input_reader, .request = state.handled_request };
}

/// Refuses `initialize` for a `--provider` that no connection or built-in
/// provider answers to.
fn writeUnknownProvider(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, provider: model_provider.ProviderId) !void {
    const message = try config_runtime.unknownProviderMessage(alloc, provider.label());
    defer alloc.free(message);
    return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = message });
}

/// The person's settings files as they are now, with the overrides for
/// `workspace_root`, the workspace a session runs in. A session's own
/// workspace comes from its request's `cwd` before the server adopts it
/// (`workspace_binding.commit`), so the caller names it. Caller owns them.
fn loadMergedSettings(state: *const ServerState, alloc: Allocator, workspace_root: []const u8) !config_runtime.Settings {
    // The server picks the provider (`state.provider`); these loads read
    // only `models`, so a stale default provider fails none of them.
    return config_runtime.loadMergedSettingsFor(alloc, state.cfg.home_override orelse io_mod.homeDir(), workspace_root, .chosen_by_caller);
}

/// Step one of a session's pair (`session_pair.choose`): what it runs, with
/// the model still open when nothing chose it, and for a new session what
/// it saves. Owns its slices; free with `deinit`.
pub const PairPlan = struct {
    provider: model_provider.ProviderId,
    model: union(enum) { chosen: []u8, start_model },
    seed_model: ?[]u8,
    flag_provider_model: ?[]u8,

    pub fn deinit(self: *PairPlan, alloc: Allocator) void {
        switch (self.model) {
            .chosen => |model| alloc.free(model),
            .start_model => {},
        }
        if (self.seed_model) |model| alloc.free(model);
        if (self.flag_provider_model) |model| alloc.free(model);
        self.* = undefined;
    }

    /// Whether the session waits for the team's Token Pass answer before it
    /// starts (`awaitTokenPassForSessionStart`).
    pub fn waitsForTeam(self: *const PairPlan) bool {
        return self.model == .start_model;
    }
};

/// A session's pair once `finishSessionPair` named its model. Owns its
/// slices; free with `deinit`.
pub const SessionPair = struct {
    provider: model_provider.ProviderId,
    model: []u8,
    speeds: session_pair.Speeds,
    /// The fast mode a new session saves: the rule over the settings' own
    /// speeds and the flags, without FX_ULTRAFAST, which a session never
    /// keeps (`savedSpeedInputs`), as the terminal's sessions save.
    saved_fast_mode: bool,
    seed_model: ?[]u8,
    flag_provider_model: ?[]u8,

    pub fn deinit(self: *SessionPair, alloc: Allocator) void {
        alloc.free(self.model);
        if (self.seed_model) |model| alloc.free(model);
        if (self.flag_provider_model) |model| alloc.free(model);
        self.* = undefined;
    }
};

/// Step one for a session in `workspace_root`: reads its inputs and chooses
/// its pair (`session_pair.choose`), or returns the not-selected error. It
/// changes nothing, so a caller runs it before the request stops anything.
/// `saved` is a loaded session's own pair, null for a new session. A new
/// session in the launch workspace keeps what `initialize` picked (row D);
/// every other session reads its workspace's settings now.
pub fn planSessionPair(state: *const ServerState, alloc: Allocator, workspace_root: []const u8, saved: ?session_codec.ProviderModel) !PairPlan {
    const new_in_launch = saved == null and std.mem.eql(u8, workspace_root, state.launch_workspace_root);
    var settings: config_runtime.Settings = if (new_in_launch or state.cfg.minimalKernel()) .{} else try loadMergedSettings(state, alloc, workspace_root);
    defer settings.deinit(alloc);
    const choice = try session_pair.choose(.{
        .run_provider = if (state.process_provider_override) .{ .id = state.provider, .origin = if (state.cfg.provider_override != null) .flag else .env } else null,
        .run_model = if (state.process_model_override) state.selected_model else null,
        .saved = saved,
        .workspace = if (new_in_launch) .{ .launch = .{
            .model = state.selected_model,
            .start_model = launchStartModel(state),
            .seed_model = state.seed_model,
            .flag_provider_model = state.flag_provider_model,
        } } else .{ .models = &settings.models },
        .initialize_provider = state.provider,
        .seed_provider = state.seed_provider,
        .builtin_default = state.cfg.default_model,
    });
    const seed_model = if (choice.seed_model) |model| try alloc.dupe(u8, model) else null;
    errdefer if (seed_model) |model| alloc.free(model);
    const flag_provider_model = if (choice.flag_provider_model) |model| try alloc.dupe(u8, model) else null;
    errdefer if (flag_provider_model) |model| alloc.free(model);
    return .{
        .provider = choice.provider,
        .model = switch (choice.model) {
            .chosen => |model| .{ .chosen = try alloc.dupe(u8, model) },
            .start_model => .start_model,
        },
        .seed_model = seed_model,
        .flag_provider_model = flag_provider_model,
    };
}

/// Step two: names the start model from the team's Token Pass answer, which
/// a new session that waits for it has once `awaitTokenPassForSessionStart`
/// returns, and the speeds a new session runs at. Takes the plan's slices.
pub fn finishSessionPair(state: *ServerState, alloc: Allocator, plan: *PairPlan) !SessionPair {
    const has_pass = if (state.token_pass_run) |*check| check.hasPass() else false;
    const model: session_pair.Model = switch (plan.model) {
        .chosen => |chosen| .{ .chosen = chosen },
        .start_model => .start_model,
    };
    const done = session_pair.finish(model, state.cfg.default_model, has_pass, speedInputs(state));
    const saved = session_pair.finish(model, state.cfg.default_model, has_pass, savedSpeedInputs(state));
    const saved_model: ?[]u8 = switch (plan.model) {
        .chosen => plan.seed_model,
        .start_model => if (plan.seed_model) |seed| try alloc.dupe(u8, session_pair.savedModel(model, seed, done)) else null,
    };
    errdefer if (plan.model == .start_model) if (saved_model) |owned| alloc.free(owned);
    const owned_model = switch (plan.model) {
        .chosen => |chosen| chosen,
        .start_model => try alloc.dupe(u8, done.model),
    };
    if (plan.model == .start_model) if (plan.seed_model) |seed| alloc.free(seed);
    const pair: SessionPair = .{
        .provider = plan.provider,
        .model = owned_model,
        .speeds = done.speeds,
        .saved_fast_mode = saved.speeds.fast_mode,
        .seed_model = saved_model,
        .flag_provider_model = plan.flag_provider_model,
    };
    plan.* = .{ .provider = plan.provider, .model = .start_model, .seed_model = null, .flag_provider_model = null };
    return pair;
}

/// Whether `initialize`'s `--effort`, `--fast` or `ultrafast_mode` check
/// reads the catalog: each does only for a value other than its default.
fn startupChecksReadCatalog(state: *const ServerState) bool {
    if (state.turn_settings.ultrafast_mode or (state.cfg.fast_override orelse false)) return true;
    const raw = state.cfg.effort_override orelse return false;
    const effort = types.ReasoningEffort.parse(raw) orelse return false;
    return model_capabilities.effortNeedsCatalog(effort);
}

/// The catalog request for the server's own credential.
fn serverCatalogInput(state: *const ServerState, cancel_flag: ?*std.atomic.Value(bool)) model_catalog.FetchInput {
    return .{
        .access = if (state.cfg.auth_mode == .host_managed)
            .host_managed
        else
            credentials.catalogAccessForCredentialAndAccount(
                state.credential_source,
                state.api_key,
                state.gateway_team,
                state.account_id,
            ),
        .endpoint = state.cfg.gateway_models_path,
        .cancel_flag = cancel_flag,
    };
}

/// Takes the catalog's first load once it ends, or loads the catalog when
/// none ran, for the server's own provider and credential, as `initialize`
/// did before it stopped waiting. Bounded, and ended by EOF or a cancel, as
/// `resolveSelectedModelCapabilities` says. Replies that list models wait on
/// the same load through `refreshModelCatalogForOptions`. A libfx core loads
/// no catalog at start. `credential`, when set, asks in place of the
/// server's (`awaitTokenPassForSessionStart`).
fn awaitFirstCatalogLoad(state: *ServerState, credential: ?*const credentials.Credential) !void {
    if (!state.initialized or state.cfg.minimalKernel()) return;
    try settleStartupCredential(state);
    const provider = catalogProviderFor(state, state.provider) orelse return;
    var watch = inputWatch(state);
    var input = serverCatalogInput(state, &watch.cancelled);
    if (credential) |own| input.access = credentials.catalogAccessForCredentialAndAccount(
        own.source,
        own.token,
        own.team_id orelse own.team_slug,
        own.account_id,
    );
    // A catalog loaded for another provider or access, such as a saved
    // chat's, does not answer for the server's own.
    if (state.capability_resolver.holdsCatalogFor(provider, input.access, .any)) return;
    watch.start();
    defer watch.stop();
    try state.capability_resolver.refreshWithin(state.alloc, provider, input, gateway_provider.catalog_connect_wait_ms);
    try stopWatchAfterWait(&watch);
}

/// Whether the resolver holds the server's own catalog for `provider`: one
/// loaded for another provider or access, such as a saved chat's, does not
/// answer for the server's model.
fn holdsServerCatalog(state: *const ServerState, provider: model_catalog.Provider) bool {
    return state.capability_resolver.holdsCatalogFor(provider, serverCatalogInput(state, null).access, .any);
}

/// Applies a host-supplied reasoning effort override to sessions created after
/// initialize. A non-default effort must be one of the selected model's
/// advertised efforts whenever the catalog resolves; a catalog outage leaves
/// the override in place, matching turn-time capability fallback. Returns
/// false after writing the rejection response.
fn applyEffortOverride(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, effort: types.ReasoningEffort, check: OverrideCheck) !bool {
    state.turn_settings.effort = effort;
    state.process_effort_override = effort;
    if (check == .after_sign_in) return true;
    if (!model_capabilities.effortNeedsCatalog(effort)) return true;

    const bundle = state.cfg.provider_set.select(state.provider);
    const fallback = bundle.fallbackModelCapabilities(state.selected_model);
    var capabilities: model_capabilities.Capabilities = undefined;
    const catalog_provider = catalogProviderFor(state, state.provider) orelse return true;
    if (!holdsServerCatalog(state, catalog_provider)) {
        // `initialize` does not wait for the catalog's first load, and a
        // libfx core starts none; explicit effort and fast overrides are the
        // creation-time consumers that need it. A catalog loaded for another
        // provider or access does not answer for the server's model.
        capabilities = try resolveSelectedModelCapabilities(state, catalog_provider);
    } else {
        capabilities = state.capability_resolver.available(state.selected_model, fallback);
    }
    // A failed catalog lookup cannot name the supported set, so the effort
    // stands (`model_capabilities.effortVerdict`); the turn-time capability
    // check remains the backstop.
    const verdict = model_capabilities.effortVerdict(alloc, capabilities, state.capability_resolver.answered(), effort, state.selected_model) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to validate reasoning effort",
        });
        return false;
    };
    if (verdict == .unlisted) {
        const message = verdict.unlisted;
        defer alloc.free(message);
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
            .data = .{
                .code = "LIBFX_MODEL_UNSUPPORTED_EFFORT",
                .model = state.selected_model,
                .capability = "effort",
            },
        });
        return false;
    }
    return true;
}

/// Applies a host-supplied fast-lane override to sessions created after
/// initialize. Enabling fast mode requires the selected model to offer a fast
/// path whenever the catalog resolves; a catalog outage leaves the override in
/// place, matching turn-time capability fallback. Disabling is always
/// accepted. Returns false after writing the rejection response.
fn applyFastOverride(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, fast: bool, check: OverrideCheck) !bool {
    state.turn_settings.fast_mode = fast;
    state.process_fast_override = fast;
    if (!fast or check == .after_sign_in) return true;

    const bundle = state.cfg.provider_set.select(state.provider);
    const fallback = bundle.fallbackModelCapabilities(state.selected_model);
    var capabilities: model_capabilities.Capabilities = undefined;
    const catalog_provider = catalogProviderFor(state, state.provider) orelse return true;
    if (!holdsServerCatalog(state, catalog_provider)) {
        // Shares the effort override's one-shot catalog resolve: creation is
        // the only point that can reject before any turn runs.
        capabilities = try resolveSelectedModelCapabilities(state, catalog_provider);
    } else {
        capabilities = state.capability_resolver.available(state.selected_model, fallback);
    }
    // A catalog that did not answer cannot confirm a fast path; the
    // turn-time capability gate remains the backstop.
    if (!state.capability_resolver.answered()) return true;

    const rejection = fastOverrideRejection(alloc, capabilities, state.selected_model) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to validate fast mode",
        });
        return false;
    };
    if (rejection) |message| {
        defer alloc.free(message);
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
            .data = .{
                .code = "LIBFX_MODEL_UNSUPPORTED_FAST",
                .model = state.selected_model,
                .capability = "fast",
            },
        });
        return false;
    }
    return true;
}

/// Pure decision for a host-supplied fast override: returns an owned rejection
/// message naming the model, or null when the model offers a fast path. An
/// intrinsically fast model already satisfies the request. Caller frees the
/// returned slice.
fn fastOverrideRejection(
    alloc: Allocator,
    capabilities: model_capabilities.Capabilities,
    model: []const u8,
) Allocator.Error!?[]u8 {
    if (capabilities.supports_fast_mode or capabilities.intrinsic_fast) return null;
    return try alloc.print("Fast mode is not available for model \"{f}\"", .{text_utils.terminalSafe(model)});
}

test "fastOverrideRejection accepts models with a fast path" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(?[]u8, null), try fastOverrideRejection(alloc, .{ .supports_fast_mode = true }, "provider/model"));
    try std.testing.expectEqual(@as(?[]u8, null), try fastOverrideRejection(alloc, .{ .intrinsic_fast = true }, "provider/model-fast"));
}

test "the fast and ultrafast refusals name a model without its escape bytes" {
    const alloc = std.testing.allocator;
    const fast = (try fastOverrideRejection(alloc, .{}, "evil\x1b[2Jmodel")).?;
    defer alloc.free(fast);
    try std.testing.expect(std.mem.findScalar(u8, fast, 0x1b) == null);
    const ultrafast = (try ultrafastOverrideRejection(alloc, .gateway, .{}, "evil\x1b[2Jmodel")).?;
    defer alloc.free(ultrafast);
    try std.testing.expect(std.mem.findScalar(u8, ultrafast, 0x1b) == null);
}

test "fastOverrideRejection names models without a fast path" {
    const alloc = std.testing.allocator;
    const rejection = (try fastOverrideRejection(alloc, .{}, "provider/plain")).?;
    defer alloc.free(rejection);
    try std.testing.expectEqualStrings("Fast mode is not available for model \"provider/plain\"", rejection);
}

/// How `initialize` checks a launch override against the model catalog.
const OverrideCheck = enum {
    /// Signed in: the catalog the sign-in loads verifies it now.
    catalog,
    /// Signed out: only the person's own catalog can verify it, so the
    /// override stands and the turn checks it once a sign-in exists
    /// (`ultrafastPromptAllowed`, the turn's capability fallback).
    after_sign_in,
};

/// Applies a host-supplied ultrafast override before session creation. Unlike
/// fast mode, enabling it requires a verified Gateway catalog capability; a
/// catalog failure cannot silently send an unverified ultrafast request.
fn applyUltrafastOverride(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, ultrafast: bool, check: OverrideCheck) !bool {
    if (!ultrafast) {
        state.turn_settings.ultrafast_mode = false;
        return true;
    }
    if (check == .after_sign_in) return true;
    if (state.provider != .gateway) {
        return writeUltrafastOverrideFailure(state, alloc, msg, "Ultrafast mode is unavailable for the selected provider");
    }
    const catalog_provider = catalogProviderFor(state, state.provider) orelse
        return writeUltrafastOverrideFailure(state, alloc, msg, "Ultrafast mode is unavailable for the selected provider");
    const capabilities = try resolveSelectedModelCapabilities(state, catalog_provider);
    if (!state.capability_resolver.answered()) {
        return writeUltrafastOverrideFailure(state, alloc, msg, "Ultrafast mode requires a verified Gateway model catalog");
    }
    const rejection = try ultrafastOverrideRejection(alloc, state.provider, capabilities, state.selected_model);
    if (rejection) |message| {
        defer alloc.free(message);
        return writeUltrafastOverrideFailure(state, alloc, msg, message);
    }
    state.turn_settings.ultrafast_mode = true;
    return true;
}

fn writeUltrafastOverrideFailure(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, message: []const u8) !bool {
    try state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = message,
        .data = .{
            .code = "LIBFX_MODEL_UNSUPPORTED_ULTRAFAST",
            .model = state.selected_model,
            .capability = "ultrafast",
        },
    });
    return false;
}

/// Pure capability policy: ultrafast is an opt-in Gateway OpenAI catalog lane.
/// Caller frees a non-null rejection message.
fn ultrafastOverrideRejection(
    alloc: Allocator,
    provider: model_provider.ProviderId,
    capabilities: model_capabilities.Capabilities,
    model: []const u8,
) Allocator.Error!?[]u8 {
    if (model_capabilities.ultrafastSupported(capabilities, provider, model)) return null;
    return try alloc.print("Ultrafast mode is not available for model \"{f}\"", .{text_utils.terminalSafe(model)});
}

test "ultrafastOverrideRejection accepts only Gateway models with the catalog capability" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(?[]u8, null), try ultrafastOverrideRejection(alloc, .gateway, .{ .supports_ultrafast_mode = true }, "openai/model"));
    const rejection = (try ultrafastOverrideRejection(alloc, .codex, .{ .supports_ultrafast_mode = true }, "openai/model")).?;
    defer alloc.free(rejection);
    try std.testing.expect(std.mem.find(u8, rejection, "openai/model") != null);
    const unavailable = (try ultrafastOverrideRejection(alloc, .gateway, .{}, "openai/model")).?;
    defer alloc.free(unavailable);
    // A catalog entry with the tier off the `openai/` route would fail every prompt.
    const off_route = try ultrafastOverrideRejection(alloc, .gateway, .{ .supports_ultrafast_mode = true }, "partner/model");
    defer if (off_route) |message| alloc.free(message);
    try std.testing.expect(off_route != null);
}

test "ACP answers an ultrafast override without waiting out a model catalog that cannot connect" {
    // A Gateway catalog on a dead network: its request never connects, and
    // it fails only when released at teardown or once a stalled DNS lookup would give up.
    const UnconnectableCatalog = struct {
        give_up_ms: u32 = 6_000,
        release: std.Io.Event = .unset,

        fn fetch(raw: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (@import("../core/shared/testing_event.zig").setWithin(&self.release, self.give_up_ms)) {
                return .{ .failure = .{ .category = .cancellation } };
            }
            return .{ .failure = .{ .category = .transport } };
        }
    };
    const Capture = struct {
        saw_catalog_failure: bool = false,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, frame, "requires a verified Gateway model catalog") != null) {
                self.saw_catalog_failure = true;
            }
        }
    };
    var catalog = UnconnectableCatalog{};
    var capture = Capture{};
    var model = "openai/gpt-5.5".*;
    var state = ServerState{
        .alloc = std.testing.allocator,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(&capture, Capture.write),
        .selected_model = &model,
    };
    defer state.capability_resolver.deinit(state.alloc);
    // Unblock `fetch` before `capability_resolver.deinit` joins its abandoned thread.
    defer catalog.release.set(io_mod.getIo());
    state.cfg.auth_mode = .host_managed;
    state.cfg.gateway_models_path = "/v1/models";
    state.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(.{
        .model_catalog = .{ .context = &catalog, .fetch_fn = UnconnectableCatalog.fetch, .reports_connection = true },
    });
    var msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "initialize" };

    const started_ms = model_catalog.clockMs();
    try std.testing.expect(!try applyUltrafastOverride(&state, std.testing.allocator, &msg, true, .catalog));
    const elapsed_ms = model_catalog.clockMs() - started_ms;

    // The override fails as on any catalog outage, after the first load's wait
    // rather than after the lookup gives up.
    try std.testing.expect(elapsed_ms < 5_000);
    try std.testing.expect(capture.saw_catalog_failure);
    try std.testing.expect(!state.turn_settings.ultrafast_mode);
}

test "ACP keeps its model catalog when a due refresh cannot connect" {
    // A Gateway catalog that answers, then goes behind a dead network: its
    // request never connects, and it fails only when released at teardown or
    // once a stalled DNS lookup would give up.
    const RefreshingCatalog = struct {
        answers: std.atomic.Value(bool) = .init(true),
        give_up_ms: u32 = 6_000,
        release: std.Io.Event = .unset,

        fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.answers.load(.seq_cst)) {
                if (input.connected) |connected| connected.store(true, .release);
                var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
                errdefer model_catalog.freeModelCatalog(alloc, &entries);
                const id = try alloc.dupe(u8, "openai/gpt-5.5");
                errdefer alloc.free(id);
                const model_type = try alloc.dupe(u8, "language");
                errdefer alloc.free(model_type);
                try entries.append(alloc, .{ .id = id, .model_type = model_type });
                return .{ .catalog = entries };
            }
            if (@import("../core/shared/testing_event.zig").setWithin(&self.release, self.give_up_ms)) {
                return .{ .failure = .{ .category = .cancellation } };
            }
            return .{ .failure = .{ .category = .transport } };
        }
    };
    var catalog = RefreshingCatalog{};
    var model = "openai/gpt-5.5".*;
    var state = ServerState{
        .alloc = std.testing.allocator,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
        .selected_model = &model,
    };
    defer state.capability_resolver.deinit(state.alloc);
    // Unblock `fetch` before `capability_resolver.deinit` joins its abandoned thread.
    defer catalog.release.set(io_mod.getIo());
    state.cfg.minimal_kernel = false;
    state.cfg.auth_mode = .host_managed;
    state.cfg.gateway_models_path = "/v1/models";
    state.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(.{
        .model_catalog = .{
            .context = &catalog,
            .fetch_fn = RefreshingCatalog.fetch,
            .reports_connection = true,
            .refresh_interval_ms = 60_000,
        },
    });
    var active: ActiveSessionState = undefined;
    active.provider = .gateway;
    state.active_session = active;

    try refreshModelCatalogForOptions(&state);
    try std.testing.expectEqual(@as(usize, 1), state.capability_resolver.catalogEntries().?.len);

    // The refresh interval passes while the network is down.
    state.capability_resolver.last_attempt_ms -= 60_000;
    catalog.answers.store(false, .seq_cst);
    const started_ms = model_catalog.clockMs();
    try refreshModelCatalogForOptions(&state);
    const elapsed_ms = model_catalog.clockMs() - started_ms;

    // The refresh fails as on any catalog outage, after the wait for its
    // connection rather than after the lookup gives up, and the models the
    // catalog already listed stay in use.
    try std.testing.expect(elapsed_ms < 5_000);
    try std.testing.expectEqualStrings("openai/gpt-5.5", state.capability_resolver.catalogEntries().?[0].id);
}

/// The answer to a `session/cancel` request that came after a close was
/// taken (`handleUserCancel`). ACP's code for a method aborted by shutdown.
const cancel_not_taken_closing: jsonrpc.RpcError = .{
    .code = ErrorCode.request_cancelled,
    .message = "fx is closing, so it did not cancel the turn; the turn stays open for the next launch",
};

/// The client cancelled the running turn: the session's cancel marker writes
/// the turn's durable cancel mark, off this reader thread, so the next
/// launch never continues it (D108, `RULES.md` H3), and the turn stops.
/// Returns whether fx took the cancel.
fn handleUserCancel(state: *ServerState) bool {
    // After a close signal or the end of input, the closer saves the turn
    // open and ends fx, as for `fx ask`'s Ctrl+C: a cancel now would mark or
    // end the turn the close leaves open for the next launch
    // (`tests/tla/recovery/HeadlessClose.tla` LateCancelLoses, CloseResumes).
    if (closer.closeTaken()) {
        debug_trace.logf("acp", "event=cancel_dropped reason=close_taken", .{});
        return false;
    }
    if (state.active_session) |*session| {
        if (state.active_prompt != null) {
            session.turn_marks.request(session.prompt_turn);
            markCancelling(session);
        }
    }
    handleCancel(state, true);
    // A libfx host leaves the turn's open request to fx. It ends only now,
    // after the mark and the cancel flags, so it can only end the turn as
    // cancelled (`tests/tla/sdk/CancelMark.tla` `CancelEnd`, planted bug
    // AbortFirst).
    if (state.cfg.host_fetch_abort) |fetch| fetch.abort();
    return true;
}

/// The session's store marks the running turn cancelling before the turn
/// stops, so a load that finds the turn still open ends it as cancelled
/// (D108, `tests/tla/sdk/CancelMark.tla` `CancelledTurnNeverSent`): the
/// session log through its cancel marker, and a host journal with one
/// notification on the host's pipe, never a disk write, before the cancel
/// flag is set, so the turn's end comes after it. The web core reads no ACP
/// message while a prompt runs, so there the turn marks it as soon as it
/// sees the cancel: its host closed steering (`prompt.zig`
/// `cancelOnHostSteeringClosed`, `takeSteeringBoundary`), or a host tool
/// call came back cancelled (`callHostToolWithSchemaTypes`).
pub fn markCancelling(session: *ActiveSessionState) void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.turnCancelling() catch |err| {
        // The turn still stops; its end, when it comes, is on record.
        debug_trace.logf("session", "event=libfx_journal_cancel_mark_dropped session={s} err={t}", .{ session.session_id, err });
    };
}

fn handleCancel(state: *ServerState, notify_client: bool) void {
    if (state.active_session) |*session| {
        debug_trace.eventf("interrupt", "cancel_requested", .{}, "source=acp active_tool_known=false", .{});
        session.turn_cancel.store(true, .seq_cst);
        session.cancel_flag.store(true, .seq_cst);
        // A prompt waiting for its subagents' reports stops waiting.
        state.worker.nudgeWaiter();
        // So does a prompt waiting for the Token Pass answer.
        if (state.token_pass_run) |*check| check.wakeWaiter();
        // A libfx turn keeps its queued steering until it ends, which hands
        // back what never reached the model.
        if (state.cfg.minimalKernel()) session.steering.cancelForUser(&session.cancel_flag);
    }
    cancelPendingOutbound(state, notify_client);
    clearPendingLegacyUrls(state);
}

pub fn cancelAndReapActivePrompt(state: *ServerState) void {
    handleCancel(state, true);
    if (state.active_prompt != null) if (state.cfg.host_fetch_abort) |fetch| fetch.abort();
    reapActivePrompt(state, true);
}

fn handleCloseSession(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
    defer mem_utils.deinitParsed(parsed);
    const requested_id = if (parsed.value == .object)
        if (parsed.value.object.get("sessionId")) |value|
            if (value == .string and value.string.len > 0) value.string else null
        else
            null
    else
        null;
    const session_id = requested_id orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing sessionId",
        });
    const active = if (state.active_session) |*session| session else return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Session is not active",
    });
    if (!std.mem.eql(u8, active.session_id, session_id)) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Session is not active",
        });
    }

    cancelAndReapActivePrompt(state);
    stopSubagentsForSwitch(state);
    closeActiveSession(state) catch |err| {
        debug_trace.logf(
            "session",
            "failed to flush ACP session usage during close session_id={s} err={t}",
            .{ session_id, err },
        );
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to close session cleanly",
        });
    };
    try state.writer.writeResponse(alloc, msg.id, "{}");
}

/// Handles `session/set_config_option`. The `mode` option is modeled in
/// `tests/tla/acp/AcpPermissionModes.tla`, and `fast` and `ultrafast` in
/// `tests/tla/acp/AcpSpeed.tla`.
fn handleSetConfigOption(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer mem_utils.deinitParsed(parsed);

    const root = parsed.value;
    if (root != .object) return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Params must be object" });
    if (!try requireParsedActiveSessionTarget(state, alloc, msg.id, root)) return;

    const config_id = blk: {
        if (root.object.get("configId")) |v| {
            if (v == .string) break :blk v.string;
        }
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing configId" });
    };

    const value = blk: {
        if (root.object.get("value")) |v| {
            if (v == .string) break :blk v.string;
        }
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing value" });
    };
    // A change is checked against the model's capabilities, so it takes the
    // catalog a setup reply did not wait for first. A provider switch loads
    // the catalog it switches to. EOF or a cancel of the request during the
    // wait answers it as cancelled, and nothing changes. A client without
    // `config_option_update` got the catalog with its setup reply. Only a
    // mode change comes while a turn runs (`isModeConfigChange`), when the
    // catalog must not change (`mayRefreshCatalog`), so it loads nothing,
    // and its reply lists the catalog fx has.
    const during_turn = state.active_prompt != null;
    if (state.client_config_option_updates and !during_turn and !std.mem.eql(u8, config_id, "provider")) try refreshModelCatalog(state);

    if (std.mem.eql(u8, config_id, "model")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        session_codec.validateModelPreference(value) catch
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid session model",
            });
        if (comptime !host_target.is_wasm) {
            if (session.provider != .gateway) {
                if (session.provider != .configured) {
                    try refreshModelCatalog(state);
                    if (state.capability_resolver.listedModelId(value) == null) {
                        return state.writer.writeError(alloc, msg.id, .{
                            .code = ErrorCode.invalid_params,
                            .message = "Model is not available for the active provider",
                        });
                    }
                }
                const selected = selectCredentialForProvider(state, session.provider) catch |err|
                    return state.writer.writeError(alloc, msg.id, signInRequiredError(alloc, err, session.provider) orelse return err);
                if (!selected) return state.writer.writeError(alloc, msg.id, missingSignInError(alloc, session.provider));
            }
        }
        // A model change that a PreModelSwitch hook refuses leaves the session on its current model.
        var model_arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena_ref(&model_arena);
        const old_model = try model_arena.allocator().dupe(u8, session.model);
        if (!std.mem.eql(u8, old_model, value)) {
            const decision = modelSwitchDecision(state, model_arena.allocator(), alloc, session, old_model, value);
            prompt_handler.sendSettingsHookNotices(state, alloc, session.session_id, decision.notices);
            if (decision.refusal) |notice| {
                return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
            }
        }
        // A subagent's turn reads the session's model route under this lock, from its own copy.
        const speeds_kept: anyerror!bool = blk: {
            state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
            defer state.subagent_authority_mutex.unlock(io_mod.getIo());
            commitActiveSessionModel(
                alloc,
                session,
                value,
            ) catch |err| {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = if (err == error.InvalidDurableField)
                        ErrorCode.invalid_params
                    else
                        ErrorCode.internal_error,
                    .message = if (err == error.InvalidDurableField)
                        "Invalid session model"
                    else
                        "Failed to persist session model",
                });
            };
            pointWebSearchAtSession(state);
            break :blk dropUnsupportedSpeeds(state, alloc, msg, session);
        };
        // The write succeeded: the model has changed, so the PostModelSwitch hooks hear of it.
        if (!std.mem.eql(u8, old_model, value)) announceModelSwitch(state, alloc, session, old_model, value);
        if (!try speeds_kept) return;
    } else if (std.mem.eql(u8, config_id, "provider")) {
        const parsed_provider = model_provider.parse(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid provider",
            });
        const target = parsed_provider.bind(state.configured_providers) catch
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Unknown or changed configured provider" });
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        if (!target.eql(session.provider)) {
            if (host_target.is_wasm and !hostManagesRoute(state.cfg, target)) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Subscription provider switching is unavailable in this WASM runtime",
                });
            }
            var staged_credential: ?credentials.Credential = if (state.cfg.auth_mode == .host_managed)
                null
            else if (hostManagesRoute(state.cfg, target))
                hostManagedCredential()
            else if (target == .gateway and state.cfg.credential_override != null)
                credentials.Credential{
                    .token = try alloc.dupe(u8, state.cfg.credential_override.?),
                    .source = .ai_gateway_api_key,
                }
            else if (state.cfg.minimalKernel() and target == .gateway)
                return state.writer.writeError(alloc, msg.id, missingSignInError(alloc, target))
            else credential: {
                const prepared = auth_runtime.prepareCredential(
                    alloc,
                    state.cfg.gateway_provider.oauth_transport,
                    state.cfg.secret_store,
                    target,
                    if (target == .gateway) state.gateway_source_preference else null,
                ) catch |err|
                    return state.writer.writeError(alloc, msg.id, signInRequiredError(alloc, err, target) orelse return err);
                break :credential prepared orelse
                    return state.writer.writeError(alloc, msg.id, missingSignInError(alloc, target));
            };
            defer if (staged_credential) |*credential| credential.deinit(alloc);
            if (staged_credential) |credential| if (!model_provider.authorizesCredential(target, credential.source)) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Credential cannot authorize the selected provider",
                });
            };
            const catalog_provider = catalogProviderFor(state, target) orelse
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Selected provider is unavailable in this host",
                });
            const access: credentials.CatalogAccess = if (state.cfg.auth_mode == .host_managed)
                .host_managed
            else
                credentials.catalogAccessForCredentialAndAccount(
                    staged_credential.?.source,
                    staged_credential.?.token,
                    staged_credential.?.gatewayTeam(),
                    staged_credential.?.accountId(),
                );
            // The fetch runs on the reader's thread, so the watch reads the
            // input meanwhile: EOF or a `$/cancel_request` of this request
            // ends it, and the switch changes nothing. Not the session's own
            // cancel flag: provider selection is independent of earlier
            // prompt cancellation.
            var watch = inputWatch(state);
            watch.start();
            defer watch.stop();
            var fetched = try catalog_provider.fetch(alloc, .{
                .access = access,
                .endpoint = state.cfg.gateway_models_path,
                .cancel_flag = &watch.cancelled,
                .view = .picker,
            });
            stopWatchAfterWait(&watch) catch |err| {
                switch (fetched) {
                    .catalog => |*landed| model_catalog.freeModelCatalog(alloc, landed),
                    .failure => {},
                }
                debug_trace.logf("provider", "acp catalog fetch cancelled provider={t}", .{target});
                return err;
            };
            var catalog = switch (fetched) {
                .catalog => |catalog| catalog,
                .failure => |failure| {
                    debug_trace.logf("provider", "acp catalog rejected provider={t} category={t} http_status={d}", .{ target, failure.category, if (failure.http_status) |code| @backingInt(code) else 0 });
                    const message = try catalog_failure_text.reason(alloc, target, failure, .{
                        .surface = .acp,
                        .source = if (state.cfg.auth_mode == .host_managed) .host_managed else staged_credential.?.source,
                    });
                    defer alloc.free(message);
                    return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = message,
                    });
                },
            };
            defer model_catalog.freeModelCatalog(alloc, &catalog);
            if (target != .configured and catalog.items.len == 0) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Provider returned no supported models",
                });
            }
            var settings: config_runtime.Settings = if (state.cfg.minimalKernel()) .{} else try loadMergedSettings(state, alloc, state.workspace_root);
            defer settings.deinit(alloc);
            const saved_model = settings.models.get(target);
            var selected_model = if (target == .configured)
                saved_model orelse return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_request, .message = "Configure a model for the selected provider" })
            else
                catalog.items[0].id;
            if (target != .configured) if (saved_model) |saved| {
                if (model_catalog.findEntry(catalog.items, saved) != null) {
                    selected_model = saved;
                }
            };
            // A subagent's turn copies the session's model route under this lock when it starts,
            // so what the switch frees here is nobody's but the server's.
            state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
            defer state.subagent_authority_mutex.unlock(io_mod.getIo());
            commitActiveSessionProvider(
                alloc,
                session,
                target,
                selected_model,
            ) catch {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.internal_error,
                    .message = "Failed to persist session provider",
                });
            };
            state.capability_resolver.adoptOwnedCatalog(alloc, catalog_provider, access, &catalog);
            supersedeStartupCredential(state);
            clearActiveSessionBinding(state.alloc, session);
            if (staged_credential) |*credential| {
                adoptServerCredential(state, credential);
                // The switch loaded the catalog with this sign-in; when it is
                // the first for the server's provider, the team's Token Pass
                // check starts as well (`adoptFirstSignIn`).
                if (takeAwaitedSignIn(state, target)) |model_source| startTokenPassCheck(state, state.alloc, model_source);
            } else {
                state.credential_source = .host_managed;
                session.credential_source = .host_managed;
                session.api_key = &.{};
                session.account_id = null;
            }
            pointWebSearchAtSession(state);
            if (!try dropUnsupportedSpeeds(state, alloc, msg, session)) return;
        }
    } else if (std.mem.eql(u8, config_id, "mode")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        if (!try selectSessionMode(state, alloc, msg, session, value)) return;
    } else if (std.mem.eql(u8, config_id, "ultrafast")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        const ultrafast = parseConfigBool(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Ultrafast mode must be true or false",
            });
        if (!try speedChangeAllowed(state, alloc, msg, session, .ultrafast_mode, ultrafast)) return;
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        if (!try applyActiveSessionUltrafast(state, alloc, msg, session, ultrafast)) return;
    } else if (std.mem.eql(u8, config_id, "fast")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        const fast = parseConfigBool(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Fast mode must be true or false",
            });
        if (!try speedChangeAllowed(state, alloc, msg, session, .fast_mode, fast)) return;
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        if (!try applyActiveSessionFast(state, alloc, msg, session, fast)) return;
    } else if (std.mem.eql(u8, config_id, "effort")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        const effort = types.ReasoningEffort.parse(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid reasoning effort",
            });
        const config = sessions.effortConfigState(state) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Reasoning effort is unavailable for the active model",
            });
        if (!sessions.effortSupportedBy(config.efforts, effort)) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Reasoning effort is not available for the active model",
            });
        }
        if (!try effortChangeAllowed(state, alloc, msg, session, effort)) return;
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        commitActiveSessionEffort(alloc, session, effort) catch {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Failed to persist session effort",
            });
        };
    } else {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown config option",
        });
    }

    if (!during_turn) try refreshModelCatalogForOptions(state);
    var options: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&options);
    {
        // A turn's thread may adopt a catalog while this mode reply reads it
        // (`tests/tla/acp_eof/CatalogUpdate.tla` ReplyNeverReadsAdoption).
        state.capability_resolver.lockAdoption();
        defer state.capability_resolver.unlockAdoption();
        try sessions.writeConfigOptions(&options.writer, state, sessions.activeConfigChoice(state));
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    try out.writer.writeAll("{\"configOptions\":");
    try out.writer.writeAll(options.writer.buffered());
    try out.writer.writeAll("}");
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
    catalog_update.noteSent(state, options.writer.buffered());
}

/// Loads the catalog when it is due, before a reply that lists its models. A
/// due load whose request cannot connect gives up after
/// `gateway_provider.catalog_connect_wait_ms` and keeps the catalog fx
/// already has (`CapabilityResolver.refreshWithin`), so a dead network does
/// not hold up the reply, or the prompt sent after it, for the 20 to 30
/// seconds its DNS lookup or connect takes to fail. EOF or a cancel of the
/// request gives up the wait the same way: the request has done its work,
/// such as opening a chat, so its reply goes out with the catalog fx has.
pub fn refreshModelCatalogForOptions(state: *ServerState) !void {
    refreshModelCatalog(state) catch |err| switch (err) {
        error.Cancelled => {},
        else => return err,
    };
}

/// `refreshModelCatalogForOptions` for a request that has not done its work
/// yet, such as a `session/set_config_option` that checks its change against
/// the catalog: EOF or a cancel of the request returns `error.Cancelled`, and
/// the request is answered as cancelled.
pub fn refreshModelCatalog(state: *ServerState) !void {
    if (comptime host_target.is_wasm) return;
    if (state.cfg.minimalKernel()) return;
    // The server's catalog loads with its credential.
    try settleStartupCredential(state);
    // Not the session's own cancel flag: restoring the same session can leave
    // it set.
    var watch = inputWatch(state);
    const request = sessionCatalogRequest(state, &watch.cancelled) orelse return;
    std.debug.assert(state.active_prompt == null);
    // A refresh replaces the catalog's entries. A working subagent reads its
    // own copy of the catalog (`ModelRoute` in prompt.zig), so a refresh frees
    // nothing it reads. The refresh is skipped while a subagent works, so that
    // a reload and a model option leave the catalog as it is for the run. It
    // is not run again when the subagent ends: a refresh that was due stays
    // due, and the next call that finds no subagent working makes it. A
    // switch of the provider, which must replace the catalog, does it under
    // `subagent_authority_mutex` in `handleSetConfigOption`.
    if (!mayRefreshCatalog(state)) {
        debug_trace.logf("acp", "event=model_catalog_refresh_skipped session={s} reason=subagents_working", .{request.session_id});
        return;
    }
    if (state.capability_resolver.refreshDue(request.provider, request.input.access)) watch.start();
    defer watch.stop();
    state.capability_resolver.refreshWithin(state.alloc, request.provider, request.input, gateway_provider.catalog_connect_wait_ms) catch |err| switch (err) {
        error.Cancelled => {
            debug_trace.logf("acp", "event=model_catalog_refresh_cancelled session={s}", .{request.session_id});
            return error.Cancelled;
        },
    };
    stopWatchAfterWait(&watch) catch |err| {
        debug_trace.logf("acp", "event=model_catalog_refresh_cancelled session={s} after=load_ended", .{request.session_id});
        return err;
    };
}

/// The active session's catalog request: its provider's catalog and its
/// credential. Null where no catalog lists models: the web core, the minimal
/// kernel, no active session, or a provider without a catalog.
const CatalogRequest = struct {
    session_id: []const u8,
    provider: model_catalog.Provider,
    input: model_catalog.FetchInput,
};

pub fn sessionCatalogRequest(state: *const ServerState, cancel_flag: ?*std.atomic.Value(bool)) ?CatalogRequest {
    if (comptime host_target.is_wasm) return null;
    if (state.cfg.minimalKernel()) return null;
    const active = if (state.active_session) |*session| session else return null;
    const provider = catalogProviderFor(state, active.provider) orelse return null;
    return .{
        .session_id = active.session_id,
        .provider = provider,
        .input = .{
            .access = if (state.cfg.auth_mode == .host_managed)
                .host_managed
            else
                credentials.catalogAccessForCredentialAndAccount(
                    active.credential_source,
                    active.api_key,
                    state.gateway_team,
                    active.account_id,
                ),
            .endpoint = state.cfg.gateway_models_path,
            .cancel_flag = cancel_flag,
        },
    };
}

/// Whether the server's catalog may change now: not while a subagent works,
/// as `refreshModelCatalogForOptions` says.
pub fn mayRefreshCatalog(state: *const ServerState) bool {
    // libfx starts no subagent host, and its build leaves the check out.
    if (!state.cfg.allowsNativeTools()) return true;
    const subagents = state.subagent_host orelse return true;
    return subagents.quiet();
}

fn commitActiveSessionProvider(
    alloc: Allocator,
    session: *ActiveSessionState,
    provider: model_provider.ProviderId,
    model: []const u8,
) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const staged_model = try alloc.dupe(u8, model);
    errdefer alloc.free(staged_model);
    try session.sink.preferenceChosen(alloc, &session.session_rt, sessions.liveSession(session), .{ .provider = .{ .id = provider, .model = model } });
    const changed = !session.provider.eql(provider) or !std.mem.eql(u8, session.model, model);
    alloc.free(session.model);
    session.model = staged_model;
    session.provider = provider;
    session.run_sources.provider = .flag;
    session.run_sources.model = .flag;
    if (changed) session.session_rt.invalidateCacheWarming("provider", true);
}

fn commitActiveSessionModel(
    alloc: Allocator,
    session: *ActiveSessionState,
    value: []const u8,
) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const staged_model = try alloc.dupe(u8, value);
    errdefer alloc.free(staged_model);
    try session.sink.preferenceChosen(alloc, &session.session_rt, sessions.liveSession(session), .{ .model = value });
    const changed = !std.mem.eql(u8, session.model, value);
    alloc.free(session.model);
    session.model = staged_model;
    session.run_sources.model = .flag;
    if (changed) session.session_rt.invalidateCacheWarming("model", false);
}

fn commitActiveSessionEffort(
    alloc: Allocator,
    session: *ActiveSessionState,
    effort: types.ReasoningEffort,
) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    try session.sink.preferenceChosen(alloc, &session.session_rt, sessions.liveSession(session), .{ .effort = effort });
    const changed = !std.mem.eql(u8, session.turn_settings.effort.label(), effort.label());
    session.turn_settings.effort = effort;
    session.run_sources.effort = .flag;
    if (changed) session.session_rt.invalidateCacheWarming("effort", false);
}

fn parseConfigBool(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return null;
}

/// Applies a strict ultrafast-mode transition to the active session. Every
/// enabled request is admitted against its current provider/model capability.
fn applyActiveSessionUltrafast(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    ultrafast: bool,
) !bool {
    if (ultrafast) {
        if (!try requireUltrafastSupport(state, alloc, msg, session)) return false;
        // Fast and Ultrafast are exclusive, as in the CLI.
        if (session.turn_settings.fast_mode and !try storeSessionSpeed(.fast, state, alloc, msg, session, false)) return false;
    }
    return storeSessionSpeed(.ultrafast, state, alloc, msg, session, ultrafast);
}

/// Writes the model's error and returns false when the active model has no Ultrafast lane; true otherwise.
fn requireUltrafastSupport(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
) !bool {
    const bundle = state.cfg.provider_set.select(session.provider);
    const capabilities = state.capability_resolver.available(
        session.model,
        bundle.fallbackModelCapabilities(session.model),
    );
    const rejection = try ultrafastOverrideRejection(alloc, session.provider, capabilities, session.model);
    if (rejection) |message| {
        defer alloc.free(message);
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
            .data = .{
                .code = "LIBFX_MODEL_UNSUPPORTED_ULTRAFAST",
                .model = session.model,
                .capability = "ultrafast",
            },
        });
        return false;
    }
    return true;
}

/// Saves the session's fast or ultrafast preference without admission checks.
/// Returns false after writing the error response.
fn storeSessionSpeed(
    comptime lane: enum { fast, ultrafast },
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    enabled: bool,
) !bool {
    if (state.cfg.minimalKernel() and !session.sink.keeps(.preferences) and !session.sink.keeps(.whole_session)) {
        switch (lane) {
            .fast => session.turn_settings.fast_mode = enabled,
            .ultrafast => session.turn_settings.ultrafast_mode = enabled,
        }
        return true;
    }
    (switch (lane) {
        .fast => commitActiveSessionFast(alloc, session, enabled),
        .ultrafast => commitActiveSessionUltrafast(alloc, session, enabled),
    }) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = switch (lane) {
                .fast => "Failed to persist session fast preference",
                .ultrafast => "Failed to persist session ultrafast preference",
            },
        });
        return false;
    };
    return true;
}

/// Applies a Fast-mode transition to the active session, mirroring the CLI's
/// `/fast`: enabling requires the model's Fast lane and turns Ultrafast off;
/// disabling always succeeds. Returns false after writing the error response.
fn applyActiveSessionFast(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    fast: bool,
) !bool {
    if (fast) {
        if (!try requireFastSupport(state, alloc, msg, session)) return false;
        if (session.turn_settings.ultrafast_mode and !try storeSessionSpeed(.ultrafast, state, alloc, msg, session, false)) return false;
    }
    return storeSessionSpeed(.fast, state, alloc, msg, session, fast);
}

/// Writes the model's error and returns false when the active model has no Fast lane; true otherwise.
fn requireFastSupport(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
) !bool {
    if (activeSessionCapabilities(state, session).supports_fast_mode) return true;
    const message = try alloc.print("Fast mode is not available for model \"{s}\"", .{session.model});
    defer alloc.free(message);
    try state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = message,
        .data = .{
            .code = "LIBFX_MODEL_UNSUPPORTED_FAST",
            .model = session.model,
            .capability = "fast",
        },
    });
    return false;
}

fn commitActiveSessionFast(alloc: Allocator, session: *ActiveSessionState, fast: bool) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    try session.sink.preferenceChosen(alloc, &session.session_rt, sessions.liveSession(session), .{ .fast_mode = fast });
    const changed = session.turn_settings.fast_mode != fast;
    session.turn_settings.fast_mode = fast;
    session.run_sources.fast_mode = .flag;
    if (changed) session.session_rt.invalidateCacheWarming("fast", false);
}

fn activeSessionCapabilities(state: *ServerState, session: *const ActiveSessionState) model_capabilities.Capabilities {
    const bundle = state.cfg.provider_set.select(session.provider);
    return state.capability_resolver.available(session.model, bundle.fallbackModelCapabilities(session.model));
}

const SessionSpeed = struct {
    fast: bool,
    ultrafast: bool,
};

/// Pure policy: the lanes a session keeps after switching to `model` with
/// `capabilities` under `provider`. Ultrafast follows `model_capabilities.ultrafastSupported`.
fn speedSupportedBy(
    speed: SessionSpeed,
    provider: model_provider.ProviderId,
    model: []const u8,
    capabilities: model_capabilities.Capabilities,
) SessionSpeed {
    return .{
        .fast = speed.fast and capabilities.supports_fast_mode,
        .ultrafast = speed.ultrafast and model_capabilities.ultrafastSupported(capabilities, provider, model),
    };
}

test "speedSupportedBy keeps only the lanes the new model offers" {
    const both = model_capabilities.Capabilities{ .supports_fast_mode = true, .supports_ultrafast_mode = true };
    const fast_only = model_capabilities.Capabilities{ .supports_fast_mode = true };
    const plain = model_capabilities.Capabilities{};
    const on: SessionSpeed = .{ .fast = true, .ultrafast = true };

    const model = "openai/gpt-6-astra";
    try std.testing.expectEqual(on, speedSupportedBy(on, .gateway, model, both));
    try std.testing.expectEqual(SessionSpeed{ .fast = true, .ultrafast = false }, speedSupportedBy(on, .gateway, model, fast_only));
    try std.testing.expectEqual(SessionSpeed{ .fast = false, .ultrafast = false }, speedSupportedBy(on, .gateway, model, plain));
    try std.testing.expectEqual(SessionSpeed{ .fast = true, .ultrafast = false }, speedSupportedBy(on, .codex, model, both));
    // A catalog entry with the tier off the `openai/` route keeps Fast but not Ultrafast.
    try std.testing.expectEqual(SessionSpeed{ .fast = true, .ultrafast = false }, speedSupportedBy(on, .gateway, "partner/gpt-6-astra", both));
    const standard: SessionSpeed = .{ .fast = false, .ultrafast = false };
    try std.testing.expectEqual(standard, speedSupportedBy(standard, .gateway, model, both));
}

/// After a model or provider switch, turns off any lane the new model lacks,
/// like the CLI model picker. A hidden lane would otherwise stay on: Ultrafast
/// would fail the next prompt and Fast would return on a later switch back.
/// Returns false after writing the error response.
fn dropUnsupportedSpeeds(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
) !bool {
    // The model switch's PreModelSwitch check already decided this change, so it asks no ConfigChange of its own.
    const kept = speedSupportedBy(
        .{ .fast = session.turn_settings.fast_mode, .ultrafast = session.turn_settings.ultrafast_mode },
        session.provider,
        session.model,
        activeSessionCapabilities(state, session),
    );
    if (session.turn_settings.ultrafast_mode and !kept.ultrafast) {
        debug_trace.logf("acp", "ultrafast mode turned off: model={s} does not offer it", .{session.model});
        if (!try storeSessionSpeed(.ultrafast, state, alloc, msg, session, false)) return false;
    }
    if (session.turn_settings.fast_mode and !kept.fast) {
        debug_trace.logf("acp", "fast mode turned off: model={s} does not offer it", .{session.model});
        if (!try storeSessionSpeed(.fast, state, alloc, msg, session, false)) return false;
    }
    return true;
}

test "ACP ultrafast disable applies to volatile SDK sessions without a durable store" {
    var state = ServerState{
        .alloc = std.testing.allocator,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
        .configured_ultrafast_mode = true,
        .process_ultrafast_override = true,
    };
    state.cfg.minimal_kernel = true;
    var active: ActiveSessionState = undefined;
    active.sink = .none;
    active.turn_settings.ultrafast_mode = true;
    var msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "session/set_config_option" };
    try std.testing.expect(try applyActiveSessionUltrafast(&state, std.testing.allocator, &msg, &active, false));
    try std.testing.expect(!active.turn_settings.ultrafast_mode);
    try std.testing.expect(state.configured_ultrafast_mode);
    try std.testing.expectEqual(@as(?bool, true), state.process_ultrafast_override);
}

test "ACP Fast and Ultrafast changes send the TUI's ConfigChange fields" {
    const fast_on = speedHookFields(.fast_mode, true);
    try std.testing.expectEqualStrings("settings", fast_on.source);
    try std.testing.expectEqualStrings("fast_mode", fast_on.key);
    try std.testing.expectEqualStrings("off", fast_on.old_value);
    try std.testing.expectEqualStrings("on", fast_on.new_value);

    const ultrafast_off = speedHookFields(.ultrafast_mode, false);
    try std.testing.expectEqualStrings("settings", ultrafast_off.source);
    try std.testing.expectEqualStrings("ultrafast_mode", ultrafast_off.key);
    try std.testing.expectEqualStrings("on", ultrafast_off.old_value);
    try std.testing.expectEqualStrings("off", ultrafast_off.new_value);
}

test "ACP effort changes send the TUI's ConfigChange fields" {
    const fields = effortHookFields("auto", "high");
    try std.testing.expectEqualStrings("effort", fields.source);
    try std.testing.expectEqualStrings("effort", fields.key);
    try std.testing.expectEqualStrings("auto", fields.old_value);
    try std.testing.expectEqualStrings("high", fields.new_value);
}

pub fn commitActiveSessionUltrafast(
    alloc: Allocator,
    session: *ActiveSessionState,
    ultrafast: bool,
) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    try session.sink.preferenceChosen(alloc, &session.session_rt, sessions.liveSession(session), .{ .ultrafast_mode = ultrafast });
    const changed = session.turn_settings.ultrafast_mode != ultrafast;
    session.turn_settings.ultrafast_mode = ultrafast;
    session.run_sources.ultrafast_mode = .flag;
    if (changed) session.session_rt.invalidateCacheWarming("ultrafast", false);
}

/// Handles the older `session/set_mode`, modeled with the `mode` option in
/// `tests/tla/acp/AcpPermissionModes.tla`.
fn handleSetMode(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer mem_utils.deinitParsed(parsed);

    if (!try requireParsedActiveSessionTarget(state, alloc, msg.id, parsed.value)) return;

    const mode_id = modeId: {
        if (parsed.value != .object) break :modeId null;
        const value = parsed.value.object.get("modeId") orelse break :modeId null;
        break :modeId if (value == .string) value.string else null;
    } orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing modeId",
    });
    const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "No active session",
    });
    if (!try selectSessionMode(state, alloc, msg, session, mode_id)) return;

    try state.writer.writeResponse(alloc, msg.id, "null");
}

/// Switches the session to a registered mode. Returns null and leaves the
/// session unchanged when `id` is not registered.
pub fn applySessionMode(registry: mode_registry.Registry, session: *ActiveSessionState, id: []const u8) ?*const mode_registry.ModeSpec {
    const mode = registry.lookup(id) orelse return null;
    session.mode = mode.id;
    session.permission_mode = mode.permission_mode;
    return mode;
}

/// The lifecycle for a setting or model change on `session`, built the way a turn builds its own.
pub fn connectionLifecycle(state: *ServerState, session: *ActiveSessionState, alloc: Allocator) runtime_lifecycle.LifecycleContext {
    return .{
        .view = state.lifecycle_view,
        .scope = .{
            .kind = .acp,
            .workspace_root = session.workspace_root,
            .session_id = session.session_id,
        },
        .outcome_allocator = alloc,
        .user_hooks = state.hooksRuntime(),
        .trust_required = true,
        .libfx = state.cfg.minimalKernel(),
    };
}

/// What the PreModelSwitch hooks decided for a model change on this connection, with their notices.
/// Both live in `arena`. Wasm runs no hooks.
fn modelSwitchDecision(
    state: *ServerState,
    arena: Allocator,
    alloc: Allocator,
    session: *ActiveSessionState,
    old_model: []const u8,
    new_model: []const u8,
) runtime_user_hooks.ChangeDecision {
    if (comptime host_target.is_wasm) return .{};
    return runtime_user_hooks.preModelSwitch(connectionLifecycle(state, session, alloc), arena, old_model, new_model);
}

/// Tells the PostModelSwitch hooks that a model change on this connection was made.
fn announceModelSwitch(state: *ServerState, alloc: Allocator, session: *ActiveSessionState, old_model: []const u8, new_model: []const u8) void {
    if (comptime host_target.is_wasm) return;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const notices = runtime_user_hooks.postModelSwitch(connectionLifecycle(state, session, alloc), arena_state.allocator(), old_model, new_model);
    prompt_handler.sendSettingsHookNotices(state, alloc, session.session_id, notices);
}

/// What the ConfigChange hooks decided for a permission-mode change on this connection, with their
/// notices. Both live in `arena`. Wasm runs no hooks.
fn permissionModeDecision(
    state: *ServerState,
    arena: Allocator,
    alloc: Allocator,
    session: *ActiveSessionState,
    old: types.PermissionMode,
    new: types.PermissionMode,
) runtime_user_hooks.ChangeDecision {
    if (comptime host_target.is_wasm) return .{};
    return runtime_user_hooks.configChange(
        connectionLifecycle(state, session, alloc),
        arena,
        "permissions",
        "permission_mode",
        permissions.permissionModeLabel(old),
        permissions.permissionModeLabel(new),
    );
}

/// The ConfigChange fields of one setting change, as the hook receives them.
const SettingHookFields = struct {
    source: []const u8,
    key: []const u8,
    old_value: []const u8,
    new_value: []const u8,
};

/// The ConfigChange fields of a Fast or Ultrafast change, the same ones the TUI sends: the
/// `setting_change.onOffSettingChange`, with the setting's enum name as the key.
fn speedHookFields(setting: settings_catalog.SettingId, enabled: bool) SettingHookFields {
    const change = setting_change.onOffSettingChange(setting, enabled);
    return .{
        .source = change.source,
        .key = @tagName(change.setting),
        .old_value = change.old_value,
        .new_value = change.new_value,
    };
}

/// What the ConfigChange hooks decided for a setting change on this connection, with their notices.
/// Both live in `arena`. Wasm runs no hooks.
fn settingChangeDecision(
    state: *ServerState,
    arena: Allocator,
    alloc: Allocator,
    session: *ActiveSessionState,
    fields: SettingHookFields,
) runtime_user_hooks.ChangeDecision {
    if (comptime host_target.is_wasm) return .{};
    return runtime_user_hooks.configChange(
        connectionLifecycle(state, session, alloc),
        arena,
        fields.source,
        fields.key,
        fields.old_value,
        fields.new_value,
    );
}

fn speedValue(session: *const ActiveSessionState, setting: settings_catalog.SettingId) bool {
    return switch (setting) {
        .fast_mode => session.turn_settings.fast_mode,
        .ultrafast_mode => session.turn_settings.ultrafast_mode,
        else => unreachable,
    };
}

/// Asks the ConfigChange hooks before a Fast or Ultrafast change, as the TUI does. A value the
/// session already has asks nothing. Turning a lane on first needs the model's support, as in the
/// TUI. Writes the refusal and returns false when a hook refused the change, which then stays as it
/// was. The hook runs outside the authority mutex, so a slow hook never holds it.
fn speedChangeAllowed(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    setting: settings_catalog.SettingId,
    enabled: bool,
) !bool {
    const current = blk: {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk speedValue(session, setting);
    };
    if (enabled == current) return true;
    if (enabled and !try speedSupported(state, alloc, msg, session, setting)) return false;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const decision = settingChangeDecision(state, arena_state.allocator(), alloc, session, speedHookFields(setting, enabled));
    prompt_handler.sendSettingsHookNotices(state, alloc, session.session_id, decision.notices);
    if (decision.refusal) |notice| {
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
        return false;
    }
    return true;
}

/// Whether the active model can turn the lane on. Writes the model's error and returns false when not.
fn speedSupported(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    setting: settings_catalog.SettingId,
) !bool {
    return switch (setting) {
        .fast_mode => requireFastSupport(state, alloc, msg, session),
        .ultrafast_mode => requireUltrafastSupport(state, alloc, msg, session),
        else => unreachable,
    };
}

/// The ConfigChange fields of an effort change, the same ones the TUI sends: source "effort", the
/// setting's enum name as the key, and the labels of the old and new effort.
fn effortHookFields(old_label: []const u8, new_label: []const u8) SettingHookFields {
    return .{
        .source = settings_catalog.effort_change_source,
        .key = @tagName(settings_catalog.SettingId.effort),
        .old_value = old_label,
        .new_value = new_label,
    };
}

/// Asks the ConfigChange hooks before an effort change, as the TUI does. An effort with the same label
/// as the session's asks nothing. The model's support check runs first, as in the TUI. Writes the
/// refusal and returns false when a hook refused the change, which then stays as it was. Like
/// speedChangeAllowed, the value is read under the authority mutex, and the hook runs outside it.
fn effortChangeAllowed(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    effort: types.ReasoningEffort,
) !bool {
    const current = blk: {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk session.turn_settings.effort;
    };
    if (std.mem.eql(u8, effort.label(), current.label())) return true;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const decision = settingChangeDecision(
        state,
        arena_state.allocator(),
        alloc,
        session,
        effortHookFields(current.label(), effort.label()),
    );
    prompt_handler.sendSettingsHookNotices(state, alloc, session.session_id, decision.notices);
    if (decision.refusal) |notice| {
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
        return false;
    }
    return true;
}

/// Applies a client's mode choice to the active session and saves it as the
/// profile's permission mode, like the CLI's /permissions. Writes an error
/// and returns false for a mode the registry does not list.
fn selectSessionMode(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    id: []const u8,
) !bool {
    // Naming the mode changes nothing, so an unknown or refused mode leaves the session as it was.
    const spec = state.cfg.mode_registry.lookup(id) orelse {
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Unknown mode" });
        return false;
    };
    // The hook runs outside the authority mutex, so a slow hook never holds it.
    const current = blk: {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk session.permission_mode;
    };
    if (spec.permission_mode != current) {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena_ref(&arena_state);
        const decision = permissionModeDecision(state, arena_state.allocator(), alloc, session, current, spec.permission_mode);
        prompt_handler.sendSettingsHookNotices(state, alloc, session.session_id, decision.notices);
        if (decision.refusal) |notice| {
            try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
            return false;
        }
    }
    const applied = blk: {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk applySessionMode(state.cfg.mode_registry, session, id);
    };
    const mode = applied orelse {
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Unknown mode" });
        return false;
    };
    saveSessionPermissionMode(state, alloc, mode.permission_mode);
    return true;
}

/// Saves a chosen permission mode to the profile so new sessions, here and
/// in other fx processes, start in it. Hosts without a profile keep it for
/// this process only.
fn saveSessionPermissionMode(state: *ServerState, alloc: Allocator, mode: types.PermissionMode) void {
    state.permission_mode = mode;
    if (comptime !host_target.is_wasm) {
        if (state.cfg.minimalKernel()) return;
        const label = permissions.permissionModeLabel(mode);
        const home = state.cfg.home_override orelse io_mod.homeDir() orelse {
            debug_trace.logf("acp", "permission_mode_save_failed mode={s} err=HomeNotSet", .{label});
            return;
        };
        var attempt = config_runtime.attemptUserPreferencesInHome(alloc, home, .{ .permission_mode = mode });
        defer attempt.deinit(alloc);
        switch (attempt) {
            .outcome => |outcome| debug_trace.logf("acp", "permission_mode_saved mode={s} outcome={s}", .{ label, @tagName(outcome) }),
            .failure => |failure| debug_trace.logf("acp", "permission_mode_save_failed mode={s} err={t}", .{ label, failure.err }),
        }
    }
}

/// The mode a session starts in and the permission mode it enforces.
const StartingMode = struct {
    id: []const u8,
    permission_mode: types.PermissionMode,
};

/// Reads the saved permission mode as it is now, so a running process
/// follows a mode another fx process saved, and returns the registered mode
/// that applies it, or the default mode when none does.
pub fn loadStartingMode(state: *ServerState, alloc: Allocator) StartingMode {
    if (comptime !host_target.is_wasm) {
        if (!state.cfg.minimalKernel() and state.workspace_root.len > 0) {
            if (startup_state.loadSavedPermissionMode(alloc, state.cfg.home_override, state.workspace_root)) |saved| {
                state.permission_mode = saved;
            } else |err| {
                debug_trace.logf("acp", "permission_mode_reload_failed kept={s} err={t}", .{
                    permissions.permissionModeLabel(state.permission_mode),
                    err,
                });
            }
        }
    }
    // `fx acp --permission-mode` beats the saved mode, as FX_PERMISSION_MODE does.
    if (state.cfg.permission_override) |mode| state.permission_mode = mode;
    return .{
        .id = state.cfg.mode_registry.startingModeId(state.permission_mode),
        .permission_mode = state.permission_mode,
    };
}

test "applySessionMode uses registered mode policy and ignores unknown modes" {
    const mode_specs = [_]mode_registry.ModeSpec{
        .{ .id = "inspect", .name = "Inspect", .permission_mode = .ask },
        .{ .id = "apply", .name = "Apply", .permission_mode = .auto },
    };
    const registry = mode_registry.Registry{
        .default_mode_id = "inspect",
        .modes = mode_specs[0..],
    };
    var session = ActiveSessionState{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = registry.default_mode_id,
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .turn_settings = .{ .max_tool_result_bytes = 0 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
        .cancel_flag = std.atomic.Value(bool).init(false),
    };

    try std.testing.expectEqualStrings("apply", applySessionMode(registry, &session, "apply").?.id);
    try std.testing.expectEqualStrings("apply", session.mode);
    try std.testing.expectEqual(types.PermissionMode.auto, session.permission_mode);

    _ = applySessionMode(registry, &session, "inspect");
    try std.testing.expectEqualStrings("inspect", session.mode);
    try std.testing.expectEqual(types.PermissionMode.ask, session.permission_mode);

    try std.testing.expect(applySessionMode(registry, &session, "unknown") == null);
    try std.testing.expectEqualStrings("inspect", session.mode);
    try std.testing.expectEqual(types.PermissionMode.ask, session.permission_mode);

    _ = applySessionMode(registry, &session, "apply");
    try std.testing.expectEqual(types.PermissionMode.auto, session.permission_mode);
    _ = applySessionMode(registry, &session, "inspect");
    try std.testing.expectEqual(types.PermissionMode.ask, session.permission_mode);
}

test "ACP notifications with absent id are not response targets" {
    const alloc = std.testing.allocator;
    var notification = try jsonrpc.parseMessage(
        alloc,
        "{\"jsonrpc\":\"2.0\",\"method\":\"unknown/notification\",\"params\":{}}",
    );
    defer jsonrpc.freeMessage(alloc, &notification);
    try std.testing.expect(!shouldRespondToMessage(&notification));

    var null_id_request = try jsonrpc.parseMessage(
        alloc,
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"unknown/request\",\"params\":{}}",
    );
    defer jsonrpc.freeMessage(alloc, &null_id_request);
    try std.testing.expect(shouldRespondToMessage(&null_id_request));
}

test "ACP method parser classifies request dispatch methods" {
    try std.testing.expectEqual(AcpMethod.initialize, AcpMethod.parse("initialize"));
    try std.testing.expectEqual(AcpMethod.session_cancel, AcpMethod.parse("session/cancel"));
    try std.testing.expectEqual(AcpMethod.session_new, AcpMethod.parse("session/new"));
    try std.testing.expectEqual(AcpMethod.session_load, AcpMethod.parse("session/load"));
    try std.testing.expectEqual(AcpMethod.session_resume, AcpMethod.parse("session/resume"));
    try std.testing.expectEqual(AcpMethod.session_close, AcpMethod.parse("session/close"));
    try std.testing.expectEqual(AcpMethod.session_list, AcpMethod.parse("session/list"));
    try std.testing.expectEqual(AcpMethod.session_prompt, AcpMethod.parse("session/prompt"));
    try std.testing.expectEqual(AcpMethod.session_set_config_option, AcpMethod.parse("session/set_config_option"));
    try std.testing.expectEqual(AcpMethod.session_set_mode, AcpMethod.parse("session/set_mode"));
    try std.testing.expectEqual(AcpMethod.libfx_checkpoint, AcpMethod.parse("libfx/checkpoint"));
    try std.testing.expectEqual(AcpMethod.libfx_restore, AcpMethod.parse("libfx/restore"));
    try std.testing.expectEqual(AcpMethod.libfx_new, AcpMethod.parse("libfx/new"));
    try std.testing.expectEqual(AcpMethod.libfx_steer, AcpMethod.parse("libfx/steer"));
    try std.testing.expectEqual(AcpMethod.libfx_handoff, AcpMethod.parse("libfx/handoff"));
    try std.testing.expectEqual(AcpMethod.libfx_yield, AcpMethod.parse("libfx/yield"));
    try std.testing.expectEqual(AcpMethod.unknown, AcpMethod.parse("workspace/unknown"));
    try std.testing.expect(AcpMethod.libfx_checkpoint.isLibfx());
    try std.testing.expect(AcpMethod.libfx_restore.isLibfx());
    try std.testing.expect(AcpMethod.libfx_new.isLibfx());
    try std.testing.expect(AcpMethod.libfx_steer.isLibfx());
    try std.testing.expect(AcpMethod.libfx_handoff.isLibfx());
    try std.testing.expect(!AcpMethod.libfx_handoff.waitsForActivePrompt());
    try std.testing.expect(AcpMethod.libfx_yield.isLibfx());
    try std.testing.expect(!AcpMethod.libfx_yield.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.session_new.isLibfx());
}

test "ACP prompt gate policy keeps lifecycle interruption responsive" {
    try std.testing.expect(!AcpMethod.initialize.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.session_cancel.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.session_new.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.session_load.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.session_resume.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.session_close.waitsForActivePrompt());
    try std.testing.expect(AcpMethod.session_list.waitsForActivePrompt());
    try std.testing.expect(AcpMethod.session_prompt.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.initialize.waitsForActivePrompt());
    try std.testing.expect(AcpMethod.authenticate.waitsForActivePrompt());
    try std.testing.expect(AcpMethod.session_set_config_option.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.session_set_mode.waitsForActivePrompt());
    try std.testing.expect(!AcpMethod.libfx_steer.waitsForActivePrompt());
    try std.testing.expect(AcpMethod.unknown.waitsForActivePrompt());
}

test "ACP initialize request reads the client's terminal auth support" {
    const alloc = std.testing.allocator;
    const modern = try parseInitializeRequest(alloc, "{\"protocolVersion\":1,\"clientCapabilities\":{\"auth\":{\"terminal\":true}}}", false);
    try std.testing.expect(modern.client_terminal_auth);
    const legacy = try parseInitializeRequest(alloc, "{\"protocolVersion\":1,\"clientCapabilities\":{\"_meta\":{\"terminal-auth\":true}}}", false);
    try std.testing.expect(legacy.client_terminal_auth);
    // `terminal` alone says the client hosts terminal/* methods, not that it
    // runs a terminal sign-in.
    const terminal_only = try parseInitializeRequest(alloc, "{\"protocolVersion\":1,\"clientCapabilities\":{\"terminal\":true}}", false);
    try std.testing.expect(!terminal_only.client_terminal_auth);
}

test "ACP initialize request validation requires a uint16 protocol version" {
    const alloc = std.testing.allocator;
    _ = try parseInitializeRequest(
        alloc,
        "{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":true},\"terminal\":true}}",
        false,
    );

    _ = try parseInitializeRequest(alloc, "{\"protocolVersion\":0}", false);
    _ = try parseInitializeRequest(alloc, "{\"protocolVersion\":2}", false);
    _ = try parseInitializeRequest(alloc, "{\"protocolVersion\":65535}", false);

    const cases = [_]struct {
        params: ?[]const u8,
        expected: anyerror,
    }{
        .{ .params = null, .expected = error.InvalidInitializeParams },
        .{ .params = "{}", .expected = error.InvalidInitializeParams },
        .{ .params = "[]", .expected = error.InvalidInitializeParams },
        .{ .params = "{\"protocolVersion\":\"one\"}", .expected = error.InvalidInitializeParams },
        .{ .params = "{\"protocolVersion\":-1}", .expected = error.InvalidInitializeParams },
        .{ .params = "{\"protocolVersion\":70000}", .expected = error.InvalidInitializeParams },
    };
    for (cases) |case| {
        try std.testing.expectError(
            case.expected,
            parseInitializeRequest(alloc, case.params, false),
        );
    }
}

test "ACP initialize params return OutOfMemory when the parse runs out of memory, and bad JSON stays invalid" {
    var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = 0 };
    try std.testing.expectError(
        error.OutOfMemory,
        parseInitializeRequest(once.allocator(), "{\"protocolVersion\":1}", false),
    );
    try std.testing.expect(once.induced);
    try std.testing.expectError(
        error.InvalidInitializeParams,
        parseInitializeRequest(std.testing.allocator, "{", false),
    );
}

test "initialize sent again after a cancel in its catalog wait frees what the first try set and the sign-in before it" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    // The catalog's first load holds until the test lets it go, so the first
    // `initialize`, which waits for it, ends only by the end of the input.
    const HeldCatalog = struct {
        released: std.Io.Event = .unset,

        fn fetch(raw: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.released.waitUncancelable(io_mod.getIo());
            return .{ .failure = .{ .category = .transport } };
        }
    };
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    // The client's input, a pipe that ends before the first try.
    const Input = struct {
        fds: [2]std.posix.fd_t,

        fn read(raw: ?*anyopaque, destination: []u8) usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return std.posix.read(self.fds[0], destination) catch 0;
        }
    };
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    const home_path = try io_mod.dirRealpathAlloc(alloc, home.dir, ".");
    defer alloc.free(home_path);
    // A rule, a provider order, and a review model in the profile's settings,
    // so each try reads all three.
    try home.dir.createDirPath(io, ".fx");
    try home.dir.writeFile(io, .{
        .sub_path = ".fx/settings.json",
        .data = "{\"permission\":{\"bash\":{\"rm -rf *\":\"deny\"}},\"provider_order\":[\"azure\"],\"review_model\":\"openai/test-review-model\"}",
    });
    // A directory beside the workspace, so each try sets workspace access.
    var extra = std.testing.tmpDir(.{});
    defer extra.cleanup();
    const extra_path = try io_mod.dirRealpathAlloc(alloc, extra.dir, ".");
    defer alloc.free(extra_path);
    var input: Input = .{ .fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) };
    defer _ = std.c.close(input.fds[0]);
    _ = std.c.close(input.fds[1]);
    var reader = jsonrpc.Reader.initCallback(&input, Input.read);
    defer reader.deinit();
    reader.fd = input.fds[0];
    var catalog: HeldCatalog = .{};

    var cfg = prompt_handler.testServerConfig();
    cfg.home_override = home_path;
    cfg.workspace_root_override = home_path;
    cfg.additional_directories = &.{extra_path};
    cfg.auth_mode = .host_managed;
    // `--fast` reads the catalog, so `initialize` waits for its first load.
    cfg.fast_override = true;
    cfg.provider_set.gateway.model_catalog = .{ .context = &catalog, .fetch_fn = HeldCatalog.fetch, .reports_connection = true };
    var state = ServerState{
        .alloc = alloc,
        .cfg = cfg,
        .writer = jsonrpc.Writer.initCallback(null, Discard.write),
        .input_reader = &reader,
    };
    // `std.testing.allocator` reports what the first try set and the second
    // did not free, and the sign-in before it that the first did not free.
    defer state.deinit();
    defer catalog.released.set(io);
    // A sign-in from before, which the host-managed path replaces.
    state.api_key = try alloc.dupe(u8, "prior-api-key");
    state.account_id = try alloc.dupe(u8, "prior-account");
    state.gateway_team = try alloc.dupe(u8, "prior-team");
    var msg = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    defer jsonrpc.freeMessage(alloc, &msg);
    state.handled_request = &msg;
    defer state.handled_request = null;

    try std.testing.expectError(error.Cancelled, handleInitialize(&state, alloc, &msg));
    try std.testing.expect(!state.initialized);
    // The first try changed the state before its wait.
    try std.testing.expect(state.workspace_root.len > 0);
    try std.testing.expect(state.selected_model.len > 0);
    try std.testing.expect(state.configured_model.len > 0);
    try std.testing.expect(state.workspace_access.entries.len > 0);
    try std.testing.expect(state.permission_rules.rules.len > 0);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"azure"}), state.turn_settings.provider_order);
    try std.testing.expectEqualStrings("openai/test-review-model", state.turn_settings.review_model);
    try std.testing.expectEqual(@as(usize, 0), state.api_key.len);
    try std.testing.expect(state.account_id == null);
    try std.testing.expect(state.gateway_team == null);

    // The client sends `initialize` again, after the load ended.
    catalog.released.set(io);
    handleInitialize(&state, alloc, &msg) catch |err| try std.testing.expectEqual(error.Cancelled, err);
}

test "ACP initialize reads configOptionUpdates as listed only for true under clientCapabilities._meta.fx" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { capabilities: []const u8, listed: bool }{
        .{ .capabilities = "{\"_meta\":{\"fx\":{\"configOptionUpdates\":true}}}", .listed = true },
        .{ .capabilities = "{\"_meta\":{\"fx\":{\"configOptionUpdates\":false}}}", .listed = false },
        .{ .capabilities = "{\"_meta\":{\"fx\":{\"configOptionUpdates\":\"true\"}}}", .listed = false },
        .{ .capabilities = "{\"_meta\":{\"fx\":{}}}", .listed = false },
        .{ .capabilities = "{\"_meta\":{\"configOptionUpdates\":true}}", .listed = false },
        .{ .capabilities = "{\"configOptionUpdates\":true}", .listed = false },
        .{ .capabilities = "{}", .listed = false },
    };
    for (cases) |case| {
        const params = try alloc.print("{{\"protocolVersion\":1,\"clientCapabilities\":{s}}}", .{case.capabilities});
        defer alloc.free(params);
        var request = try parseInitializeRequest(alloc, params, false);
        defer request.deinit(alloc);
        std.testing.expectEqual(case.listed, request.client_config_option_updates) catch |err| {
            std.debug.print("capabilities: {s}\n", .{case.capabilities});
            return err;
        };
    }
    // Params with no capabilities at all.
    var bare = try parseInitializeRequest(alloc, "{\"protocolVersion\":1}", false);
    defer bare.deinit(alloc);
    try std.testing.expect(!bare.client_config_option_updates);
}

test "ACP initialize reads the fx login from the Keychain once, and every later read still reaches it" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const oauth_session = @import("../core/auth/oauth_session.zig");
    const alloc = std.testing.allocator;
    const FailingCatalog = struct {
        fn fetch(_: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            return .{ .failure = .{ .category = .transport } };
        }
    };
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    var home: @import("../core/auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    const login = "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"keychain-access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000," ++
        "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_fixture\"}";
    var keychain: oauth_session.FakeOAuthKeychain = .{ .alloc = alloc };
    defer keychain.deinit();
    keychain.install();
    try oauth_session.seedLoginForTest(alloc, &keychain, login);
    defer oauth_session.FakeOAuthKeychain.uninstall();
    defer @import("../core/gateway/token_pass_team.zig").clear();

    // The run's own startup: the profile in HOME, the sign-in in the Keychain.
    var cfg = prompt_handler.testServerConfig();
    cfg.provider_set.gateway.model_catalog = .{ .context = null, .fetch_fn = FailingCatalog.fetch, .reports_connection = true };
    cfg.provider_set.gateway.credits = gateway_provider.unavailable_credits_provider;
    var state = ServerState{
        .alloc = alloc,
        .cfg = cfg,
        .writer = jsonrpc.Writer.initCallback(null, Discard.write),
    };
    defer state.deinit();
    var msg = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    defer jsonrpc.freeMessage(alloc, &msg);
    state.handled_request = &msg;
    defer state.handled_request = null;

    try handleInitialize(&state, alloc, &msg);
    try std.testing.expect(state.initialized);
    // The first use takes the read `initialize` started.
    try settleStartupCredential(&state);
    try std.testing.expectEqualStrings("keychain-access", state.api_key);
    try std.testing.expectEqual(@as(usize, 1), keychain.load_calls);

    const transport = state.cfg.gateway_provider.oauth_transport;
    // A later preparation, such as a provider switch's, reads it again.
    var later = (try auth_runtime.prepareCredential(alloc, transport, state.cfg.secret_store, .gateway, null)).?;
    later.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), keychain.load_calls);

    // So does the retry after the gateway rejected the token.
    try std.testing.expect(try auth_runtime.refreshCredentialForAccount(transport, alloc, .fx_login, .stored, null, "keychain-access") == null);
    try std.testing.expectEqual(@as(usize, 3), keychain.load_calls);

    // A login that fx writes is what the next read finds.
    var next = try oauth_session.parse(alloc, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"next-access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000," ++
        "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_fixture\"}");
    defer next.deinit(alloc);
    try oauth_session.saveNewSession(alloc, next);
    const reads_before_login_read = keychain.load_calls;
    var after_login = (try auth_runtime.prepareCredential(alloc, transport, state.cfg.secret_store, .gateway, null)).?;
    defer after_login.deinit(alloc);
    try std.testing.expectEqualStrings("next-access", after_login.token);
    try std.testing.expectEqual(reads_before_login_read + 1, keychain.load_calls);

    // After a logout deletes it, the next read finds none.
    var logout = (try oauth_session.beginExistingMutation(alloc)).?;
    _ = try logout.delete(alloc);
    logout.deinit();
    const reads_before_logout_read = keychain.load_calls;
    try std.testing.expect(try auth_runtime.prepareCredential(alloc, transport, state.cfg.secret_store, .gateway, null) == null);
    // The login store's index answers that no login is left, so the read
    // asks the Keychain nothing.
    try std.testing.expectEqual(reads_before_logout_read, keychain.load_calls);
}

/// Tests only: a server whose run starts with its fx login in a fake Keychain
/// that holds each read until the test releases it, as a slow Keychain
/// helper does. Its catalog load fails at once, and it keeps its replies.
/// The client's input is a pipe the test writes to and can close. The state
/// points into the fixture, so it stays where `init` put it.
const HeldKeychainFixture = struct {
    const oauth_session = @import("../core/auth/oauth_session.zig");
    home: @import("../core/auth/stored_login_testing.zig").StoredLoginHome,
    keychain: oauth_session.FakeOAuthKeychain,
    replies: std.ArrayList(u8),
    input: [2]std.posix.fd_t,
    input_open: bool,
    reader: jsonrpc.Reader,
    state: ServerState,

    const FailingCatalog = struct {
        fn fetch(_: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            return .{ .failure = .{ .category = .transport } };
        }
    };

    fn init(self: *HeldKeychainFixture) !void {
        const alloc = std.testing.allocator;
        try self.home.install(alloc);
        errdefer self.home.deinit();
        self.keychain = .{ .alloc = alloc, .hold_loads = .init(true) };
        self.keychain.install();
        try oauth_session.seedLoginForTest(alloc, &self.keychain, oauth_session.test_keychain_login_json);
        self.replies = .empty;
        self.input = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        self.input_open = true;
        self.reader = jsonrpc.Reader.initCallback(self, readInput);
        self.reader.fd = self.input[0];
        var cfg = prompt_handler.testServerConfig();
        cfg.provider_set.gateway.model_catalog = .{ .context = null, .fetch_fn = FailingCatalog.fetch, .reports_connection = true };
        cfg.provider_set.gateway.credits = gateway_provider.unavailable_credits_provider;
        self.state = .{
            .alloc = alloc,
            .cfg = cfg,
            .writer = jsonrpc.Writer.initCallback(&self.replies, keepReply),
            .input_reader = &self.reader,
            .sessions_v2 = session_sink.openLogStore(alloc, self.home.home),
        };
        // As the request loop does: loads and the read wake it.
        catalog_update.openWake(&self.state, &self.reader);
    }

    fn deinit(self: *HeldKeychainFixture) void {
        // A read the Keychain still holds ends before the state waits for it.
        self.keychain.release();
        self.state.deinit();
        self.reader.deinit();
        self.closeInput();
        _ = std.c.close(self.input[0]);
        oauth_session.FakeOAuthKeychain.uninstall();
        self.keychain.deinit();
        self.replies.deinit(std.testing.allocator);
        @import("../core/gateway/token_pass_team.zig").clear();
        self.home.deinit();
    }

    fn readInput(raw: ?*anyopaque, destination: []u8) usize {
        const self: *HeldKeychainFixture = @ptrCast(@alignCast(raw.?));
        return std.posix.read(self.input[0], destination) catch 0;
    }

    fn keepReply(raw: ?*anyopaque, frame: []const u8) !void {
        const replies: *std.ArrayList(u8) = @ptrCast(@alignCast(raw.?));
        try replies.appendSlice(std.testing.allocator, frame);
    }

    /// Ends the client's input.
    fn closeInput(self: *HeldKeychainFixture) void {
        if (!self.input_open) return;
        _ = std.c.close(self.input[1]);
        self.input_open = false;
    }

    /// Sends `line` on the client's input, for a wait's watch to read.
    fn sendInput(self: *HeldKeychainFixture, line: []const u8) !void {
        var rest = line;
        while (rest.len > 0) {
            const written = std.c.write(self.input[1], rest.ptr, rest.len);
            if (written <= 0) return error.TestInputWriteFailed;
            rest = rest[@intCast(written)..];
        }
    }

    /// Handles `line` as the request loop does: a handler's error is the
    /// error reply.
    fn request(self: *HeldKeychainFixture, line: []const u8) !void {
        const alloc = std.testing.allocator;
        var msg = try jsonrpc.parseMessage(alloc, line);
        defer jsonrpc.freeMessage(alloc, &msg);
        self.state.handled_request = &msg;
        defer self.state.handled_request = null;
        dispatch(&self.state, alloc, &msg) catch |err| try answerDispatchFailure(&self.state, alloc, msg.id, err);
    }

    /// The reply to request `id`.
    fn reply(self: *HeldKeychainFixture, id: i64) !std.json.Parsed(std.json.Value) {
        const alloc = std.testing.allocator;
        var lines = std.mem.splitScalar(u8, self.replies.items, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            const found = parsed.value.object.get("id");
            if (found != null and found.? == .integer and found.?.integer == id) return parsed;
            parsed.deinit();
        }
        std.debug.print("no reply to request {d} in:\n{s}\n", .{ id, self.replies.items });
        return error.TestExpectedReply;
    }

    fn expectErrorReply(self: *HeldKeychainFixture, id: i64, code: i64, message: []const u8) !void {
        const parsed = try self.reply(id);
        defer parsed.deinit();
        const err = (parsed.value.object.get("error") orelse {
            std.debug.print("request {d} got no error: {s}\n", .{ id, self.replies.items });
            return error.TestExpectedErrorReply;
        }).object;
        try std.testing.expectEqual(code, err.get("code").?.integer);
        try std.testing.expectEqualStrings(message, err.get("message").?.string);
    }

    fn expectResultReply(self: *HeldKeychainFixture, id: i64) !void {
        const parsed = try self.reply(id);
        defer parsed.deinit();
        if (parsed.value.object.get("result") == null) {
            std.debug.print("request {d} got no result: {s}\n", .{ id, self.replies.items });
            return error.TestExpectedResultReply;
        }
    }

    /// Saves a session on AI Gateway with one turn, as an earlier run of
    /// the app would, and gives its id, owned by the testing allocator.
    fn saveSession(self: *HeldKeychainFixture) ![]u8 {
        const alloc = std.testing.allocator;
        const workspace = try io_mod.realpathAlloc(alloc, ".");
        defer alloc.free(workspace);
        const sink = try session_sink.SessionSink.createLog(alloc, &self.state.sessions_v2.?, workspace, .acp, .{
            .preferences = .{ .provider = .gateway, .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
            .language = session_runtime.ConversationLanguage.default(),
            .permission_state = .{},
        });
        defer sink.close();
        try sink.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast("hold me") },
            .assistant = @constCast("held"),
        } }, types.ConversationLanguage.default());
        return alloc.dupe(u8, sink.id().?);
    }

    /// The `sessionId` of the reply to request `id`, owned by the testing
    /// allocator.
    fn sessionIdOf(self: *HeldKeychainFixture, id: i64) ![]u8 {
        const parsed = try self.reply(id);
        defer parsed.deinit();
        return std.testing.allocator.dupe(u8, parsed.value.object.get("result").?.object.get("sessionId").?.string);
    }

    /// Sends request `id` with `method` and `session_id`, and `extra` in
    /// its params after the id.
    fn sessionRequest(self: *HeldKeychainFixture, id: i64, method: []const u8, session_id: []const u8, extra: []const u8) !void {
        const line = try std.testing.allocator.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{{\"sessionId\":\"{s}\"{s}}}}}", .{ id, method, session_id, extra });
        defer std.testing.allocator.free(line);
        try self.request(line);
    }

    /// Waits for the launch credential read to end, once the test released
    /// it.
    fn awaitReadEnded(self: *HeldKeychainFixture) void {
        const read = self.state.startup_credential.?.read.?;
        while (!read.isFinished()) read.waitFor(startup_credential_poll_ns);
    }

    fn expectStopReason(self: *HeldKeychainFixture, id: i64, reason: []const u8) !void {
        const parsed = try self.reply(id);
        defer parsed.deinit();
        const result = parsed.value.object.get("result") orelse {
            std.debug.print("request {d} got no result: {s}\n", .{ id, self.replies.items });
            return error.TestExpectedResultReply;
        };
        try std.testing.expectEqualStrings(reason, result.object.get("stopReason").?.string);
    }

    /// Fails when a held read waited out its limit, as one does under a
    /// reply that waits for it.
    fn expectNoHeldReadWaitedOut(self: *HeldKeychainFixture) !void {
        if (self.keychain.timed_out.load(.acquire)) {
            std.debug.print("a reply waited {d} ms for the held Keychain read\n", .{oauth_session.FakeOAuthKeychain.hold_limit_ms});
            return error.TestUnexpectedResult;
        }
    }
};

const terminal_auth_initialize_line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{\"terminal\":true,\"_meta\":{\"terminal-auth\":true}}}}";
const initialize_line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}";
/// The app's `initialize`: it applies `config_option_update`, so setup
/// replies answer before the catalog and its options follow.
const app_initialize_line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{\"_meta\":{\"fx\":{\"configOptionUpdates\":true}}}}}";
const new_session_line_2 = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"mcpServers\":[]}}";
const authenticate_line_3 = std.fmt.comptimePrint("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"authenticate\",\"params\":{{\"methodId\":\"{s}\"}}}}", .{acp_types.terminal_auth_method_id});
const unknown_authenticate_line_4 = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"authenticate\",\"params\":{\"methodId\":\"elsewhere\"}}";
const new_session_line_3 = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/new\",\"params\":{\"mcpServers\":[]}}";

test "ACP initialize answers before a slow Keychain read of the fx login ends, and session/new waits for it and gets that login" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.request(initialize_line);
    try fixture.expectNoHeldReadWaitedOut();
    try fixture.expectResultReply(1);
    try std.testing.expect(fixture.state.initialized);
    // The read started at once, and the server holds no sign-in yet.
    try fixture.keychain.awaitLoadStarted();
    try std.testing.expectEqual(@as(usize, 0), fixture.state.api_key.len);

    fixture.keychain.release();
    try fixture.request(new_session_line_2);
    try fixture.expectResultReply(2);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.api_key);
    // The next request reads nothing again: one read for the whole start.
    try fixture.request(new_session_line_3);
    try fixture.expectResultReply(3);
    try std.testing.expectEqual(@as(usize, 1), fixture.keychain.load_calls);
    try fixture.expectNoHeldReadWaitedOut();
}

const prompt_params = ",\"prompt\":[{\"type\":\"text\",\"text\":\"hi\"}]";
const load_params = ",\"mcpServers\":[]";

test "ACP session/load sent at once after initialize answers before a slow Keychain read ends, and the first prompt waits for that read" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const saved = try fixture.saveSession();
    defer alloc.free(saved);

    try fixture.request(app_initialize_line);
    try fixture.expectResultReply(1);
    try fixture.keychain.awaitLoadStarted();
    try fixture.sessionRequest(2, "session/load", saved, load_params);
    try fixture.expectNoHeldReadWaitedOut();
    try fixture.expectResultReply(2);
    // The session opened while the read still runs, with no sign-in yet.
    try std.testing.expect(startupReadProgress(&fixture.state) == .running);
    try std.testing.expectEqual(@as(usize, 0), fixture.state.active_session.?.api_key.len);

    // The prompt waits for the read; its cancel ends the wait, and no turn
    // starts.
    try fixture.sendInput("{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":3}}\n");
    try fixture.sessionRequest(3, "session/prompt", saved, prompt_params);
    try fixture.expectStopReason(3, "cancelled");
    try fixture.expectNoHeldReadWaitedOut();
    try std.testing.expect(startupReadProgress(&fixture.state) == .running);

    // The next prompt's step before its turn takes the read's login.
    fixture.keychain.release();
    try prepareTurn(&fixture.state, alloc);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.active_session.?.api_key);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.api_key);
    try std.testing.expectEqual(credentials.Source.fx_login, fixture.state.active_session.?.credential_source.?);
    try std.testing.expectEqual(@as(usize, 1), fixture.keychain.load_calls);
}

const rename_prompt_params = ",\"prompt\":[{\"type\":\"text\",\"text\":\"/rename Release checklist\"}]";
const bare_rename_prompt_params = ",\"prompt\":[{\"type\":\"text\",\"text\":\"/rename\"}]";

test "ACP /rename with a title answers while the launch Keychain read still runs" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const saved = try fixture.saveSession();
    defer alloc.free(saved);

    try fixture.request(app_initialize_line);
    try fixture.keychain.awaitLoadStarted();
    try fixture.sessionRequest(2, "session/load", saved, load_params);
    try fixture.expectResultReply(2);

    // The title needs no model: the prompt neither waits for the read nor
    // fails on it.
    try fixture.sessionRequest(3, "session/prompt", saved, rename_prompt_params);
    reapActivePrompt(&fixture.state, true);
    try fixture.expectNoHeldReadWaitedOut();
    try fixture.expectStopReason(3, "end_turn");
    try std.testing.expect(startupReadProgress(&fixture.state) == .running);
    const info = (try fixture.state.active_session.?.sink.info(alloc)).?;
    defer if (info.title) |title| alloc.free(title);
    try std.testing.expectEqualStrings("Release checklist", info.title.?);
}

test "a bare ACP /rename keeps the title when the launch Keychain read gives no sign-in" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const saved = try fixture.saveSession();
    defer alloc.free(saved);

    try fixture.request(app_initialize_line);
    try fixture.keychain.awaitLoadStarted();
    try fixture.sessionRequest(2, "session/load", saved, load_params);
    try fixture.expectResultReply(2);

    // The Keychain holds the login but does not hand it over.
    fixture.keychain.fail_load = error.KeychainReadFailed;
    fixture.keychain.release();
    try fixture.sessionRequest(3, "session/prompt", saved, bare_rename_prompt_params);
    reapActivePrompt(&fixture.state, true);
    // Not the sign-in error a turn gets: the title stays, and a note says why.
    try fixture.expectStopReason(3, "end_turn");
    try std.testing.expect(std.mem.find(u8, fixture.replies.items, "Kept \\\"hold me\\\": the title model needs a sign-in that this provider takes (CredentialStorageUnavailable).") != null);
    try fixture.expectNoHeldReadWaitedOut();
    // The launch read's failure answers the prompt: no second read.
    try std.testing.expectEqual(@as(usize, 1), fixture.keychain.load_calls);
}

test "a bare ACP /rename with nothing to name answers while the launch Keychain read still runs" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.state.cfg.model_override = "test-model";

    try fixture.request(app_initialize_line);
    try fixture.request(new_session_line_2);
    try fixture.expectResultReply(2);
    const session_id = try fixture.sessionIdOf(2);
    defer std.testing.allocator.free(session_id);
    try fixture.sessionRequest(3, "session/prompt", session_id, bare_rename_prompt_params);
    reapActivePrompt(&fixture.state, true);
    try fixture.expectNoHeldReadWaitedOut();
    try fixture.expectStopReason(3, "end_turn");
    try std.testing.expect(std.mem.find(u8, fixture.replies.items, "nothing to name yet") != null);
    try std.testing.expect(startupReadProgress(&fixture.state) == .running);
}

test "a bare ACP /rename on a provider with no title model answers while the launch Keychain read still runs" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.state.cfg.provider_set.gateway.title_model = null;
    const saved = try fixture.saveSession();
    defer alloc.free(saved);

    try fixture.request(app_initialize_line);
    try fixture.keychain.awaitLoadStarted();
    try fixture.sessionRequest(2, "session/load", saved, load_params);
    try fixture.expectResultReply(2);
    try fixture.sessionRequest(3, "session/prompt", saved, bare_rename_prompt_params);
    reapActivePrompt(&fixture.state, true);
    try fixture.expectNoHeldReadWaitedOut();
    try fixture.expectStopReason(3, "end_turn");
    try std.testing.expect(std.mem.find(u8, fixture.replies.items, "this provider has no title model") != null);
    try std.testing.expect(startupReadProgress(&fixture.state) == .running);
}

test "ACP session/new with a chosen model answers before a slow Keychain read ends" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.state.cfg.model_override = "test-model";

    try fixture.request(app_initialize_line);
    try fixture.request(new_session_line_2);
    try fixture.expectNoHeldReadWaitedOut();
    try fixture.expectResultReply(2);
    try std.testing.expect(startupReadProgress(&fixture.state) == .running);

    fixture.keychain.release();
    try prepareTurn(&fixture.state, alloc);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.active_session.?.api_key);
    try std.testing.expectEqual(@as(usize, 1), fixture.keychain.load_calls);
}

/// Tests only: a model catalog that answers with two models once the test
/// releases it, so an update that follows the load changes the options.
const ModelsCatalog = struct {
    released: std.Io.Event = .unset,

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (input.connected) |connected| connected.store(true, .release);
        const limit: std.Io.Timeout = .{ .duration = .{
            .raw = .fromMilliseconds(HeldKeychainFixture.oauth_session.FakeOAuthKeychain.hold_limit_ms),
            .clock = .awake,
        } };
        self.released.waitTimeout(io_mod.getIo(), limit) catch return .{ .failure = .{ .category = .runtime } };
        var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        errdefer model_catalog.freeModelCatalog(alloc, &entries);
        for ([_][]const u8{ "test-model", "test/later-model" }) |id| {
            const owned_id = try alloc.dupe(u8, id);
            errdefer alloc.free(owned_id);
            const model_type = try alloc.dupe(u8, "language");
            errdefer alloc.free(model_type);
            try entries.append(alloc, .{ .id = owned_id, .model_type = model_type });
        }
        return .{ .catalog = entries };
    }

    fn use(self: *ModelsCatalog, state: *ServerState) void {
        state.cfg.provider_set.gateway.model_catalog = .{ .context = self, .fetch_fn = fetch, .reports_connection = true };
    }
};

fn sentConfigOptionUpdate(replies: []const u8) bool {
    return std.mem.find(u8, replies, "\"sessionUpdate\":\"config_option_update\"") != null;
}

/// Goes on with `serve`'s loop from its wait, with no client line, until
/// the update is out. Fails when the wait would leave the loop to read input,
/// where `serve` would block until the client's next line.
fn loopUntilConfigOptionUpdate(fixture: *HeldKeychainFixture) !void {
    var rounds: usize = 0;
    while (rounds < 8) : (rounds += 1) {
        if (!catalog_update.waitForInputOrLoad(&fixture.state, &fixture.reader)) return error.TestLoopWouldBlockOnInput;
        takeEndedStartupRead(&fixture.state);
        catalog_update.sendLanded(&fixture.state, std.testing.allocator);
        if (sentConfigOptionUpdate(fixture.replies.items)) return;
    }
    return error.TestUpdateNeverSent;
}

test "a Keychain read that ends between the ACP loop's take and its wait still wakes the loop, and the catalog update comes with no client line" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const io = io_mod.getIo();
    var catalog: ModelsCatalog = .{};
    catalog.released.set(io);
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    catalog.use(&fixture.state);
    fixture.state.cfg.model_override = "test-model";
    try fixture.request(app_initialize_line);
    try fixture.request(new_session_line_2);
    try fixture.expectResultReply(2);

    // The loop's steps before its wait, while the read still runs.
    takeEndedStartupRead(&fixture.state);
    catalog_update.sendLanded(&fixture.state, std.testing.allocator);
    try std.testing.expect(startupReadProgress(&fixture.state) == .running);
    // The read ends now, before the loop decides how to wait.
    fixture.keychain.release();
    fixture.awaitReadEnded();

    try loopUntilConfigOptionUpdate(&fixture);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.api_key);
    try std.testing.expectEqual(@as(usize, 1), fixture.keychain.load_calls);
}

test "a catalog load that ends between the ACP loop's send and its wait still wakes the loop, and the update comes with no client line" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const io = io_mod.getIo();
    var catalog: ModelsCatalog = .{};
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // Runs before `fixture.deinit` joins the load.
    defer catalog.released.set(io);
    catalog.use(&fixture.state);
    fixture.state.cfg.model_override = "test-model";
    fixture.keychain.hold_loads.store(false, .release);
    try fixture.request(app_initialize_line);
    try fixture.request(new_session_line_2);
    try fixture.expectResultReply(2);
    fixture.awaitReadEnded();
    // `takeEndedStartupRead` joins the startup read worker so its wake byte
    // has already landed before we drain the pipe while the catalog is held.
    takeEndedStartupRead(&fixture.state);
    catalog_update.drainWakeForTest(&fixture.state);
    try std.testing.expect(fixture.state.capability_resolver.loadRunning());
    catalog_update.sendLanded(&fixture.state, std.testing.allocator);

    // The load ends now, before the loop decides how to wait: its wake byte
    // shows it ended.
    var wake = [_]std.posix.pollfd{.{ .fd = fixture.state.catalog_wake.fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&wake, 0));
    catalog.released.set(io);
    wake[0].revents = 0;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&wake, @intCast(HeldKeychainFixture.oauth_session.FakeOAuthKeychain.hold_limit_ms)));
    try std.testing.expect(fixture.state.capability_resolver.loadEnded());
    // Its byte is gone, as when the loop's last wait read it.
    catalog_update.drainWakeForTest(&fixture.state);

    try loopUntilConfigOptionUpdate(&fixture);
}

/// Tests only: a client that sends nothing, read with no file descriptor, so
/// a wait that would poll returns at once.
fn readNoInput(_: ?*anyopaque, _: []u8) usize {
    return 0;
}

fn discardReply(_: ?*anyopaque, _: []const u8) !void {}

test "the ACP loop's wait reads the catalog load only while a follow-up waits and no prompt runs" {
    const alloc = std.testing.allocator;
    var state = ServerState{ .alloc = alloc, .cfg = prompt_handler.testServerConfig(), .writer = jsonrpc.Writer.initCallback(null, discardReply) };
    defer state.deinit();
    var reader = jsonrpc.Reader.initCallback(null, readNoInput);
    defer reader.deinit();
    // Only its presence is read.
    var prompt: ActivePrompt = undefined;
    defer state.active_prompt = null;
    defer catalog_update.clear(&state);

    const cases = [_]struct { follow_up: bool, prompt_runs: bool, reads: usize }{
        .{ .follow_up = true, .prompt_runs = true, .reads = 0 },
        .{ .follow_up = false, .prompt_runs = false, .reads = 0 },
        .{ .follow_up = false, .prompt_runs = true, .reads = 0 },
        .{ .follow_up = true, .prompt_runs = false, .reads = 1 },
    };
    for (cases) |case| {
        catalog_update.clear(&state);
        if (case.follow_up) state.catalog_follow_up = .{ .session_id = try alloc.dupe(u8, "session-1"), .sent = try alloc.dupe(u8, "[]") };
        state.active_prompt = if (case.prompt_runs) &prompt else null;
        const before = catalog_update.test_load_reads.load(.seq_cst);
        try std.testing.expect(!catalog_update.waitForInputOrLoad(&state, &reader));
        std.testing.expectEqual(case.reads, catalog_update.test_load_reads.load(.seq_cst) - before) catch |err| {
            std.debug.print("follow-up {}, prompt runs {}\n", .{ case.follow_up, case.prompt_runs });
            return err;
        };
    }
}

test "a prompt that takes the load a cancelled session/load catalog wait left runs with no read of it by the ACP loop's wait" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const HeldCatalog = struct {
        released: std.Io.Event = .unset,

        fn fetch(raw: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.released.waitUncancelable(io_mod.getIo());
            return .{ .failure = .{ .category = .transport } };
        }
    };
    var catalog: HeldCatalog = .{};
    var cfg = prompt_handler.testServerConfig();
    cfg.auth_mode = .host_managed;
    cfg.provider_set.gateway.model_catalog = .{ .context = &catalog, .fetch_fn = HeldCatalog.fetch, .reports_connection = true };
    var state = ServerState{ .alloc = alloc, .cfg = cfg, .writer = jsonrpc.Writer.initCallback(null, discardReply) };
    defer state.deinit();
    defer catalog.released.set(io);
    const provider = catalogProviderFor(&state, state.provider).?;

    // A client without configOptionUpdates: its session/load waits for the
    // catalog (`refreshModelCatalog`), and a cancel ends the wait. The session
    // opens, and the load stays for the next use.
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, state.capability_resolver.refreshWithin(alloc, provider, .{ .access = .host_managed, .endpoint = state.cfg.gateway_models_path, .cancel_flag = &cancelled }, gateway_provider.catalog_connect_wait_ms));
    try std.testing.expect(state.capability_resolver.loadRunning());

    // The next prompt's turn reads the catalog (`resolveModelCapabilities` in
    // prompt.zig) on the prompt's thread: it waits for the load, takes it,
    // and frees it.
    const Prompt = struct {
        state: *ServerState,
        provider: model_catalog.Provider,
        done: std.atomic.Value(bool) = .init(false),
        failed: bool = false,

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            self.state.capability_resolver.refreshWithin(self.state.alloc, self.provider, .{ .access = .host_managed, .endpoint = self.state.cfg.gateway_models_path, .cancel_flag = null }, 60_000) catch {
                self.failed = true;
            };
        }
    };
    var turn: Prompt = .{ .state = &state, .provider = provider };
    var reader = jsonrpc.Reader.initCallback(null, readNoInput);
    defer reader.deinit();
    // Only its presence is read.
    var prompt: ActivePrompt = undefined;
    state.active_prompt = &prompt;
    defer state.active_prompt = null;

    const before = catalog_update.test_load_reads.load(.seq_cst);
    var task = try std.Io.concurrent(io, Prompt.run, .{&turn});
    // The loop's wait goes round while the prompt runs; the load ends after
    // a few rounds. A wait that never lets the prompt end fails here.
    const deadline = io_mod.milliTimestamp() + 10_000;
    var rounds: usize = 0;
    while (!turn.done.load(.acquire)) : (rounds += 1) {
        try std.testing.expect(!catalog_update.waitForInputOrLoad(&state, &reader));
        if (rounds == 64) catalog.released.set(io);
        if (io_mod.milliTimestamp() > deadline) break;
    }
    catalog.released.set(io);
    task.await(io);
    try std.testing.expect(!turn.failed);
    // The prompt took the load and freed it.
    try std.testing.expect(!state.capability_resolver.loadRunning() and !state.capability_resolver.loadEnded());
    try std.testing.expectEqual(before, catalog_update.test_load_reads.load(.seq_cst));
}

/// Tests only: `serve`'s loop from its wait, on a task of its own, until the
/// update is out or the wait would leave the loop to read input.
const QuietWakeReader = struct {
    fixture: *HeldKeychainFixture,
    /// Set when the reader polls, and when it stops.
    progressed: std.Io.Event = .unset,
    finished: std.atomic.Value(bool) = .init(false),
    outcome: enum { running, sent, would_read_input, too_many_rounds } = .running,

    fn run(self: *QuietWakeReader) void {
        defer {
            self.finished.store(true, .release);
            self.progressed.set(io_mod.getIo());
        }
        var rounds: usize = 0;
        while (rounds < 8) : (rounds += 1) {
            if (!catalog_update.waitForInputOrLoad(&self.fixture.state, &self.fixture.reader)) {
                self.outcome = .would_read_input;
                return;
            }
            takeEndedStartupRead(&self.fixture.state);
            catalog_update.sendLanded(&self.fixture.state, std.testing.allocator);
            if (sentConfigOptionUpdate(self.fixture.replies.items)) {
                self.outcome = .sent;
                return;
            }
        }
        self.outcome = .too_many_rounds;
    }
};

test "a catalog update that waits for working subagents goes out when they go quiet, with no client line" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const subagent_test_host = @import("../core/subagent/tool_host.zig");
    const io = io_mod.getIo();
    const limit: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(HeldKeychainFixture.oauth_session.FakeOAuthKeychain.hold_limit_ms),
        .clock = .awake,
    } };
    const End = enum { completes, fails, stopped };
    for ([_]End{ .completes, .fails, .stopped }) |end| {
        var catalog: ModelsCatalog = .{};
        var fixture: HeldKeychainFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        // Runs before `fixture.deinit` joins the load.
        defer catalog.released.set(io);
        catalog.use(&fixture.state);
        fixture.state.cfg.model_override = "test-model";
        fixture.keychain.hold_loads.store(false, .release);
        try fixture.request(app_initialize_line);
        try fixture.request(new_session_line_2);
        try fixture.expectResultReply(2);
        fixture.awaitReadEnded();
        // The loop takes the read, which starts the load the catalog holds.
        takeEndedStartupRead(&fixture.state);
        catalog_update.drainWakeForTest(&fixture.state);

        // A subagent works, as after its parent's prompt ended.
        var held: subagent_test_host.HeldWorksForTest = undefined;
        try held.init(end == .fails);
        defer held.deinit();
        // In place of the session's own host, which `state.deinit` ends; the
        // held one ends before the pipe it writes.
        const session_host = fixture.state.subagent_host;
        fixture.state.subagent_host = held.runtime;
        defer fixture.state.subagent_host = session_host;
        held.runtime.quiet_wake = catalog_update.subagentsQuietWakeFd(&fixture.state);
        try held.startWork("waiter");
        catalog_update.drainWakeForTest(&fixture.state);
        try std.testing.expect(!mayRefreshCatalog(&fixture.state));

        // The load ends while the subagent works, and the loop cannot take it.
        catalog.released.set(io);
        var wake = [_]std.posix.pollfd{.{ .fd = fixture.state.catalog_wake.fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&wake, @intCast(HeldKeychainFixture.oauth_session.FakeOAuthKeychain.hold_limit_ms)));
        catalog_update.drainWakeForTest(&fixture.state);
        catalog_update.sendLanded(&fixture.state, std.testing.allocator);
        try std.testing.expect(!sentConfigOptionUpdate(fixture.replies.items));

        var reader: QuietWakeReader = .{ .fixture = &fixture };
        catalog_update.test_poll_entered = &reader.progressed;
        defer catalog_update.test_poll_entered = null;
        var task = try std.Io.concurrent(io, QuietWakeReader.run, .{&reader});
        // Only once the reader waits does the subagent end, with no line.
        reader.progressed.waitTimeout(io, limit) catch {};
        reader.progressed.reset();
        if (!reader.finished.load(.acquire)) switch (end) {
            .completes, .fails => held.release(),
            .stopped => try held.stop("waiter"),
        };
        // A timeout here is the bug under test, not an error: the reader
        // missed the wake and waits for input. A byte lets it go, so the
        // test fails on its outcome instead of hanging.
        reader.progressed.waitTimeout(io, limit) catch {};
        if (!reader.finished.load(.acquire)) try fixture.sendInput("\n");
        task.await(io);
        std.testing.expectEqual(@TypeOf(reader.outcome).sent, reader.outcome) catch |err| {
            std.debug.print("the subagent's work {t}: the reader ended {t}\n", .{ end, reader.outcome });
            return err;
        };
    }
}

test "a catalog update that waits for working subagents goes out when they go quiet after a prompt's turn took the load, with no client line" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const subagent_test_host = @import("../core/subagent/tool_host.zig");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const limit: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(HeldKeychainFixture.oauth_session.FakeOAuthKeychain.hold_limit_ms),
        .clock = .awake,
    } };
    const Quiet = enum { while_the_loop_waits, before_the_loop_waits };
    for ([_]Quiet{ .while_the_loop_waits, .before_the_loop_waits }) |quiet| {
        var catalog: ModelsCatalog = .{};
        var fixture: HeldKeychainFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        // Runs before `fixture.deinit` joins the load.
        defer catalog.released.set(io);
        catalog.use(&fixture.state);
        fixture.state.cfg.model_override = "test-model";
        fixture.keychain.hold_loads.store(false, .release);
        try fixture.request(app_initialize_line);
        try fixture.request(new_session_line_2);
        try fixture.expectResultReply(2);
        fixture.awaitReadEnded();
        // The loop takes the read, which starts the load the catalog holds.
        takeEndedStartupRead(&fixture.state);
        catalog_update.drainWakeForTest(&fixture.state);

        // A subagent works, so the prompt sent now skips the catalog wait.
        var held: subagent_test_host.HeldWorksForTest = undefined;
        try held.init(false);
        defer held.deinit();
        // In place of the session's own host, which `state.deinit` ends; the
        // held one ends before the pipe it writes.
        const session_host = fixture.state.subagent_host;
        fixture.state.subagent_host = held.runtime;
        defer fixture.state.subagent_host = session_host;
        held.runtime.quiet_wake = catalog_update.subagentsQuietWakeFd(&fixture.state);
        try held.startWork("waiter");
        catalog_update.drainWakeForTest(&fixture.state);

        // The load ends, and the prompt's turn takes it, as
        // `resolveModelCapabilities` in prompt.zig does, and ends.
        catalog.released.set(io);
        const request = sessionCatalogRequest(&fixture.state, null).?;
        try fixture.state.capability_resolver.refreshWithin(alloc, request.provider, request.input, gateway_provider.catalog_connect_wait_ms);
        try std.testing.expect(!fixture.state.capability_resolver.loadRunning() and !fixture.state.capability_resolver.loadEnded());
        catalog_update.drainWakeForTest(&fixture.state);
        catalog_update.sendLanded(&fixture.state, alloc);
        try std.testing.expect(!sentConfigOptionUpdate(fixture.replies.items));
        try std.testing.expect(fixture.state.catalog_follow_up != null);

        switch (quiet) {
            .before_the_loop_waits => {
                // The subagent ends after the loop's send looked, and its
                // byte is gone, as when an earlier wait read it.
                held.release();
                var wake = [_]std.posix.pollfd{.{ .fd = fixture.state.catalog_wake.fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
                try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&wake, @intCast(HeldKeychainFixture.oauth_session.FakeOAuthKeychain.hold_limit_ms)));
                catalog_update.drainWakeForTest(&fixture.state);
                try loopUntilConfigOptionUpdate(&fixture);
                // The round at once ended the follow-up: the next wait reads input.
                try std.testing.expect(fixture.state.catalog_follow_up == null);
                try std.testing.expect(!catalog_update.waitForInputOrLoad(&fixture.state, &fixture.reader));
            },
            .while_the_loop_waits => {
                var reader: QuietWakeReader = .{ .fixture = &fixture };
                catalog_update.test_poll_entered = &reader.progressed;
                defer catalog_update.test_poll_entered = null;
                var task = try std.Io.concurrent(io, QuietWakeReader.run, .{&reader});
                // Only once the reader waits does the subagent end, with no line.
                reader.progressed.waitTimeout(io, limit) catch {};
                reader.progressed.reset();
                if (!reader.finished.load(.acquire)) held.release();
                // A timeout here is the bug under test, not an error: the
                // reader waits for input. A byte lets it go, so the test
                // fails on its outcome instead of hanging.
                reader.progressed.waitTimeout(io, limit) catch {};
                if (!reader.finished.load(.acquire)) try fixture.sendInput("\n");
                task.await(io);
                std.testing.expectEqual(@TypeOf(reader.outcome).sent, reader.outcome) catch |err| {
                    std.debug.print("the reader ended {t}\n", .{reader.outcome});
                    return err;
                };
            },
        }
        try std.testing.expect(std.mem.find(u8, fixture.replies.items, "test/later-model") != null);
    }
}

test "a session/load while subagents work keeps the catalog update for a load that already ended, and sends it when they go quiet" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const subagent_test_host = @import("../core/subagent/tool_host.zig");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var catalog: ModelsCatalog = .{};
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // Runs before `fixture.deinit` joins the load.
    defer catalog.released.set(io);
    catalog.use(&fixture.state);
    fixture.state.cfg.model_override = "test-model";
    fixture.keychain.hold_loads.store(false, .release);
    try fixture.request(app_initialize_line);
    try fixture.request(new_session_line_2);
    try fixture.expectResultReply(2);
    const session_id = try fixture.sessionIdOf(2);
    defer alloc.free(session_id);
    fixture.awaitReadEnded();
    // The loop takes the read, which starts the load the catalog holds.
    takeEndedStartupRead(&fixture.state);
    catalog_update.drainWakeForTest(&fixture.state);

    var held: subagent_test_host.HeldWorksForTest = undefined;
    try held.init(false);
    defer held.deinit();
    // In place of the session's own host, which `state.deinit` ends; the
    // held one ends before the pipe it writes.
    const session_host = fixture.state.subagent_host;
    fixture.state.subagent_host = held.runtime;
    defer fixture.state.subagent_host = session_host;
    held.runtime.quiet_wake = catalog_update.subagentsQuietWakeFd(&fixture.state);
    try held.startWork("waiter");
    catalog_update.drainWakeForTest(&fixture.state);

    // The load ends while the subagent works, so nothing takes it.
    catalog.released.set(io);
    var wake = [_]std.posix.pollfd{.{ .fd = fixture.state.catalog_wake.fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&wake, @intCast(HeldKeychainFixture.oauth_session.FakeOAuthKeychain.hold_limit_ms)));
    catalog_update.drainWakeForTest(&fixture.state);
    try std.testing.expect(fixture.state.capability_resolver.loadEnded());

    // The client reloads the session; its reply lists no catalog yet.
    try fixture.sessionRequest(3, "session/load", session_id, load_params);
    try fixture.expectResultReply(3);
    try std.testing.expect(!sentConfigOptionUpdate(fixture.replies.items));
    try std.testing.expect(fixture.state.catalog_follow_up != null);

    held.release();
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&wake, @intCast(HeldKeychainFixture.oauth_session.FakeOAuthKeychain.hold_limit_ms)));
    try loopUntilConfigOptionUpdate(&fixture);
    try std.testing.expect(std.mem.find(u8, fixture.replies.items, "test/later-model") != null);
}

test "session/load and session/resume for a client without configOptionUpdates fail on an unreadable Keychain item before the session opens" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const notice = auth_runtime.preparationFailureNotice(error.CredentialStorageUnavailable).?;
    for ([_][]const u8{ "session/load", "session/resume" }) |method| {
        var fixture: HeldKeychainFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        fixture.keychain.hold_loads.store(false, .release);
        fixture.keychain.fail_load = error.KeychainReadFailed;
        const saved = try fixture.saveSession();
        defer alloc.free(saved);

        try fixture.request(initialize_line);
        try fixture.expectResultReply(1);
        try fixture.sessionRequest(2, method, saved, load_params);
        fixture.expectErrorReply(2, ErrorCode.invalid_request, notice) catch |err| {
            std.debug.print("{s}\n", .{method});
            return err;
        };
        try std.testing.expect(fixture.state.active_session == null);
        try std.testing.expect(std.mem.find(u8, fixture.replies.items, "session/update") == null);
    }
}

/// For the app, which applies `config_option_update`: opens a saved chat at
/// once while the launch Keychain read still runs, then starts a `/rename`
/// prompt, which needs no sign-in, so the prompt runs with that read
/// pending. Gives the chat's id, owned by the testing allocator.
fn renameWhileLaunchReadRuns(fixture: *HeldKeychainFixture) ![]u8 {
    const saved = try fixture.saveSession();
    errdefer std.testing.allocator.free(saved);
    try fixture.request(app_initialize_line);
    try fixture.keychain.awaitLoadStarted();
    try fixture.sessionRequest(2, "session/load", saved, load_params);
    try fixture.expectResultReply(2);
    try fixture.sessionRequest(3, "session/prompt", saved, rename_prompt_params);
    try std.testing.expect(fixture.state.active_prompt != null);
    try std.testing.expect(startupCredentialPending(&fixture.state));
    return saved;
}

const new_session_line_4 = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/new\",\"params\":{\"mcpServers\":[]}}";

test "a session/new whose start model the launch Keychain read refuses leaves the running prompt running" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const saved = try renameWhileLaunchReadRuns(&fixture);
    defer alloc.free(saved);

    // Nothing chose the new session's model, so it waits for the team's
    // Token Pass check, which needs the login the Keychain refuses.
    fixture.keychain.fail_load = error.KeychainReadFailed;
    fixture.keychain.release();
    try fixture.request(new_session_line_4);
    try fixture.expectErrorReply(4, ErrorCode.invalid_request, auth_runtime.preparationFailureNotice(error.CredentialStorageUnavailable).?);
    try std.testing.expect(fixture.state.active_prompt != null);
    try std.testing.expectEqualStrings(saved, fixture.state.active_session.?.session_id);
    reapActivePrompt(&fixture.state, true);
    try fixture.expectStopReason(3, "end_turn");
}

test "a session/new whose start model waits for the launch Keychain read takes that read once, though a prompt runs" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const saved = try renameWhileLaunchReadRuns(&fixture);
    defer alloc.free(saved);

    fixture.keychain.release();
    try fixture.request(new_session_line_4);
    try fixture.expectResultReply(4);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.api_key);
    // One read for the whole start: the request took the read that ended,
    // and read nothing again. The testing allocator finds a read left
    // untaken.
    try std.testing.expectEqual(@as(usize, 1), fixture.keychain.load_calls);
    try std.testing.expect(!startupCredentialPending(&fixture.state));
}

test "a cancel of session/load or session/resume that waits for the Keychain read answers cancelled before the session opens, and leaves the read" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "session/load", "session/resume" }) |method| {
        var fixture: HeldKeychainFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const saved = try fixture.saveSession();
        defer alloc.free(saved);

        try fixture.request(initialize_line);
        try fixture.keychain.awaitLoadStarted();
        try fixture.sendInput("{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":2}}\n");
        try fixture.sessionRequest(2, method, saved, load_params);
        fixture.expectErrorReply(2, ErrorCode.request_cancelled, "Request cancelled") catch |err| {
            std.debug.print("{s}\n", .{method});
            return err;
        };
        try fixture.expectNoHeldReadWaitedOut();
        try std.testing.expect(fixture.state.active_session == null);
        try std.testing.expect(std.mem.find(u8, fixture.replies.items, "session/update") == null);
        try std.testing.expect(startupReadProgress(&fixture.state) == .running);
    }
}

test "the ACP request loop takes the fx login once the Keychain read ends, before any request uses it" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.request(initialize_line);
    fixture.keychain.release();
    fixture.awaitReadEnded();
    takeEndedStartupRead(&fixture.state);
    try std.testing.expect(!startupCredentialPending(&fixture.state));
    try std.testing.expectEqualStrings("keychain-access", fixture.state.api_key);
    // What the credential opens starts with it.
    try std.testing.expect(fixture.state.token_pass_run != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.keychain.load_calls);
}

test "the Keychain read wakes the ACP request loop with one byte on its pipe when it ends" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.request(app_initialize_line);
    try fixture.keychain.awaitLoadStarted();
    var wake = [_]std.posix.pollfd{.{ .fd = fixture.state.catalog_wake.fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&wake, 0));

    fixture.keychain.release();
    fixture.awaitReadEnded();
    // The byte goes out just after the read says it ended.
    wake[0].revents = 0;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&wake, @intCast(HeldKeychainFixture.oauth_session.FakeOAuthKeychain.hold_limit_ms)));
}

test "with no request after initialize, the ACP request loop takes the fx login when the Keychain read ends and starts the catalog load" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const oauth_session = HeldKeychainFixture.oauth_session;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var home: @import("../core/auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    var keychain: oauth_session.FakeOAuthKeychain = .{ .alloc = alloc, .hold_loads = .init(true) };
    defer keychain.deinit();
    keychain.install();
    try oauth_session.seedLoginForTest(alloc, &keychain, oauth_session.test_keychain_login_json);
    defer oauth_session.FakeOAuthKeychain.uninstall();
    defer @import("../core/gateway/token_pass_team.zig").clear();
    // A failed `serve` must not leave the read held for the hold limit.
    defer keychain.release();

    // Tells when the catalog's first load asks for the models.
    const SeenCatalog = struct {
        fetched: std.Io.Event = .unset,

        fn fetch(raw: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.fetched.set(io_mod.getIo());
            return .{ .failure = .{ .category = .transport } };
        }
    };
    var catalog: SeenCatalog = .{};
    const Input = struct {
        fds: [2]std.posix.fd_t,
        open: bool = true,

        fn read(raw: ?*anyopaque, destination: []u8) usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return std.posix.read(self.fds[0], destination) catch 0;
        }

        fn close(self: *@This()) void {
            if (!self.open) return;
            _ = std.c.close(self.fds[1]);
            self.open = false;
        }
    };
    var input: Input = .{ .fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) };
    defer _ = std.c.close(input.fds[0]);
    defer input.close();
    var reader = jsonrpc.Reader.initCallback(&input, Input.read);
    reader.fd = input.fds[0];
    // Only `serve`'s thread writes it; the test reads it after `serve` ends.
    const Output = struct {
        bytes: std.ArrayList(u8) = .empty,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.bytes.appendSlice(std.testing.allocator, frame);
        }
    };
    var output: Output = .{};
    defer output.bytes.deinit(alloc);

    var cfg = prompt_handler.testServerConfig();
    cfg.provider_set.gateway.model_catalog = .{ .context = &catalog, .fetch_fn = SeenCatalog.fetch, .reports_connection = true };
    cfg.provider_set.gateway.credits = gateway_provider.unavailable_credits_provider;
    var served = try std.Io.concurrent(io, runWithTransport, .{ alloc, cfg, reader, jsonrpc.Writer.initCallback(&output, Output.write) });
    const line = app_initialize_line ++ "\n";
    try std.testing.expectEqual(@as(isize, line.len), std.c.write(input.fds[1], line, line.len));
    try keychain.awaitLoadStarted();
    keychain.release();
    // No request comes after `initialize`: only the loop can take the read.
    const fetched = catalog.fetched.waitTimeout(io, .{ .duration = .{
        .raw = .fromMilliseconds(oauth_session.FakeOAuthKeychain.hold_limit_ms),
        .clock = .awake,
    } });
    input.close();
    try served.await(io);
    fetched catch |err| {
        std.debug.print("no catalog load after the read ended ({s}); replies: {s}\n", .{ @errorName(err), output.bytes.items });
        return error.TestExpectedCatalogLoad;
    };
    try std.testing.expect(std.mem.find(u8, output.bytes.items, "\"id\":1,\"result\"") != null);
    try std.testing.expectEqual(@as(usize, 1), keychain.load_calls);
}

test "another credential first keeps the running Keychain read aside, and the loop frees it once it ends, without its login" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.request(app_initialize_line);
    try fixture.keychain.awaitLoadStarted();

    supersedeStartupCredential(&fixture.state);
    try std.testing.expect(!startupCredentialPending(&fixture.state));
    const read = fixture.state.abandoned_startup_read orelse return error.TestExpectedAbandonedRead;
    // The loop leaves a read that still runs.
    takeEndedStartupRead(&fixture.state);
    try std.testing.expect(fixture.state.abandoned_startup_read != null);

    fixture.keychain.release();
    while (!read.isFinished()) read.waitFor(startup_credential_poll_ns);
    // The testing allocator fails the test on a read left unfreed.
    takeEndedStartupRead(&fixture.state);
    try std.testing.expect(fixture.state.abandoned_startup_read == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.state.api_key.len);
    try std.testing.expectEqual(@as(usize, 1), fixture.keychain.load_calls);
}

test "a Keychain read kept aside and still running at shutdown is freed when it ends" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.request(app_initialize_line);
    try fixture.keychain.awaitLoadStarted();
    supersedeStartupCredential(&fixture.state);
    try std.testing.expect(fixture.state.abandoned_startup_read != null);
    // `fixture.deinit` releases the read, and `ServerState.deinit` waits for
    // it and frees it; the testing allocator fails the test on a leak.
}

test "an fx login the Keychain holds but does not hand over fails the first prompt with the error initialize gave before" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.state.cfg.model_override = "test-model";
    fixture.keychain.hold_loads.store(false, .release);
    fixture.keychain.fail_load = error.KeychainReadFailed;

    // What a read made before the reply gives, as `initialize` did.
    try std.testing.expectError(error.CredentialStorageUnavailable, auth_runtime.prepareCredential(
        alloc,
        fixture.state.cfg.gateway_provider.oauth_transport,
        fixture.state.cfg.secret_store,
        .gateway,
        null,
    ));
    const before = auth_runtime.preparationFailureNotice(error.CredentialStorageUnavailable).?;

    try fixture.request(app_initialize_line);
    try fixture.expectResultReply(1);
    try fixture.request(new_session_line_2);
    try fixture.expectResultReply(2);
    const session_id = try fixture.sessionIdOf(2);
    defer alloc.free(session_id);
    try fixture.sessionRequest(3, "session/prompt", session_id, prompt_params);
    try fixture.expectErrorReply(3, ErrorCode.invalid_request, before);
    try std.testing.expectEqual(@as(usize, 0), fixture.state.api_key.len);

    // Once the Keychain hands it over, the next use reads it.
    fixture.keychain.fail_load = null;
    try prepareTurn(&fixture.state, alloc);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.active_session.?.api_key);
    try std.testing.expectEqual(@as(usize, 3), fixture.keychain.load_calls);
}

test "ACP initialize with no saved credential offers the terminal login, and a session asks for it" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.keychain.forgetAll();
    fixture.state.cfg.model_override = "test-model";

    // The registry's auth check marks terminal auth in `_meta`, as clients
    // that predate `auth.terminal` do.
    try fixture.request(terminal_auth_initialize_line);
    try fixture.expectResultReply(1);
    try std.testing.expect(fixture.state.initialized);
    try std.testing.expectEqual(@as(usize, 0), fixture.keychain.load_calls);
    {
        const parsed = try fixture.reply(1);
        defer parsed.deinit();
        const methods = parsed.value.object.get("result").?.object.get("authMethods").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), methods.len);
        try std.testing.expectEqualStrings(acp_types.terminal_auth_method_id, methods[0].object.get("id").?.string);
        try std.testing.expectEqualStrings("terminal", methods[0].object.get("type").?.string);
    }

    // A session needs the sign-in its first prompt would send.
    try fixture.request(new_session_line_2);
    try fixture.expectErrorReply(2, ErrorCode.authentication_required, missingCredentialMessage(std.testing.allocator, .gateway));

    // So does `authenticate` for the method, until a sign-in exists; a method
    // fx never advertised is a bad request.
    try fixture.request(authenticate_line_3);
    try fixture.expectErrorReply(3, ErrorCode.authentication_required, missingCredentialMessage(std.testing.allocator, .gateway));
    try fixture.request(unknown_authenticate_line_4);
    try fixture.expectErrorReply(4, ErrorCode.invalid_params, "Unknown authentication method");
}

test "ACP initialize withholds the terminal login from a host that manages auth" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.state.cfg.auth_mode = .host_managed;

    try fixture.request(terminal_auth_initialize_line);
    try fixture.expectResultReply(1);
    const parsed = try fixture.reply(1);
    defer parsed.deinit();
    const methods = parsed.value.object.get("result").?.object.get("authMethods").?.array.items;
    try std.testing.expectEqual(@as(usize, 0), methods.len);
}

test "ACP authenticate takes the sign-in saved since initialize" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.keychain.hold_loads.store(false, .release);

    try fixture.request(initialize_line);
    try fixture.expectResultReply(1);
    try fixture.request(authenticate_line_3);
    try fixture.expectResultReply(3);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.api_key);
}

test "ACP local Google without OAuth client advertises key-only method and authenticate accepts only it" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    if (fixture.keychain.value) |value| secret.zeroAndFree(std.testing.allocator, value);
    fixture.keychain.value = null;
    fixture.state.cfg.provider_set.google.model_catalog = .{ .context = null, .fetch_fn = HeldKeychainFixture.FailingCatalog.fetch };
    fixture.state.cfg.provider_override = .google;
    fixture.state.cfg.model_override = "gemini-4-hydrogen";

    try fixture.request(terminal_auth_initialize_line);
    try fixture.expectResultReply(1);
    {
        const parsed = try fixture.reply(1);
        defer parsed.deinit();
        const methods = parsed.value.object.get("result").?.object.get("authMethods").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), methods.len);
        try std.testing.expectEqualStrings(acp_types.google_api_key_auth_method_id, methods[0].object.get("id").?.string);
        try std.testing.expectEqualStrings("terminal", methods[0].object.get("type").?.string);
    }

    try fixture.request(new_session_line_2);
    try fixture.expectErrorReply(2, ErrorCode.authentication_required, missingCredentialMessage(std.testing.allocator, .google));
    try fixture.request("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"authenticate\",\"params\":{\"methodId\":\"google-api-key\"}}");
    try fixture.expectErrorReply(3, ErrorCode.authentication_required, missingCredentialMessage(std.testing.allocator, .google));
    try fixture.request("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"authenticate\",\"params\":{\"methodId\":\"google\"}}");
    try fixture.expectErrorReply(4, ErrorCode.invalid_params, "Unknown authentication method");
    try fixture.request("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"authenticate\",\"params\":{\"methodId\":\"terminal-login\"}}");
    try fixture.expectErrorReply(5, ErrorCode.invalid_params, "Unknown authentication method");
}

test "a launch Keychain read that finds no fx login answers the prompt with auth_required and the login hint" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.state.cfg.model_override = "test-model";

    try fixture.request(app_initialize_line);
    try fixture.expectResultReply(1);
    try fixture.keychain.awaitLoadStarted();
    // The read is the session's sign-in, so the session opens before it ends.
    try fixture.request(new_session_line_2);
    try fixture.expectResultReply(2);
    const session_id = try fixture.sessionIdOf(2);
    defer alloc.free(session_id);
    // The login is gone by the time the Keychain answers, as after `fx logout`.
    fixture.keychain.forgetAll();
    fixture.keychain.release();
    try fixture.sessionRequest(3, "session/prompt", session_id, prompt_params);
    try fixture.expectErrorReply(3, ErrorCode.authentication_required, missingCredentialMessage(std.testing.allocator, .gateway));
}

test "an fx login that initialize reads from the Keychain for --fast starts the Token Pass check" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.keychain.hold_loads.store(false, .release);
    // `--fast` makes the reply wait for the read (`settleStartupCredential`).
    fixture.state.cfg.fast_override = true;

    try fixture.request(initialize_line);
    try fixture.expectResultReply(1);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.api_key);
    try std.testing.expect(fixture.state.token_pass_run != null);
}

test "a Keychain fx login that initialize reads for --fast and finds unusable still offers the terminal login" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.keychain.hold_loads.store(false, .release);
    // A login with no team sends no request, so it is no sign-in. A new
    // fx's sign-in saves it as the last login, which a new process takes.
    try HeldKeychainFixture.oauth_session.seedLoginForTest(alloc, &fixture.keychain, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"keychain-access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000," ++
        "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}");
    fixture.state.cfg.fast_override = true;

    try fixture.request(terminal_auth_initialize_line);
    try fixture.expectResultReply(1);
    const parsed = try fixture.reply(1);
    defer parsed.deinit();
    const methods = parsed.value.object.get("result").?.object.get("authMethods").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), methods.len);
    try fixture.request(new_session_line_2);
    try fixture.expectErrorReply(2, ErrorCode.authentication_required, missingCredentialMessage(std.testing.allocator, .gateway));
}

test "authenticate while the launch Keychain read still runs takes the login and starts the Token Pass check" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.request(initialize_line);
    try fixture.expectResultReply(1);
    try fixture.keychain.awaitLoadStarted();
    try std.testing.expect(fixture.state.token_pass_run == null);
    // The read `initialize` started stays held; the login `authenticate`
    // reads is answered at once.
    fixture.keychain.hold_loads.store(false, .release);
    try fixture.request(authenticate_line_3);
    try fixture.expectResultReply(3);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.api_key);
    try std.testing.expect(fixture.state.token_pass_run != null);
}

test "a request that a deferred Google Keychain read fails answers auth_required with the Google login" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.state.provider = .google;

    try answerDispatchFailure(&fixture.state, std.testing.allocator, .{ .integer = 5 }, error.GoogleSignInRequired);
    try fixture.expectErrorReply(5, ErrorCode.authentication_required, credentials.google_sign_in_required_message);
    try answerDispatchFailure(&fixture.state, std.testing.allocator, .{ .integer = 6 }, error.GoogleSessionDamaged);
    try fixture.expectErrorReply(6, ErrorCode.authentication_required, credentials.google_session_damaged_message);
}

test "EOF while a request waits for the Keychain read ends the request, and shutdown waits for the read" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.request(initialize_line);
    try fixture.expectResultReply(1);
    fixture.closeInput();
    try fixture.request(new_session_line_2);
    try fixture.expectErrorReply(2, ErrorCode.request_cancelled, "Request cancelled");
    try fixture.expectNoHeldReadWaitedOut();
    // The read goes on, and `deinit` waits for it and frees what it found.
    try std.testing.expect(fixture.state.startup_credential.?.read != null);
}

test "a cancel of the request that waits for the Keychain read ends it, and the next request takes that read" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture: HeldKeychainFixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.request(initialize_line);
    try fixture.sendInput("{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":2}}\n");
    try fixture.request(new_session_line_2);
    try fixture.expectErrorReply(2, ErrorCode.request_cancelled, "Request cancelled");
    try fixture.expectNoHeldReadWaitedOut();

    fixture.keychain.release();
    try fixture.request(new_session_line_3);
    try fixture.expectResultReply(3);
    try std.testing.expectEqualStrings("keychain-access", fixture.state.api_key);
    try std.testing.expectEqual(@as(usize, 1), fixture.keychain.load_calls);
}

test "ACP initialize answers while a slow skill directory loads, and a prompt sent at once sees every skill" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const FailingCatalog = struct {
        fn fetch(_: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            return .{ .failure = .{ .category = .transport } };
        }
    };
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    try home.dir.createDirPath(io, ".fx/skills/slow-skill");
    try home.dir.writeFile(io, .{
        .sub_path = ".fx/skills/slow-skill/SKILL.md",
        .data = "---\nname: slow-skill\ndescription: Found behind a slow directory.\n---\nbody\n",
    });
    try home.dir.createDirPath(io, "workspace");
    const home_path = try io_mod.dirRealpathAlloc(alloc, home.dir, ".");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, home.dir, "workspace");
    defer alloc.free(workspace_path);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home_path);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var slow: skill_runtime.SlowDiscovery = .{};
    slow.install();
    defer skill_runtime.SlowDiscovery.uninstall();

    var cfg = prompt_handler.testServerConfig();
    cfg.home_override = home_path;
    cfg.workspace_root_override = workspace_path;
    cfg.auth_mode = .host_managed;
    cfg.provider_set.gateway.model_catalog = .{ .context = null, .fetch_fn = FailingCatalog.fetch, .reports_connection = true };
    var state = ServerState{
        .alloc = alloc,
        .cfg = cfg,
        .writer = jsonrpc.Writer.initCallback(null, Discard.write),
    };
    defer state.deinit();
    // Runs before `state.deinit`, which ends a load the directory still holds.
    defer slow.release();
    var msg = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    defer jsonrpc.freeMessage(alloc, &msg);
    state.handled_request = &msg;
    defer state.handled_request = null;

    try handleInitialize(&state, alloc, &msg);
    try std.testing.expect(state.initialized);
    if (slow.timed_out.load(.acquire)) {
        std.debug.print("the initialize reply waited {d} ms for the slow skill directory\n", .{skill_runtime.SlowDiscovery.hold_limit_ms});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 0), state.skills.items.len);

    // The directory answers; a prompt sent now waits for the whole load.
    slow.release();
    try awaitSkills(&state);
    var catalog = state.skills.acquireCatalog();
    defer catalog.deinit();
    const found = for (catalog.items) |skill| {
        if (std.mem.eql(u8, skill.name, "slow-skill")) break true;
    } else false;
    try std.testing.expect(found);
}

test "a session's skills, loaded while the launch folder's still load, are the ones its prompt sees" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    for ([_][]const u8{ "launch", "session" }) |name| {
        var dir_buf: [64]u8 = undefined;
        const dir = try std.mem.print(&dir_buf, "{s}/.fx/skills/{s}-skill", .{ name, name });
        try home.dir.createDirPath(io, dir);
        var path_buf: [96]u8 = undefined;
        var data_buf: [128]u8 = undefined;
        try home.dir.writeFile(io, .{
            .sub_path = try std.mem.print(&path_buf, "{s}/SKILL.md", .{dir}),
            .data = try std.mem.print(&data_buf, "---\nname: {s}-skill\ndescription: A project skill.\n---\nbody\n", .{name}),
        });
    }
    const home_path = try io_mod.dirRealpathAlloc(alloc, home.dir, ".");
    defer alloc.free(home_path);
    const launch_root = try io_mod.dirRealpathAlloc(alloc, home.dir, "launch");
    defer alloc.free(launch_root);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home_path);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var slow: skill_runtime.SlowDiscovery = .{};
    slow.install();
    defer skill_runtime.SlowDiscovery.uninstall();

    var state = ServerState{
        .alloc = alloc,
        .cfg = prompt_handler.testServerConfig(),
        .writer = jsonrpc.Writer.init(),
        .workspace_root = try io_mod.dirRealpathAlloc(alloc, home.dir, "session"),
    };
    defer state.deinit();
    defer slow.release();

    // `initialize` started the launch folder's load, and the directory holds it.
    try startSkillsLoad(&state, launch_root);
    // A session for another folder starts its own load before the first ends.
    try startSkillsLoad(&state, state.workspace_root);
    slow.release();
    try awaitSkills(&state);

    var catalog = state.skills.acquireCatalog();
    defer catalog.deinit();
    var names: [2]bool = .{ false, false };
    for (catalog.items) |skill| {
        if (std.mem.eql(u8, skill.name, "launch-skill")) names[0] = true;
        if (std.mem.eql(u8, skill.name, "session-skill")) names[1] = true;
    }
    try std.testing.expect(!names[0]);
    try std.testing.expect(names[1]);
}

/// Tests only: writes the project skill `<folder>-skill` in `<folder>` under
/// `home`.
fn writeFolderSkillForTest(home: std.Io.Dir, folder: []const u8) !void {
    const io = io_mod.getIo();
    var dir_buf: [64]u8 = undefined;
    const dir = try std.mem.print(&dir_buf, "{s}/.fx/skills/{s}-skill", .{ folder, folder });
    try home.createDirPath(io, dir);
    var path_buf: [96]u8 = undefined;
    var data_buf: [128]u8 = undefined;
    try home.writeFile(io, .{
        .sub_path = try std.mem.print(&path_buf, "{s}/SKILL.md", .{dir}),
        .data = try std.mem.print(&data_buf, "---\nname: {s}-skill\ndescription: A project skill.\n---\nbody\n", .{folder}),
    });
}

/// Tests only: whether the server's skills hold one named `name`.
fn hasSkillForTest(state: *ServerState, name: []const u8) bool {
    var catalog = state.skills.acquireCatalog();
    defer catalog.deinit();
    for (catalog.items) |skill| {
        if (std.mem.eql(u8, skill.name, name)) return true;
    }
    return false;
}

test "a session's skills load before its first prompt when the launch folder's load already ended" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    try writeFolderSkillForTest(home.dir, "launch");
    try writeFolderSkillForTest(home.dir, "session");
    const home_path = try io_mod.dirRealpathAlloc(alloc, home.dir, ".");
    defer alloc.free(home_path);
    const launch_root = try io_mod.dirRealpathAlloc(alloc, home.dir, "launch");
    defer alloc.free(launch_root);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home_path);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var state = ServerState{
        .alloc = alloc,
        .cfg = prompt_handler.testServerConfig(),
        .writer = jsonrpc.Writer.init(),
        .workspace_root = try io_mod.dirRealpathAlloc(alloc, home.dir, "session"),
    };
    defer state.deinit();

    // `initialize`'s load of the launch folder ended, and no request took it.
    try startSkillsLoad(&state, launch_root);
    state.skills.joinRefreshForTest();
    try startSkillsLoad(&state, state.workspace_root);
    // The client sends nothing until its prompt; the session's folder loads meanwhile.
    state.skills.joinRefreshForTest();
    try std.testing.expectEqualStrings(state.workspace_root, state.skills.refreshRootForTest() orelse "");
    try awaitSkills(&state);
    try std.testing.expect(hasSkillForTest(&state, "session-skill"));
    try std.testing.expect(!hasSkillForTest(&state, "launch-skill"));
}

test "a prompt after a failed skills load and a failed fallback load loads the skills again" {
    const alloc = std.testing.allocator;
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    try writeFolderSkillForTest(home.dir, "session");
    const home_path = try io_mod.dirRealpathAlloc(alloc, home.dir, ".");
    defer alloc.free(home_path);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home_path);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    // The load beside the request loop fails, then the prompt's own load.
    var failing: skill_runtime.FailingDiscovery = .{ .remaining = .init(2) };
    failing.install();
    defer skill_runtime.FailingDiscovery.uninstall();
    var state = ServerState{
        .alloc = alloc,
        .cfg = prompt_handler.testServerConfig(),
        .writer = jsonrpc.Writer.init(),
        .workspace_root = try io_mod.dirRealpathAlloc(alloc, home.dir, "session"),
    };
    defer state.deinit();

    try startSkillsLoad(&state, state.workspace_root);
    try std.testing.expectError(error.OutOfMemory, awaitSkills(&state));
    try std.testing.expect(!hasSkillForTest(&state, "session-skill"));
    // The next prompt tries again.
    try awaitSkills(&state);
    try std.testing.expect(hasSkillForTest(&state, "session-skill"));
}

test "a session whose skills load cannot start gets its own folder's skills at the next prompt" {
    const alloc = std.testing.allocator;
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    try writeFolderSkillForTest(home.dir, "launch");
    try writeFolderSkillForTest(home.dir, "session");
    const home_path = try io_mod.dirRealpathAlloc(alloc, home.dir, ".");
    defer alloc.free(home_path);
    const launch_root = try io_mod.dirRealpathAlloc(alloc, home.dir, "launch");
    defer alloc.free(launch_root);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home_path);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var state = ServerState{
        .alloc = alloc,
        .cfg = prompt_handler.testServerConfig(),
        .writer = jsonrpc.Writer.init(),
        .workspace_root = try io_mod.dirRealpathAlloc(alloc, home.dir, "session"),
    };
    defer state.deinit();

    try startSkillsLoad(&state, launch_root);
    state.skills.joinRefreshForTest();
    // The session folder's load cannot start a thread, at the rebind or when
    // the first prompt starts it; the prompt that sees that may fail.
    skill_runtime.failNextRefreshStartForTest();
    defer skill_runtime.resetRefreshStartFailureForTest();
    startSkillsLoad(&state, state.workspace_root) catch {}; // The prompt below must recover either way.
    awaitSkills(&state) catch {}; // Only the next prompt's skills are checked.
    try awaitSkills(&state);
    try std.testing.expect(hasSkillForTest(&state, "session-skill"));
    try std.testing.expect(!hasSkillForTest(&state, "launch-skill"));
}

/// Tests only: binds the workspace `params` asks for, as a session setup does.
fn bindForTest(state: *ServerState, params: []const u8) !bool {
    var binding = (try workspace_binding.prepare(state, state.alloc, params)) orelse return false;
    defer binding.deinit(state.alloc);
    try workspace_binding.commit(state, &binding);
    return true;
}

test "each session's additionalDirectories give that session alone their skills" {
    const alloc = std.testing.allocator;
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    for ([_][]const u8{ "work", "one", "two" }) |folder| try writeFolderSkillForTest(home.dir, folder);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home_path = try io_mod.dirRealpathAlloc(arena, home.dir, ".");
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home_path);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var state = ServerState{
        .alloc = alloc,
        .cfg = prompt_handler.testServerConfig(),
        .writer = jsonrpc.Writer.init(),
        .workspace_root = try io_mod.dirRealpathAlloc(alloc, home.dir, "work"),
        .launch_workspace_root = try io_mod.dirRealpathAlloc(alloc, home.dir, "work"),
    };
    defer state.deinit();
    const none = try arena.print("{{\"cwd\":\"{s}/work\"}}", .{home_path});
    const one = try arena.print("{{\"cwd\":\"{s}/work\",\"additionalDirectories\":[\"{s}/one\"]}}", .{ home_path, home_path });
    const two = try arena.print("{{\"additionalDirectories\":[\"{s}/two\"]}}", .{home_path});

    try std.testing.expect(workspace_binding.acceptsAdditionalDirectories(&state));
    try std.testing.expect(!try bindForTest(&state, none));
    try startSkillsLoad(&state, state.workspace_root);
    try std.testing.expect(try bindForTest(&state, one));
    try awaitSkills(&state);
    try std.testing.expect(hasSkillForTest(&state, "work-skill") and hasSkillForTest(&state, "one-skill"));
    try std.testing.expect(state.workspace_access.scope(state.workspace_root).contains(try arena.print("{s}/one/file", .{home_path})));
    // The same list keeps the workspace.
    try std.testing.expect(!try bindForTest(&state, one));

    // A load that fails falls back to the same directories.
    var failing: skill_runtime.FailingDiscovery = .{ .remaining = .init(1) };
    failing.install();
    defer skill_runtime.FailingDiscovery.uninstall();
    try std.testing.expect(try bindForTest(&state, two));
    try awaitSkills(&state);
    try std.testing.expect(hasSkillForTest(&state, "two-skill") and !hasSkillForTest(&state, "one-skill"));

    // A restore whose cwd is gone takes its own list.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, one, .{});
    var launch = (try workspace_binding.prepareLaunchFolder(&state, alloc, parsed)).?;
    defer launch.deinit(alloc);
    try workspace_binding.commit(&state, &launch);
    try awaitSkills(&state);
    try std.testing.expect(hasSkillForTest(&state, "one-skill") and !hasSkillForTest(&state, "two-skill"));

    try std.testing.expect(try bindForTest(&state, none));
    try awaitSkills(&state);
    try std.testing.expect(hasSkillForTest(&state, "work-skill") and !hasSkillForTest(&state, "one-skill"));
    try std.testing.expectEqual(@as(usize, 0), state.workspace_access.entries.len);

    state.cfg.workspace_root_override = home_path;
    try std.testing.expect(!workspace_binding.acceptsAdditionalDirectories(&state));
    try std.testing.expect(!try bindForTest(&state, one));
}

test "startSkillsLoad under the minimal kernel starts no load and touches no skills" {
    const alloc = std.testing.allocator;
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    try home.dir.createDirPath(io_mod.getIo(), "session/.fx/skills");
    const home_path = try io_mod.dirRealpathAlloc(alloc, home.dir, ".");
    defer alloc.free(home_path);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home_path);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var state = ServerState{
        .alloc = alloc,
        .cfg = prompt_handler.testServerConfig(),
        .writer = jsonrpc.Writer.init(),
        .workspace_root = try io_mod.dirRealpathAlloc(alloc, home.dir, "session"),
    };
    defer state.deinit();
    state.cfg.minimal_kernel = true;

    try startSkillsLoad(&state, state.workspace_root);
    try std.testing.expect(!state.skills.refreshActive());
    try std.testing.expectEqual(@as(usize, 0), state.skills.dir.len);
}

test "ACP initialize reads the fx login once when settings prefer a sign-in of another provider" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const oauth_session = @import("../core/auth/oauth_session.zig");
    const alloc = std.testing.allocator;
    const FailingCatalog = struct {
        fn fetch(_: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            return .{ .failure = .{ .category = .transport } };
        }
    };
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    var home: @import("../core/auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    // The Gateway reads a Codex preference as none, as `initialize` asks it to.
    try home.tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = ".fx/settings.json",
        .data = "{\"provider\":\"gateway\",\"credential_source\":\"chatgpt_subscription\"}",
    });
    const login = "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"keychain-access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000," ++
        "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_fixture\"}";
    var keychain: oauth_session.FakeOAuthKeychain = .{ .alloc = alloc };
    defer keychain.deinit();
    keychain.install();
    try oauth_session.seedLoginForTest(alloc, &keychain, login);
    defer oauth_session.FakeOAuthKeychain.uninstall();
    defer @import("../core/gateway/token_pass_team.zig").clear();

    var cfg = prompt_handler.testServerConfig();
    cfg.provider_set.gateway.model_catalog = .{ .context = null, .fetch_fn = FailingCatalog.fetch, .reports_connection = true };
    cfg.provider_set.gateway.credits = gateway_provider.unavailable_credits_provider;
    var state = ServerState{
        .alloc = alloc,
        .cfg = cfg,
        .writer = jsonrpc.Writer.initCallback(null, Discard.write),
    };
    defer state.deinit();
    var msg = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    defer jsonrpc.freeMessage(alloc, &msg);
    state.handled_request = &msg;
    defer state.handled_request = null;

    try handleInitialize(&state, alloc, &msg);
    try std.testing.expect(state.initialized);
    // The first use takes the read `initialize` started.
    try settleStartupCredential(&state);
    try std.testing.expectEqualStrings("keychain-access", state.api_key);
    try std.testing.expectEqual(@as(usize, 1), keychain.load_calls);
}

test "ACP initialize reads session.notices as advertised only for an object" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { capabilities: []const u8, advertised: bool }{
        .{ .capabilities = "{\"session\":{\"notices\":{}}}", .advertised = true },
        .{ .capabilities = "{\"session\":{\"notices\":{\"_meta\":{}}}}", .advertised = true },
        .{ .capabilities = "{}", .advertised = false },
        .{ .capabilities = "{\"session\":null}", .advertised = false },
        .{ .capabilities = "{\"session\":{}}", .advertised = false },
        .{ .capabilities = "{\"session\":{\"notices\":null}}", .advertised = false },
        .{ .capabilities = "{\"session\":{\"notices\":false}}", .advertised = false },
        .{ .capabilities = "{\"session\":{\"notices\":true}}", .advertised = false },
        .{ .capabilities = "{\"session\":{\"notices\":\"yes\"}}", .advertised = false },
        .{ .capabilities = "{\"session\":{\"notices\":[]}}", .advertised = false },
    };
    for (cases) |case| {
        const params = try alloc.print("{{\"protocolVersion\":1,\"clientCapabilities\":{s}}}", .{case.capabilities});
        defer alloc.free(params);
        const request = try parseInitializeRequest(alloc, params, false);
        std.testing.expectEqual(case.advertised, request.client_notices) catch |err| {
            std.debug.print("capabilities: {s}\n", .{case.capabilities});
            return err;
        };
    }
}

test "ACP permission responses map canonical option ids" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, expected: types.ToolPermissionDecision }{
        .{ .json = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}", .expected = .once },
        .{ .json = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_always\"}}", .expected = .always },
        .{ .json = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"reject_once\"}}", .expected = .deny },
        .{ .json = "{\"outcome\":{\"outcome\":\"cancelled\"}}", .expected = .deny },
    };
    for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, parsePermissionDecision(parsed.value).?);
    }
    const malformed_cases = [_][]const u8{
        "{\"outcome\":{\"outcome\":\"selected\"}}",
        "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_forever\"}}",
        "{\"outcome\":{\"outcome\":\"granted\"}}",
        "{\"outcome\":\"selected\"}",
        "{}",
        "[]",
    };
    for (malformed_cases) |json| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expect(parsePermissionDecision(parsed.value) == null);
    }
}

test "an ACP steer that cuts the reply short is no turn cancel, and the client's cancel is" {
    const alloc = std.testing.allocator;
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(null, Discard.write),
    };
    state.cfg.minimal_kernel = true;
    defer state.pending_outbound.deinit(alloc);
    state.active_session = .{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = "default",
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .turn_settings = .{ .max_tool_result_bytes = 0 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    const session = &state.active_session.?;
    session.steering.open(alloc);
    defer session.steering.deinit(alloc);
    _ = session.steering.notePhase(1, .reply, &session.cancel_flag);
    try session.steering.enqueue(alloc, "use tabs");
    try std.testing.expect(session.steering.claimInterrupt(&session.cancel_flag));
    try std.testing.expect(session.cancel_flag.load(.seq_cst));
    // The turn's workspace captures keep running (D98).
    try std.testing.expect(!session.turn_cancel.load(.seq_cst));
    handleCancel(&state, false);
    try std.testing.expect(session.turn_cancel.load(.seq_cst));
}

test "a session/cancel after a close was taken neither marks nor cancels the turn the close leaves open" {
    const alloc = std.testing.allocator;
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(null, Discard.write),
    };
    state.cfg.minimal_kernel = true;
    defer state.pending_outbound.deinit(alloc);
    state.active_session = .{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = "default",
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .turn_settings = .{ .max_tool_result_bytes = 0 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    // Only its presence is read.
    var prompt: ActivePrompt = undefined;
    state.active_prompt = &prompt;
    closer.resetForTest();
    defer closer.resetForTest();
    closer.claimClose();
    try std.testing.expect(!handleUserCancel(&state));
    const session = &state.active_session.?;
    try std.testing.expect(!session.turn_marks.requested(session.prompt_turn));
    try std.testing.expect(!session.turn_cancel.load(.seq_cst));
    try std.testing.expect(!session.cancel_flag.load(.seq_cst));
}

// `tests/tla/sdk/CancelMark.tla` `HearCancel` and `CancelEnd`: planted bug
// AbortFirst.
test "a host's cancel aborts its open request only after fx marks the turn cancelling and sets its cancel flags" {
    const alloc = std.testing.allocator;
    const Discard = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    // The host's journal and its fetch bridge: an abort records what the
    // host held then.
    const Host = struct {
        appended: std.ArrayList(u8) = .empty,
        session: ?*const ActiveSessionState = null,
        aborts: usize = 0,
        marked_at_abort: bool = false,
        cancelled_at_abort: bool = false,

        fn append(raw: *anyopaque, _: Allocator, params_json: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.appended.appendSlice(std.testing.allocator, params_json);
        }

        fn flush(_: *anyopaque, _: Allocator, _: []const u8) !void {}

        fn abortFetch(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.aborts += 1;
            self.marked_at_abort = std.mem.find(u8, self.appended.items, "\"type\":\"turn_cancelling\"") != null;
            const session = self.session.?;
            self.cancelled_at_abort = session.cancel_flag.load(.seq_cst) and session.turn_cancel.load(.seq_cst);
        }
    };
    var host: Host = .{};
    defer host.appended.deinit(alloc);
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(null, Discard.write),
    };
    state.cfg.minimal_kernel = true;
    state.cfg.host_fetch_abort = .{ .context = &host, .abort_fn = Host.abortFetch };
    defer state.pending_outbound.deinit(alloc);
    state.active_session = .{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = "default",
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .turn_settings = .{ .max_tool_result_bytes = 0 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    const session = &state.active_session.?;
    session.steering.open(alloc);
    defer session.steering.deinit(alloc);
    try session.sink.openJournalForTest(alloc, "session", .{ .context = &host, .append_fn = Host.append, .flush_fn = Host.flush }, false);
    defer session.sink.close();
    // The turn's progress is on record, so its mark goes.
    session.sink.openProgressForTest();
    host.session = session;
    // Only its presence is read.
    var prompt: ActivePrompt = undefined;
    state.active_prompt = &prompt;
    closer.resetForTest();
    defer closer.resetForTest();

    try std.testing.expect(handleUserCancel(&state));
    try std.testing.expectEqual(@as(usize, 1), host.aborts);
    try std.testing.expect(host.marked_at_abort);
    try std.testing.expect(host.cancelled_at_abort);
}

test "a session/cancel request after a close was taken gets an error that fx is closing, never success" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        var bytes: std.ArrayList(u8) = .empty;
        fn write(_: ?*anyopaque, frame: []const u8) !void {
            try bytes.appendSlice(std.testing.allocator, frame);
        }
    };
    defer Capture.bytes.deinit(alloc);
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(null, Capture.write),
    };
    state.cfg.minimal_kernel = true;
    state.initialized = true;
    defer state.pending_outbound.deinit(alloc);
    state.active_session = .{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = "default",
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .turn_settings = .{ .max_tool_result_bytes = 0 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    closer.resetForTest();
    defer closer.resetForTest();
    closer.claimClose();
    var msg = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"session\"}}");
    defer jsonrpc.freeMessage(alloc, &msg);
    try dispatch(&state, alloc, &msg);
    const reply = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, Capture.bytes.items, "\n"), .{});
    defer reply.deinit();
    try std.testing.expectEqual(@as(i64, 99), reply.value.object.get("id").?.integer);
    try std.testing.expect(reply.value.object.get("result") == null);
    try std.testing.expectEqual(ErrorCode.request_cancelled, reply.value.object.get("error").?.object.get("code").?.integer);
    try std.testing.expect(!state.active_session.?.turn_cancel.load(.seq_cst));
}

test "ACP outbound waiters resolve to deny on cancellation" {
    const Capture = struct {
        saw_request_cancellation: bool = false,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, frame, "\"method\":\"$/cancel_request\"") != null and
                std.mem.find(u8, frame, "\"requestId\":3") != null)
            {
                self.saw_request_cancellation = true;
            }
        }
    };
    var capture = Capture{};
    var state = ServerState{
        .alloc = std.testing.allocator,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(&capture, Capture.write),
    };
    defer state.pending_outbound.deinit(state.alloc);

    const id = beginPermissionRequest(&state) orelse return error.TestExpectedEqual;
    const concurrent = beginPermissionRequest(&state) orelse return error.TestExpectedEqual;

    cancelPendingOutbound(&state, false);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionDecision(&state, id));
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionDecision(&state, concurrent));
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());

    const second = beginPermissionRequest(&state) orelse return error.TestExpectedEqual;
    try std.testing.expect(second != id);
    cancelPermissionRequest(&state, second);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionDecision(&state, second));
    try std.testing.expect(capture.saw_request_cancellation);
}

test "ACP outbound responses correlate out of order and ignore unknown ids" {
    const alloc = std.testing.allocator;
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
    };
    defer state.pending_outbound.deinit(alloc);

    const first = (try beginOutboundRequest(&state, .elicitation)).?;
    const second = (try beginOutboundRequest(&state, .elicitation)).?;
    handleClientResponse(&state, alloc, &.{
        .id = .{ .integer = @intCast(second) },
        .result_raw = "{\"action\":\"decline\"}",
    });
    handleClientResponse(&state, alloc, &.{
        .id = .{ .integer = 9999 },
        .result_raw = "{\"action\":\"accept\"}",
    });
    handleClientResponse(&state, alloc, &.{
        .id = .{ .integer = @intCast(first) },
        .result_raw = "{\"action\":\"cancel\"}",
    });

    var second_response = awaitOutboundResponse(&state, second, .elicitation).?;
    defer second_response.deinit(alloc);
    try std.testing.expectEqualStrings("{\"action\":\"decline\"}", second_response.result_json.?);
    var first_response = awaitOutboundResponse(&state, first, .elicitation).?;
    defer first_response.deinit(alloc);
    try std.testing.expectEqualStrings("{\"action\":\"cancel\"}", first_response.result_json.?);
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
}

test "ACP outbound requests return ids across kinds and cancel existing waiters on handleCancel" {
    const alloc = std.testing.allocator;
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
    };
    defer state.pending_outbound.deinit(alloc);

    const permission_id = (try beginOutboundRequest(&state, .permission)).?;
    const host_tool_id = (try beginOutboundRequest(&state, .host_tool)).?;
    const journal_id = (try beginOutboundRequest(&state, .journal)).?;
    try std.testing.expect(permission_id != host_tool_id);
    try std.testing.expect(host_tool_id != journal_id);

    handleCancel(&state, false);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionDecision(&state, permission_id));

    var host_tool_response = awaitOutboundResponse(&state, host_tool_id, .host_tool).?;
    defer host_tool_response.deinit(alloc);
    try std.testing.expect(host_tool_response.cancelled);

    var journal_response = awaitOutboundResponse(&state, journal_id, .journal).?;
    defer journal_response.deinit(alloc);
    try std.testing.expect(journal_response.cancelled);
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
}

test "ACP closeOutboundOnEof blocks new outbound requests while cancelling waiting ones" {
    const alloc = std.testing.allocator;
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
    };
    defer state.pending_outbound.deinit(alloc);

    const waiting_permission = (try beginOutboundRequest(&state, .permission)).?;
    const waiting_host_tool = (try beginOutboundRequest(&state, .host_tool)).?;
    closeOutboundOnEof(&state);
    try std.testing.expect(outboundClosedOrCancelled(&state));
    try std.testing.expect((try beginOutboundRequest(&state, .permission)) == null);
    try std.testing.expect((try beginOutboundRequest(&state, .host_tool)) == null);
    try std.testing.expect((try beginOutboundRequest(&state, .journal)) == null);

    handleCancel(&state, false);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionDecision(&state, waiting_permission));
    var host_tool_response = awaitOutboundResponse(&state, waiting_host_tool, .host_tool).?;
    defer host_tool_response.deinit(alloc);
    try std.testing.expect(host_tool_response.cancelled);
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
}

test "ACP session cancel_flag blocks new outbound requests until a new prompt clears it" {
    const Capture = struct {
        saw_cancel: bool = false,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, frame, "\"$/cancel_request\"") != null) {
                self.saw_cancel = true;
            }
        }
    };
    const alloc = std.testing.allocator;
    var capture = Capture{};
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(&capture, Capture.write),
    };
    defer state.pending_outbound.deinit(alloc);
    state.active_session = .{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = "ask",
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .turn_settings = .{ .max_tool_result_bytes = 0 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
        .cancel_flag = std.atomic.Value(bool).init(false),
    };

    const before_cancel = (try beginOutboundRequest(&state, .permission)).?;
    handleCancel(&state, true);
    try std.testing.expect(capture.saw_cancel);
    try std.testing.expect(!state.outbound_closed);
    try std.testing.expect(outboundClosedOrCancelled(&state));
    try std.testing.expect((try beginOutboundRequest(&state, .permission)) == null);
    try std.testing.expect((try beginOutboundRequest(&state, .host_tool)) == null);
    try std.testing.expect((try beginOutboundRequest(&state, .journal)) == null);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, awaitPermissionDecision(&state, before_cancel));

    state.active_session.?.cancel_flag.store(false, .seq_cst);
    state.active_session.?.turn_cancel.store(false, .seq_cst);
    try std.testing.expect(!outboundClosedOrCancelled(&state));
    const after_reset = (try beginOutboundRequest(&state, .permission)).?;
    handleClientResponse(&state, alloc, &.{
        .id = .{ .integer = @intCast(after_reset) },
        .result_raw = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}",
    });
    try std.testing.expectEqual(types.ToolPermissionDecision.once, awaitPermissionDecision(&state, after_reset));
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
}

test "ACP steering-only interrupt does not block outbound journal requests" {
    const alloc = std.testing.allocator;
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
    };
    state.cfg.minimal_kernel = true;
    defer state.pending_outbound.deinit(alloc);
    state.active_session = .{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = "ask",
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .turn_settings = .{ .max_tool_result_bytes = 0 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    const session = &state.active_session.?;
    session.steering.open(alloc);
    defer session.steering.deinit(alloc);
    _ = session.steering.noteToolsPhaseEnded(1, &session.cancel_flag);
    try session.steering.enqueueInput(alloc, "keep going", "steer-1");
    try std.testing.expect(session.steering.claimInterrupt(&session.cancel_flag));
    try std.testing.expect(session.cancel_flag.load(.seq_cst));
    try std.testing.expect(!session.turn_cancel.load(.seq_cst));
    try std.testing.expect(!outboundClosedOrCancelled(&state));

    const journal_id = (try beginOutboundRequest(&state, .journal)).?;
    handleCancel(&state, false);
    try std.testing.expect(outboundClosedOrCancelled(&state));
    try std.testing.expect((try beginOutboundRequest(&state, .journal)) == null);
    var response = awaitOutboundResponse(&state, journal_id, .journal).?;
    defer response.deinit(alloc);
    try std.testing.expect(response.cancelled);
}

test "ACP legacy URL publication owns partial allocations" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            var state = ServerState{
                .alloc = alloc,
                .cfg = undefined,
                .writer = jsonrpc.Writer.init(),
            };
            defer {
                clearPendingLegacyUrls(&state);
                state.pending_legacy_urls.deinit(alloc);
            }
            const reserved = try reserveLegacyUrl(
                &state,
                .{
                    .wire = .legacy_mcp_2025_11,
                    .server_name = "fixture",
                    .operation = .{ .tools_call = "echo" },
                    .connection_generation = 1,
                    .client_generation = 1,
                    .catalog_generation = 1,
                    .request_generation = 1,
                    .auth_generation = 1,
                    .deadline_ms = 1,
                },
                "legacy-id",
                "acp-id",
                "session-id",
                "tool-call-id",
            );
            try std.testing.expect(reserved);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{});
}

test "ACP legacy URL state requires consent and completion" {
    const alloc = std.testing.allocator;
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
    };
    defer {
        clearPendingLegacyUrls(&state);
        state.pending_legacy_urls.deinit(alloc);
    }
    const origin = tool_mcp_runtime.InputOrigin{
        .wire = .legacy_mcp_2025_11,
        .server_name = "fixture",
        .operation = .{ .tools_call = "echo" },
        .runtime_generation = 1,
        .connection_generation = 1,
        .client_generation = 2,
        .catalog_generation = 3,
        .request_generation = 4,
        .auth_generation = 5,
        .deadline_ms = std.math.maxInt(i64),
    };
    try std.testing.expect(try reserveLegacyUrl(
        &state,
        origin,
        "early",
        "acp-early",
        "session",
        "call",
    ));
    const sink = legacyUrlCompletionSink(&state);
    _ = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "early",
        .runtime_generation = 1,
        .connection_generation = 0,
        .client_generation = 1,
        .auth_generation = 4,
    });
    try std.testing.expectEqual(@as(usize, 1), state.pending_legacy_urls.items.len);
    try std.testing.expect(!state.pending_legacy_urls.items[0].completed);
    _ = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "early",
        .runtime_generation = 2,
        .connection_generation = 1,
        .client_generation = 2,
        .auth_generation = 5,
    });
    try std.testing.expectEqual(@as(usize, 1), state.pending_legacy_urls.items.len);
    try std.testing.expect(!state.pending_legacy_urls.items[0].completed);
    _ = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "early",
        .runtime_generation = 1,
        .connection_generation = 1,
        .client_generation = 2,
        .auth_generation = 5,
    });
    try std.testing.expectEqual(@as(usize, 1), state.pending_legacy_urls.items.len);
    try std.testing.expect(state.pending_legacy_urls.items[0].completed);
    try std.testing.expect(!state.pending_legacy_urls.items[0].accepted);
    removeLegacyUrl(&state, "acp-early");
    try std.testing.expectEqual(@as(usize, 0), state.pending_legacy_urls.items.len);

    try std.testing.expect(try reserveLegacyUrl(
        &state,
        origin,
        "late",
        "acp-late",
        "session",
        "call",
    ));
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlAcceptTransition.awaiting_completion,
        acceptLegacyUrl(&state, origin, "acp-late"),
    );
    try std.testing.expect(state.pending_legacy_urls.items[0].accepted);
    try std.testing.expect(!state.pending_legacy_urls.items[0].completed);
    removeLegacyUrl(&state, "acp-late");

    try std.testing.expect(try reserveLegacyUrl(
        &state,
        origin,
        "publish",
        "acp-publish",
        "session",
        "call",
    ));
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlAcceptTransition.awaiting_completion,
        acceptLegacyUrl(&state, origin, "acp-publish"),
    );
    const publication = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "publish",
        .runtime_generation = 1,
        .connection_generation = 1,
        .client_generation = 2,
        .auth_generation = 5,
    }).consumed.?;
    defer alloc.free(publication);
    try std.testing.expectEqualStrings("acp-publish", publication);
    try std.testing.expectEqual(@as(usize, 0), state.pending_legacy_urls.items.len);

    try std.testing.expect(try reserveLegacyUrl(
        &state,
        origin,
        "old-a",
        "acp-old-a",
        "session",
        "call",
    ));
    try std.testing.expect(try reserveLegacyUrl(
        &state,
        origin,
        "old-b",
        "acp-old-b",
        "session",
        "call",
    ));
    var refreshed_catalog = origin;
    refreshed_catalog.catalog_generation = 4;
    try std.testing.expect(!try reserveLegacyUrl(
        &state,
        refreshed_catalog,
        "old-a",
        "acp-old-a-refresh",
        "session",
        "call",
    ));
    try std.testing.expectEqual(@as(usize, 2), state.pending_legacy_urls.items.len);
    var recovered = origin;
    recovered.runtime_generation = 2;
    recovered.catalog_generation = 4;
    try std.testing.expect(try reserveLegacyUrl(
        &state,
        recovered,
        "old-a",
        "acp-new",
        "session",
        "call",
    ));
    try std.testing.expectEqual(@as(usize, 1), state.pending_legacy_urls.items.len);
    try std.testing.expectEqual(@as(u64, 2), state.pending_legacy_urls.items[0].binding.runtime_generation);
    try std.testing.expectEqual(@as(u64, 1), state.pending_legacy_urls.items[0].binding.connection_generation);
    removeLegacyUrl(&state, "acp-old-a");
    try std.testing.expectEqual(@as(usize, 1), state.pending_legacy_urls.items.len);
    try std.testing.expectEqualStrings("acp-new", state.pending_legacy_urls.items[0].acp_id);
    removeLegacyUrl(&state, "acp-new");
}

test "ACP ultrafast writes preserve v2 baselines across other preference changes" {
    const alloc = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    const v2 = try session_adapter.Session.create(alloc, &store, home, .acp, .{
        .preferences = .{ .model = @constCast("old-model"), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer v2.close();
    var active: ActiveSessionState = undefined;
    active.session_write_mutex = .init;
    active.session_rt.initInto(4);
    defer active.session_rt.deinit(alloc);
    active.sink = .{ .v2 = v2 };
    active.run_sources = .{};
    active.model = try alloc.dupe(u8, "old-model");
    defer alloc.free(active.model);
    active.provider = .gateway;
    active.turn_settings.effort = .auto;
    active.turn_settings.fast_mode = false;
    active.turn_settings.ultrafast_mode = false;
    try commitActiveSessionUltrafast(alloc, &active, true);
    try std.testing.expect(active.turn_settings.ultrafast_mode);
    active.turn_settings.ultrafast_mode = false;
    try commitActiveSessionModel(alloc, &active, "new-model");
    try commitActiveSessionProvider(alloc, &active, .codex, "child-model");
    try commitActiveSessionEffort(alloc, &active, .literal("high"));
    {
        var preferences = try v2.currentPreferences(alloc);
        defer preferences.deinit(alloc);
        try std.testing.expect(preferences.ultrafast_mode);
        try std.testing.expectEqualStrings("child-model", preferences.model);
        try std.testing.expectEqual(model_provider.ProviderId.codex, preferences.provider);
        try std.testing.expectEqualStrings("high", preferences.effort.label());
    }
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, commitActiveSessionUltrafast(failing.allocator(), &active, false));
    try std.testing.expect(!active.turn_settings.ultrafast_mode);
    {
        var preferences = try v2.currentPreferences(alloc);
        defer preferences.deinit(alloc);
        try std.testing.expect(preferences.ultrafast_mode);
    }
    try commitActiveSessionUltrafast(alloc, &active, false);
    var preferences = try v2.currentPreferences(alloc);
    defer preferences.deinit(alloc);
    try std.testing.expect(!preferences.ultrafast_mode);
    try std.testing.expect(!active.turn_settings.ultrafast_mode);
}

test "ACP keeps a model the client picks on FX_PROVIDER's provider only once the client picks that provider" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    const v2 = try session_adapter.Session.create(alloc, &store, home, .acp, .{
        .preferences = .{ .model = @constCast("settings-model"), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer v2.close();
    var active: ActiveSessionState = undefined;
    active.session_write_mutex = .init;
    active.session_rt.initInto(4);
    defer active.session_rt.deinit(alloc);
    active.sink = .{ .v2 = v2 };
    // The session runs on FX_PROVIDER's provider.
    active.run_sources = .{ .provider = .env };
    active.model = try alloc.dupe(u8, "env-provider-model");
    defer alloc.free(active.model);
    active.provider = .codex;
    active.turn_settings.effort = .auto;
    active.turn_settings.fast_mode = false;
    active.turn_settings.ultrafast_mode = false;
    const expectKept = struct {
        fn expect(log: *session_adapter.Session, provider: model_provider.ProviderId, model: []const u8) !void {
            var kept = try log.currentPreferences(std.testing.allocator);
            defer kept.deinit(std.testing.allocator);
            try std.testing.expect(kept.provider.eql(provider));
            try std.testing.expectEqualStrings(model, kept.model);
        }
    }.expect;
    try commitActiveSessionModel(alloc, &active, "picked-on-env-provider");
    try std.testing.expectEqualStrings("picked-on-env-provider", active.model);
    try expectKept(v2, .gateway, "settings-model");
    // The provider the client picks is the session's own, and so is a model
    // it picks on it after.
    try commitActiveSessionProvider(alloc, &active, .codex, "chosen-model");
    try expectKept(v2, .codex, "chosen-model");
    try commitActiveSessionModel(alloc, &active, "chosen-other");
    try expectKept(v2, .codex, "chosen-other");
}

test "ACP model commits honor the active session write boundary" {
    const alloc = std.testing.allocator;
    var active: ActiveSessionState = undefined;
    active.sink = .none;
    active.session_write_mutex = .init;
    active.session_rt.initInto(4);
    defer active.session_rt.deinit(alloc);
    active.model = try alloc.dupe(u8, "old-model");
    defer alloc.free(active.model);

    const Worker = struct {
        alloc: Allocator,
        active: *ActiveSessionState,
        started: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.started.store(true, .seq_cst);
            commitActiveSessionModel(
                self.alloc,
                self.active,
                "new-model",
            ) catch |err| {
                self.failure = err;
            };
            self.done.store(true, .seq_cst);
        }
    };
    var worker = Worker{
        .alloc = alloc,
        .active = &active,
    };
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    while (!worker.started.load(.seq_cst)) std.Thread.yield() catch {};
    for (0..100) |_| std.Thread.yield() catch {};
    const blocked_at_boundary = !worker.done.load(.seq_cst);
    active.session_write_mutex.unlock(io_mod.getIo());
    thread.join();

    try std.testing.expect(blocked_at_boundary);
    try std.testing.expect(worker.done.load(.seq_cst));
    try std.testing.expectEqual(
        error.SessionPersistenceUnavailable,
        worker.failure.?,
    );
}

test "ACP publishes an account-bound refreshed Codex token for later prompts" {
    const alloc = std.testing.allocator;
    var state: ServerState = undefined;
    state.alloc = alloc;
    state.subagent_authority_mutex = .init;
    state.web_search_runtime = web_search_runtime.Runtime.init(.{});
    state.cfg.gateway_retry_count = 0;
    state.cfg.gateway_chat_url = "";
    state.api_key = try alloc.dupe(u8, "stale-token");
    state.account_id = try alloc.dupe(u8, "acct-1");
    state.credential_source = .chatgpt_subscription;
    state.credential_refresh_after_ms = 1;
    state.gateway_team = null;
    var active: ActiveSessionState = undefined;
    active.sink = .none;
    active.api_key = state.api_key;
    active.account_id = state.account_id;
    active.credential_source = .chatgpt_subscription;
    active.credential_refresh_after_ms = 1;
    active.bound_source = null;
    active.bound_account_id = null;
    active.bound_gateway_team = null;
    active.model = &.{};
    active.session_rt = .{ .max_history_turns = 8 };
    state.active_session = active;
    defer {
        state.active_session.?.session_rt.deinit(alloc);
        secret.zeroAndFree(alloc, state.api_key);
        alloc.free(state.account_id.?);
    }

    var refreshed = credentials.Credential{
        .token = try alloc.dupe(u8, "fresh-token"),
        .source = .chatgpt_subscription,
        .account_id = try alloc.dupe(u8, "acct-1"),
        .refresh_after_ms = 100,
    };
    defer refreshed.deinit(alloc);
    try publishRefreshedCredential(&state, &refreshed, "acct-1", false);

    try std.testing.expectEqualStrings("fresh-token", state.api_key);
    try std.testing.expectEqualStrings("fresh-token", state.active_session.?.api_key);
    try std.testing.expectEqualStrings("acct-1", state.account_id.?);
    try std.testing.expectEqualStrings("acct-1", state.active_session.?.account_id.?);
    try std.testing.expectEqual(@as(?i64, 100), state.credential_refresh_after_ms);
    try std.testing.expectEqual(@as(?i64, 100), state.active_session.?.credential_refresh_after_ms);
}

test "ACP credential readiness rejects refresh-due access tokens" {
    try std.testing.expect(credentialReadyAt(.chatgpt_subscription, "token", 11, 10));
    try std.testing.expect(!credentialReadyAt(.chatgpt_subscription, "token", 10, 10));
    try std.testing.expect(!credentialReadyAt(.grok_subscription, "token", 1, 10));
    try std.testing.expect(credentialReadyAt(.ai_gateway_api_key, "token", null, 10));
    try std.testing.expect(!credentialReadyAt(.ai_gateway_api_key, "", null, 10));
}

test "ACP rejects a refreshed Gateway login for another team and takes one for the same team" {
    const alloc = std.testing.allocator;
    var state: ServerState = undefined;
    state.alloc = alloc;
    state.subagent_authority_mutex = .init;
    state.web_search_runtime = web_search_runtime.Runtime.init(.{});
    state.cfg.gateway_retry_count = 0;
    state.cfg.gateway_chat_url = "";
    state.api_key = try alloc.dupe(u8, "stale-token");
    state.account_id = null;
    state.credential_source = .fx_login;
    state.credential_refresh_after_ms = 1;
    state.gateway_team = try alloc.dupe(u8, "team-a");
    state.active_session = null;
    defer {
        secret.zeroAndFree(alloc, state.api_key);
        if (state.gateway_team) |team| alloc.free(team);
    }

    var other_team = credentials.Credential{
        .token = try alloc.dupe(u8, "other-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team-b"),
        .refresh_after_ms = 100,
    };
    defer other_team.deinit(alloc);
    try std.testing.expectError(error.CredentialAuthorityChanged, publishRefreshedCredential(&state, &other_team, null, true));
    try std.testing.expectEqualStrings("stale-token", state.api_key);
    try std.testing.expectEqualStrings("team-a", state.gateway_team.?);

    var same_team = credentials.Credential{
        .token = try alloc.dupe(u8, "fresh-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team-a"),
        .refresh_after_ms = 100,
    };
    defer same_team.deinit(alloc);
    try publishRefreshedCredential(&state, &same_team, null, true);
    try std.testing.expectEqualStrings("fresh-token", state.api_key);
    try std.testing.expectEqualStrings("team-a", state.gateway_team.?);
}

test "ACP rejects refreshed Codex tokens for another account" {
    const alloc = std.testing.allocator;
    var state: ServerState = undefined;
    state.alloc = alloc;
    state.subagent_authority_mutex = .init;
    state.api_key = try alloc.dupe(u8, "stale-token");
    state.account_id = try alloc.dupe(u8, "acct-1");
    state.credential_source = .chatgpt_subscription;
    state.credential_refresh_after_ms = 1;
    state.gateway_team = null;
    state.active_session = null;
    defer {
        secret.zeroAndFree(alloc, state.api_key);
        alloc.free(state.account_id.?);
    }

    var refreshed = credentials.Credential{
        .token = try alloc.dupe(u8, "wrong-token"),
        .source = .chatgpt_subscription,
        .account_id = try alloc.dupe(u8, "acct-2"),
        .refresh_after_ms = 100,
    };
    defer refreshed.deinit(alloc);
    try std.testing.expectError(error.ChatGptAccountChanged, publishRefreshedCredential(
        &state,
        &refreshed,
        "acct-2",
        false,
    ));
    try std.testing.expectEqualStrings("stale-token", state.api_key);
}

test "a non-bash approval made again after a shell refresh is retained once" {
    const alloc = std.testing.allocator;
    var active: ActiveSessionState = undefined;
    active.session_grants = &.{};
    defer types.freePermissionGrantSlice(alloc, active.session_grants);

    try active.retainGrant(alloc, "edit", "/tmp/workspace/a.zig", 0);
    try active.retainGrant(alloc, "edit", "/tmp/workspace/a.zig", 1);

    try std.testing.expectEqual(@as(usize, 1), active.session_grants.len);
}

test "a bash approval made again after a shell refresh keeps one row at the new epoch" {
    const alloc = std.testing.allocator;
    var active: ActiveSessionState = undefined;
    active.session_grants = &.{};
    defer types.freePermissionGrantSlice(alloc, active.session_grants);

    try active.retainGrant(alloc, "bash", "git status", 0);
    try active.retainGrant(alloc, "bash", "git status", 1);

    try std.testing.expectEqual(@as(usize, 1), active.session_grants.len);
    try std.testing.expectEqual(@as(u64, 1), active.session_grants[0].shell_epoch);
}

test "a late bash approval from an older shell epoch leaves a retained row at its epoch" {
    const alloc = std.testing.allocator;
    var active: ActiveSessionState = undefined;
    active.session_grants = &.{};
    defer types.freePermissionGrantSlice(alloc, active.session_grants);

    try active.retainGrant(alloc, "bash", "git status", 1);
    try active.retainGrant(alloc, "bash", "git status", 0);

    try std.testing.expectEqual(@as(usize, 1), active.session_grants.len);
    try std.testing.expectEqual(@as(u64, 1), active.session_grants[0].shell_epoch);
}

test "eb03: ACP steering records input_accepted in the session log" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);

    var store = try session_adapter.Store.open(alloc, home_path);
    defer store.deinit(alloc);
    var model = "m".*;
    const v2 = try session_adapter.Session.create(alloc, &store, "/tmp", .acp, .{
        .preferences = .{ .provider = .gateway, .model = &model, .effort = .auto, .fast_mode = false },
        .language = session_runtime.ConversationLanguage.default(),
        .permission_state = .{},
    });

    var capture = try tmp.dir.createFile(io_mod.getIo(), "steer-durable.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = .{ .stdout = capture },
    };
    state.cfg.minimal_kernel = false;
    state.active_session = .{
        .session_id = try alloc.dupe(u8, v2.id()),
        .sink = .{ .v2 = v2 },
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = "/tmp",
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    defer destroyActiveSession(&state);
    try v2.beginTurn();
    state.active_session.?.steering.open(alloc);

    // Case 1: no libfx journal -> writes input_accepted.
    var msg_plain = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/prompt",
        .params_raw = try alloc.print(
            "{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"no journal steer\"}}],\"_meta\":{{\"fx\":{{\"steer\":true}}}}}}",
            .{state.active_session.?.session_id},
        ),
    };
    defer alloc.free(msg_plain.params_raw.?);
    try handleSteeringPrompt(&state, alloc, &msg_plain);

    var pending = try v2.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), pending.texts.len);
    try std.testing.expectEqualStrings("no journal steer", pending.texts[0]);
    try std.testing.expect(state.active_session.?.steering.findQueuedRequest(.{ .integer = 1 }).?.v2_input_id != null);
}

test "an ACP steer on a journaled session queues with no id, and its journal keeps nothing of it" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const Capture = struct {
        frames: std.ArrayList(u8) = .empty,

        fn write(raw: ?*anyopaque, line: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.frames.appendSlice(std.testing.allocator, line);
        }
    };
    var capture: Capture = .{};
    defer capture.frames.deinit(alloc);
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(&capture, Capture.write),
    };
    state.cfg.minimal_kernel = false;
    state.active_session = .{
        .session_id = try alloc.dupe(u8, "s-steer"),
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = "/tmp",
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    defer destroyActiveSession(&state);
    try state.active_session.?.sink.openJournalForTest(alloc, state.active_session.?.session_id, prompt_handler.journalWire(&state), false);
    state.active_session.?.steering.open(alloc);

    var msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/prompt",
        .params_raw = "{\"sessionId\":\"s-steer\",\"prompt\":[{\"type\":\"text\",\"text\":\"journal steer\"}],\"_meta\":{\"fx\":{\"steer\":true}}}",
    };
    try handleSteeringPrompt(&state, alloc, &msg);
    try std.testing.expectEqual(@as(?u64, null), state.active_session.?.steering.findQueuedRequest(.{ .integer = 1 }).?.v2_input_id);
    try std.testing.expect(std.mem.find(u8, capture.frames.items, "libfx/journal_append") == null);
}

test "eb03: handleKernelWithdraw writes input_withdrawn before modifying memory" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const FailingWriter = struct {
        fail_writes: bool = true,
        frames: std.ArrayList(u8) = .empty,

        fn write(raw: ?*anyopaque, line: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.fail_writes) return error.BrokenPipe;
            try self.frames.appendSlice(std.testing.allocator, line);
        }
    };
    var capture = FailingWriter{};
    defer capture.frames.deinit(alloc);
    const writer = jsonrpc.Writer.initCallback(&capture, FailingWriter.write);

    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = writer,
    };
    state.cfg.minimal_kernel = true;
    state.active_session = .{
        .session_id = try alloc.dupe(u8, "s-withdraw"),
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = "/tmp",
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    defer destroyActiveSession(&state);
    try state.active_session.?.sink.openJournalForTest(alloc, state.active_session.?.session_id, prompt_handler.journalWire(&state), false);
    state.active_session.?.steering.open(alloc);
    try state.active_session.?.steering.enqueueInput(alloc, "keep until written", "in_1");

    var withdraw_msg = jsonrpc.Message{
        .id = .{ .integer = 7 },
        .method = "libfx/withdraw",
        .params_raw = "{\"sessionId\":\"s-withdraw\",\"id\":\"in_1\"}",
    };
    // Journal append fails: memory must remain unchanged.
    try std.testing.expectError(error.BrokenPipe, handleKernelWithdraw(&state, arena, &withdraw_msg));
    try std.testing.expect(state.active_session.?.steering.hasInput("in_1"));

    // Journal append succeeds: input_withdrawn is written and memory is removed.
    capture.fail_writes = false;
    try handleKernelWithdraw(&state, arena, &withdraw_msg);
    try std.testing.expect(!state.active_session.?.steering.hasInput("in_1"));
    try std.testing.expect(std.mem.find(u8, capture.frames.items, "input_withdrawn") != null);
    try std.testing.expect(std.mem.find(u8, capture.frames.items, "\"result\":\"withdrawn\"") != null);
}

test "eb03: $/cancel_request withdraws queued steer, records input_withdrawn, and replies dropped" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);

    var store = try session_adapter.Store.open(alloc, home_path);
    defer store.deinit(alloc);
    var model = "m".*;
    const v2 = try session_adapter.Session.create(alloc, &store, "/tmp", .acp, .{
        .preferences = .{ .provider = .gateway, .model = &model, .effort = .auto, .fast_mode = false },
        .language = session_runtime.ConversationLanguage.default(),
        .permission_state = .{},
    });
    const input_id = try v2.recordInputAccepted("cancel me");

    var capture = try tmp.dir.createFile(io_mod.getIo(), "cancel-steer.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = .{ .stdout = capture },
    };
    state.cfg.minimal_kernel = false;
    state.active_session = .{
        .session_id = try alloc.dupe(u8, v2.id()),
        .sink = .{ .v2 = v2 },
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = "/tmp",
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    defer destroyActiveSession(&state);
    try v2.beginTurn();
    state.active_session.?.steering.open(alloc);
    try state.active_session.?.steering.enqueueRequestWithV2Id(alloc, "cancel me", .{ .integer = 99 }, input_id);

    handleRequestCancellation(&state, alloc, "{\"requestId\":99}");
    try std.testing.expect(state.active_session.?.steering.findQueuedRequest(.{ .integer = 99 }) == null);

    var pending = try v2.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), pending.ids.len);

    try capture.sync(io_mod.getIo());
    var read_file = try tmp.dir.openFile(io_mod.getIo(), "cancel-steer.jsonl", .{});
    defer read_file.close(io_mod.getIo());
    const out = try io_mod.readFileToEnd(alloc, &read_file, 16 * 1024);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "\"id\":99") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"steering\":\"dropped\"") != null);
}

test "eb03: turn end withdraws queued v2 steering ids in chunks even when active.alloc fails" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);

    var store = try session_adapter.Store.open(alloc, home_path);
    defer store.deinit(alloc);
    var model = "m".*;
    const v2 = try session_adapter.Session.create(alloc, &store, "/tmp", .acp, .{
        .preferences = .{ .provider = .gateway, .model = &model, .effort = .auto, .fast_mode = false },
        .language = session_runtime.ConversationLanguage.default(),
        .permission_state = .{},
    });
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("initial turn") },
        .assistant = @constCast("initial reply"),
    } }, session_runtime.ConversationLanguage.default());

    var capture = try tmp.dir.createFile(io_mod.getIo(), "chunk-withdraw.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = .{ .stdout = capture },
    };
    state.cfg.minimal_kernel = false;
    state.cfg.auth_mode = .host_managed;
    state.active_session = .{
        .session_id = try alloc.dupe(u8, v2.id()),
        .sink = .{ .v2 = v2 },
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = "/tmp",
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    defer destroyActiveSession(&state);
    try v2.beginTurn();
    state.active_session.?.steering.open(alloc);

    const queued_count: usize = 40;
    for (0..queued_count) |i| {
        var text_buf: [24]u8 = undefined;
        const text = try std.mem.print(&text_buf, "steer-{d}", .{i});
        const input_id = try v2.recordInputAccepted(text);
        try state.active_session.?.steering.enqueueRequestWithV2Id(alloc, text, .{ .integer = @intCast(i + 100) }, input_id);
    }

    var active = ActivePrompt{
        .state = &state,
        .alloc = std.testing.failing_allocator,
        .msg = .{
            .id = .{ .integer = 1 },
            .method = "session/prompt",
            .params_raw = null,
        },
        .mode = "default",
        .permission_mode = .ask,
    };
    promptWorkerMain(&active);

    var pending = try v2.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), pending.ids.len);
}

test "eb03: $/cancel_request traces unqueued steering cancellation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "cancel-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "acp");

    var capture = try tmp.dir.createFile(io_mod.getIo(), "cancel-unqueued.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = .{ .stdout = capture },
    };
    state.cfg.minimal_kernel = false;
    state.active_session = .{
        .session_id = try alloc.dupe(u8, "s-trace"),
        .model = try alloc.dupe(u8, "m"),
        .mode = "default",
        .workspace_root = "/tmp",
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    defer destroyActiveSession(&state);
    state.active_session.?.steering.open(alloc);

    handleRequestCancellation(&state, alloc, "{\"requestId\":404}");
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=cancel_steering_not_queued") != null);
}

test "ACP setConfigOption provider=google reports Google guidance when no credential exists" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();

    const Capture = struct {
        buf: std.ArrayList(u8) = .empty,
        alloc: Allocator,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.buf.appendSlice(self.alloc, frame);
        }
    };
    var capture = Capture{ .alloc = alloc };
    defer capture.buf.deinit(alloc);

    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(&capture, Capture.write),
    };
    const StubChatUrl = struct {
        fn resolve(_: ?*anyopaque, fallback: []const u8) []const u8 {
            return fallback;
        }
    };
    state.cfg.auth_mode = .local;
    // `cfg` starts undefined, so the provider switch must not find a
    // host-managed route in whatever bytes the stack held (`hostManagesRoute`).
    state.cfg.provider_auth_mode = .local;
    state.cfg.credential_override = null;
    state.cfg.minimal_kernel = false;
    state.cfg.gateway_provider = .{
        .oauth_transport = @import("../core/auth/oauth_transport.zig").unavailable_provider,
        .chat_url = .{ .resolve_fn = StubChatUrl.resolve },
    };
    state.cfg.secret_store = @import("../core/hosts/native_secret_store.zig").provider;
    state.active_session = .{
        .session_id = try alloc.dupe(u8, "s-google-missing"),
        .model = try alloc.dupe(u8, "openai/gpt-5"),
        .mode = "default",
        .workspace_root = home,
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    defer destroyActiveSession(&state);

    var msg = jsonrpc.Message{
        .id = .{ .integer = 7 },
        .method = "session/set_config_option",
        .params_raw = "{\"sessionId\":\"s-google-missing\",\"configId\":\"provider\",\"value\":\"google\"}",
    };
    try handleSetConfigOption(&state, alloc, &msg);

    try std.testing.expect(std.mem.find(u8, capture.buf.items, "fx login google") != null);
    try std.testing.expect(std.mem.find(u8, capture.buf.items, "fx login google --api-key") != null);
    try std.testing.expect(std.mem.find(u8, capture.buf.items, "GEMINI_API_KEY") != null);
    try std.testing.expect(std.mem.find(u8, capture.buf.items, "Vercel AI Gateway") == null);
}

test "ACP setConfigOption provider=gateway in minimal kernel ignores ambient tokens without credential override" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FX_DISABLE_KEYCHAIN", "1");
    try env_map.put("VERCEL_OIDC_TOKEN", "ambient-oidc-placeholder");
    try env_map.put("AI_GATEWAY_API_KEY", "ambient-gateway-placeholder");
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();

    const Capture = struct {
        buf: std.ArrayList(u8) = .empty,
        alloc: Allocator,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.buf.appendSlice(self.alloc, frame);
        }
    };
    const StubCatalog = struct {
        called: bool = false,

        fn fetch(raw: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.called = true;
            return .{ .failure = .{ .category = .transport } };
        }
    };
    const StubChatUrl = struct {
        fn resolve(_: ?*anyopaque, fallback: []const u8) []const u8 {
            return fallback;
        }
    };
    var capture = Capture{ .alloc = alloc };
    defer capture.buf.deinit(alloc);
    var catalog = StubCatalog{};

    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(&capture, Capture.write),
    };
    state.cfg.auth_mode = .local;
    state.cfg.provider_auth_mode = .host_managed;
    state.cfg.credential_override = null;
    state.cfg.minimal_kernel = true;
    state.cfg.gateway_models_path = "/models";
    state.cfg.gateway_provider = .{
        .oauth_transport = @import("../core/auth/oauth_transport.zig").unavailable_provider,
        .chat_url = .{ .resolve_fn = StubChatUrl.resolve },
    };
    state.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(.{
        .model_catalog = .{ .context = &catalog, .fetch_fn = StubCatalog.fetch },
    });
    state.cfg.secret_store = @import("../core/hosts/host.zig").unavailable_secret_store;
    state.active_session = .{
        .session_id = try alloc.dupe(u8, "s-minimal-gw"),
        .provider = .codex,
        .model = try alloc.dupe(u8, "gpt-6.1-sol"),
        .mode = "default",
        .workspace_root = home,
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    defer destroyActiveSession(&state);

    var msg = jsonrpc.Message{
        .id = .{ .integer = 9 },
        .method = "session/set_config_option",
        .params_raw = "{\"sessionId\":\"s-minimal-gw\",\"configId\":\"provider\",\"value\":\"gateway\"}",
    };
    try handleSetConfigOption(&state, alloc, &msg);

    try std.testing.expect(!catalog.called);
    try std.testing.expect(std.mem.find(u8, capture.buf.items, "-32000") != null);
}

test "ACP setConfigOption model on a provider with its own catalog answers cancelled, and changes nothing, when EOF ends its catalog wait" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const HeldCatalog = struct {
        released: std.Io.Event = .unset,

        fn fetch(raw: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.released.waitUncancelable(io_mod.getIo());
            return .{ .failure = .{ .category = .transport } };
        }
    };
    const Capture = struct {
        buf: std.ArrayList(u8) = .empty,
        alloc: Allocator,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.buf.appendSlice(self.alloc, frame);
        }
    };
    // The client's input, a pipe that has ended.
    const Input = struct {
        fds: [2]std.posix.fd_t,

        fn read(raw: ?*anyopaque, destination: []u8) usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return std.posix.read(self.fds[0], destination) catch 0;
        }
    };
    var input: Input = .{ .fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) };
    defer _ = std.c.close(input.fds[0]);
    _ = std.c.close(input.fds[1]);
    var reader = jsonrpc.Reader.initCallback(&input, Input.read);
    defer reader.deinit();
    reader.fd = input.fds[0];
    var catalog: HeldCatalog = .{};
    var capture = Capture{ .alloc = alloc };
    defer capture.buf.deinit(alloc);

    var cfg = prompt_handler.testServerConfig();
    cfg.provider_set.codex.model_catalog = .{ .context = &catalog, .fetch_fn = HeldCatalog.fetch, .reports_connection = true };
    var state = ServerState{
        .alloc = alloc,
        .cfg = cfg,
        .writer = jsonrpc.Writer.initCallback(&capture, Capture.write),
        .input_reader = &reader,
    };
    defer state.capability_resolver.deinit(alloc);
    // The load ends before the resolver joins it.
    defer catalog.released.set(io);
    state.active_session = .{
        .session_id = try alloc.dupe(u8, "s-codex-model"),
        .model = try alloc.dupe(u8, "openai/gpt-5"),
        .provider = .codex,
        .mode = "default",
        .workspace_root = "/tmp",
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    defer destroyActiveSession(&state);

    var msg = jsonrpc.Message{
        .id = .{ .integer = 7 },
        .method = "session/set_config_option",
        .params_raw = "{\"sessionId\":\"s-codex-model\",\"configId\":\"model\",\"value\":\"openai/gpt-5-mini\"}",
    };
    state.handled_request = &msg;
    defer state.handled_request = null;

    // The read loop answers `error.Cancelled` as a cancelled request.
    try std.testing.expectError(error.Cancelled, handleSetConfigOption(&state, alloc, &msg));
    try std.testing.expectEqualStrings("openai/gpt-5", state.active_session.?.model);
    try std.testing.expectEqual(@as(usize, 0), capture.buf.items.len);
}

test "ACP missingCredentialMessage returns provider-specific guidance for every provider" {
    try std.testing.expectEqualStrings(credentials.missing_credential_message, missingCredentialMessage(std.testing.allocator, .gateway));
    try std.testing.expectEqualStrings(credentials.missing_chatgpt_credential_message, missingCredentialMessage(std.testing.allocator, .codex));
    try std.testing.expectEqualStrings(credentials.missing_grok_credential_message, missingCredentialMessage(std.testing.allocator, .grok));
    try std.testing.expectEqualStrings(credentials.missing_google_credential_message, missingCredentialMessage(std.testing.allocator, .google));
    try std.testing.expectEqualStrings("Configured provider authentication is unavailable", missingCredentialMessage(std.testing.allocator, .{ .configured = .{ .len = 0 } }));
}

test "ACP answers every missing or expired sign-in with auth_required, and no other error" {
    const changed = auth_runtime.preparationFailureNotice(error.CredentialAuthorityChanged).?;
    const cases = [_]struct { err: anyerror, message: []const u8 }{
        .{ .err = error.ProviderCredentialUnavailable, .message = credentials.missing_chatgpt_credential_message },
        .{ .err = error.StartupCredentialMissing, .message = credentials.missing_chatgpt_credential_message },
        .{ .err = error.GoogleSignInRequired, .message = credentials.google_sign_in_required_message },
        .{ .err = error.GoogleSessionDamaged, .message = credentials.google_session_damaged_message },
        .{ .err = error.GoogleNoActiveAccount, .message = credentials.no_active_google_account_message },
        .{ .err = error.CredentialRefreshUnavailable, .message = credentials.missing_chatgpt_credential_message },
        .{ .err = error.CredentialRefreshRejected, .message = credentials.missing_chatgpt_credential_message },
        .{ .err = error.InvalidGrant, .message = credentials.missing_chatgpt_credential_message },
        .{ .err = error.InvalidGoogleSession, .message = credentials.google_session_damaged_message },
        .{ .err = error.CredentialAuthorityChanged, .message = changed },
        .{ .err = error.ChatGptAccountChanged, .message = changed },
        .{ .err = error.GoogleAccountChanged, .message = changed },
        .{ .err = error.GrokAccountChanged, .message = changed },
        .{ .err = error.SessionChanged, .message = changed },
    };
    for (cases) |case| {
        const answer = signInRequiredError(std.testing.allocator, case.err, .codex) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(ErrorCode.authentication_required, answer.code);
        try std.testing.expectEqualStrings(case.message, answer.message);
    }
    try std.testing.expect(signInRequiredError(std.testing.allocator, error.CredentialStorageUnavailable, .gateway) == null);
    try std.testing.expect(signInRequiredError(std.testing.allocator, error.OutOfMemory, .gateway) == null);
}

fn makeTestSession(a: Allocator, p: model_provider.ProviderId) !ActiveSessionState {
    return .{
        .session_id = try a.dupe(u8, "s1"),
        .model = try a.dupe(u8, "gpt-5.6-sol"),
        .provider = p,
        .mode = "default",
        .workspace_root = "/tmp",
        .api_key = &.{},
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(4),
        .cancel_flag = .init(false),
    };
}

fn writeAcpSub(dir: std.Io.Dir, codex: bool, b: u1, tok: []const u8) !void {
    const jwt = [2][]const u8{
        "eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC1hIn19",
        "eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC1iIn19",
    };
    var ab: [200]u8 = undefined;
    var jb: [512]u8 = undefined;
    const at = if (codex) try std.mem.print(&ab, "h.{s}.{s}", .{ jwt[b], tok }) else tok;
    const fmt = "{{\"version\":1,\"access_token\":\"{s}\",\"refresh_token\":\"rt\"," ++
        "\"expires_at_ms\":4102444800000,\"account_id\":\"{s}\"}}";
    const p = if (codex) ".fx/chatgpt-auth.json" else ".fx/grok-auth.json";
    const f = try dir.createFile(io_mod.getIo(), p, .{ .permissions = .fromMode(0o600) });
    defer f.close(io_mod.getIo());
    try f.writeStreamingAll(io_mod.getIo(), try std.mem.print(&jb, fmt, .{ at, if (b == 1) "acct-b" else "acct-a" }));
}

test "ACP admission revalidates and clears stale credentials" {
    const t = std.testing;
    const sel = selectCredentialForProvider;
    const chk = struct {
        fn run(tr: *debug_trace.TestTraceFile, cur: *usize, no: []const u8, yes: []const []const u8) !void {
            const b = try tr.read(t.allocator, 65536);
            defer t.allocator.free(b);
            const slice = b[cur.*..];
            for ([_][]const u8{ no, "verified_recently", "tok-a", "tok-b" }) |bad| {
                try t.expect(std.mem.find(u8, slice, bad) == null);
            }
            for (yes) |s| try t.expect(std.mem.find(u8, slice, s) != null);
            cur.* = b.len;
        }
    }.run;
    var home: @import("../core/auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(t.allocator);
    defer home.deinit();
    defer auth_runtime.invalidateRequestPathCredentialVerification(.chatgpt_subscription);
    defer auth_runtime.invalidateRequestPathCredentialVerification(.grok_subscription);
    const a = t.allocator;
    const w = jsonrpc.Writer.initCallback(null, discardReply);
    var st = ServerState{ .alloc = a, .cfg = prompt_handler.testServerConfig(), .writer = w };
    st.cfg.auth_mode = .local;
    defer {
        destroyActiveSession(&st);
        st.capability_resolver.deinit(t.allocator);
        st.web_search_runtime.deinit();
        if (st.api_key.len > 0) secret.zeroAndFree(t.allocator, st.api_key);
        if (st.account_id) |v| t.allocator.free(v);
        if (st.gateway_team) |v| t.allocator.free(v);
    }
    var tr = try debug_trace.TestTraceFile.start(a, "acp.log", "auth");
    defer tr.deinit(t.allocator);
    var cur: usize = 0;
    const chg_err = error.CredentialAuthorityChanged;
    const unavail = error.CredentialRefreshUnavailable;
    const trp = st.cfg.gateway_provider.oauth_transport;
    const io = io_mod.getIo();
    for ([_]struct { p: model_provider.ProviderId, s: types.CredentialSource, f: []const u8 }{
        .{ .p = .codex, .s = .chatgpt_subscription, .f = ".fx/chatgpt-auth.json" },
        .{ .p = .grok, .s = .grok_subscription, .f = ".fx/grok-auth.json" },
    }) |r| {
        try writeAcpSub(home.tmp.dir, r.p == .codex, 0, "tok-a");
        try t.expect(try sel(&st, r.p));
        st.web_search_runtime.configure(.{
            .api_key = st.api_key,
            .credential_source = r.s,
            .worker_model = "m",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
        });
        const ptr = st.api_key.ptr;
        try home.tmp.dir.deleteFile(io, r.f);
        try t.expectError(error.ProviderCredentialUnavailable, prepareCredentialForProvider(&st, r.p));
        const exp = st.credential_refresh_after_ms;
        const cp: CredentialInUse = .{ .source = r.s, .token = st.api_key, .refresh_after_ms = exp };
        try t.expectError(error.ProviderCredentialUnavailable, prepareChildCredentialForRoute(&st, a, trp, r.p, cp));
        try t.expect(st.api_key.ptr == ptr and !(try sel(&st, r.p)));
        try t.expect(st.api_key.len == 0 and st.credential_source == null);
        try t.expectEqual(@as(usize, 0), st.web_search_runtime.api_key_text.len);
        try chk(&tr, &cur, "outcome=reused_live", &.{ "event=auth.admit.v1", "outcome=missing", "outcome=cleared" });
    }
    try writeAcpSub(home.tmp.dir, true, 0, "tok-a");
    try t.expect(try sel(&st, .codex));
    try chk(&tr, &cur, "outcome=reused_live", &.{ "event=auth.admit.v1", "outcome=adopted" });
    try home.tmp.dir.deleteFile(io, ".fx/chatgpt-auth.json");
    const rr = refreshModelCredential(@ptrCast(&st), a, .chatgpt_subscription, .if_needed, "acct-a", null);
    try t.expectError(unavail, rr);
    try t.expectEqual(@as(usize, 0), st.api_key.len);
    try chk(&tr, &cur, "outcome=skipped_verified", &.{ "event=auth.refresh.v1", "outcome=unavailable" });

    st.active_session = try makeTestSession(a, .codex);
    try writeAcpSub(home.tmp.dir, true, 0, "tok-a");
    try t.expect(try sel(&st, .codex));
    try chk(&tr, &cur, "outcome=reused_live", &.{ "event=auth.admit.v1", "outcome=adopted" });
    const sw_ptr = st.api_key.ptr;
    const sw_exp = st.credential_refresh_after_ms;
    var cp_b: CredentialInUse = .{ .source = .chatgpt_subscription, .token = st.api_key, .refresh_after_ms = sw_exp };
    cp_b.account_id = "acct-a";
    try writeAcpSub(home.tmp.dir, true, 1, "tok-b");
    try t.expectError(chg_err, prepareChildCredentialForRoute(&st, a, trp, .codex, cp_b));
    try t.expect(st.api_key.ptr == sw_ptr);
    try chk(&tr, &cur, "outcome=reused_live", &.{});
    try t.expectError(chg_err, sel(&st, .codex));
    try t.expectEqual(@as(usize, 0), st.api_key.len);
    try chk(&tr, &cur, "outcome=reused_live", &.{
        "event=auth.admit.v1",
        "outcome=cleared",
        "outcome=authority_changed",
    });
    try t.expectError(chg_err, sel(&st, .codex));
    try chk(&tr, &cur, "outcome=reused_live", &.{ "event=auth.admit.v1", "outcome=authority_changed" });

    try writeAcpSub(home.tmp.dir, true, 0, "tok-a");
    try t.expect(try sel(&st, .codex));
    try chk(&tr, &cur, "outcome=reused_live", &.{ "event=auth.admit.v1", "outcome=adopted" });
    try home.tmp.dir.deleteFile(io, ".fx/chatgpt-auth.json");
    try t.expect(!(try sel(&st, .codex)));
    try t.expect(st.api_key.len == 0 and st.active_session.?.bound_source == .chatgpt_subscription);
    try chk(&tr, &cur, "outcome=reused_live", &.{ "event=auth.admit.v1", "outcome=missing", "outcome=cleared" });
    try writeAcpSub(home.tmp.dir, true, 1, "tok-b");
    try t.expectError(chg_err, sel(&st, .codex));
    try chk(&tr, &cur, "outcome=reused_live", &.{ "event=auth.admit.v1", "outcome=authority_changed" });
    const cp_null: CredentialInUse = .{ .source = null, .token = &.{}, .refresh_after_ms = null };
    try t.expectError(chg_err, prepareChildCredentialForRoute(&st, a, trp, .codex, cp_null));
    try chk(&tr, &cur, "outcome=reused_live", &.{});
    try writeAcpSub(home.tmp.dir, true, 0, "tok-a2");
    try t.expect(try sel(&st, .codex));
    try t.expect(std.mem.endsWith(u8, st.api_key, ".tok-a2"));
    try chk(&tr, &cur, "outcome=reused_live", &.{ "event=auth.admit.v1", "outcome=adopted" });
}

test "cache warming stop: ACP credential and config commits stop stale warming" {
    const alloc = std.testing.allocator;
    const armBody =
        \\{"prompt":[],"maxOutputTokens":64}
    ;
    const IdleProvider = struct {
        fn stream(_: ?*anyopaque, _: Allocator, _: @import("../core/agent/stream_provider.zig").ModelRequest) anyerror!@import("../core/agent/stream_provider.zig").Result {
            return error.TestUnexpectedResult;
        }
    };
    const rearm = struct {
        fn run(session: *ActiveSessionState, warmer: *@import("../core/agent/runtime/cache_warmer.zig").Warmer) void {
            warmer.arm(.{
                .provider = .{ .context = null, .stream_fn = IdleProvider.stream },
                .model = "anthropic/claude-opus-5.5",
                .session_id = "s-warm",
                .agent_trace = .{ .kind = .main },
                .body = @import("../core/agent/runtime/cache_warmer.zig").OwnedBody.dupe(std.testing.allocator, armBody) catch @panic("oom"),
                .api_key = "tok-old",
                .credential_source = .fx_login,
                .account_id = "acct-1",
                .gateway_team = "team-1",
                .started_ms = io_mod.milliTimestamp(),
                .epoch = session.session_rt.warmingEpoch(),
            });
        }
    }.run;
    const Capture = struct {
        fn write(_: ?*anyopaque, _: []const u8) anyerror!void {}
    };
    var cap: u8 = 0;
    var state = ServerState{
        .alloc = alloc,
        .cfg = prompt_handler.testServerConfig(),
        .writer = jsonrpc.Writer.initCallback(&cap, Capture.write),
    };
    defer state.capability_resolver.deinit(alloc);
    state.api_key = try alloc.dupe(u8, "tok-old");
    defer if (state.api_key.len > 0) secret.zeroAndFree(alloc, state.api_key);
    state.credential_source = .fx_login;
    state.account_id = try alloc.dupe(u8, "acct-1");
    defer if (state.account_id) |v| alloc.free(v);
    state.gateway_team = try alloc.dupe(u8, "team-1");
    defer if (state.gateway_team) |v| alloc.free(v);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    const v2 = try session_adapter.Session.create(alloc, &store, home, .acp, .{
        .preferences = .{ .model = @constCast("anthropic/claude-opus-5.5"), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    state.active_session = .{
        .session_id = try alloc.dupe(u8, "s-warm"),
        .sink = .{ .v2 = v2 },
        .model = try alloc.dupe(u8, "anthropic/claude-opus-5.5"),
        .provider = .gateway,
        .mode = "default",
        .workspace_root = "/tmp",
        .api_key = state.api_key,
        .credential_source = .fx_login,
        .account_id = state.account_id,
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(4),
        .cancel_flag = std.atomic.Value(bool).init(false),
    };
    defer destroyActiveSession(&state);
    const active = &state.active_session.?;
    const warmer = active.session_rt.cacheWarmer().?;

    // Same authority token refresh preserves warming and epoch.
    rearm(active, warmer);
    const epoch0 = active.session_rt.warmingEpoch();
    var same_auth: credentials.Credential = .{
        .token = try alloc.dupe(u8, "tok-refreshed"),
        .source = .fx_login,
        .account_id = try alloc.dupe(u8, "acct-1"),
        .team_id = try alloc.dupe(u8, "team-1"),
    };
    adoptServerCredential(&state, &same_auth);
    same_auth.deinit(alloc);
    try std.testing.expect(warmer.state.armed);
    try std.testing.expectEqual(epoch0, active.session_rt.warmingEpoch());

    // Different team cancels warming and advances epoch.
    var other_team: credentials.Credential = .{
        .token = try alloc.dupe(u8, "tok-team2"),
        .source = .fx_login,
        .account_id = try alloc.dupe(u8, "acct-1"),
        .team_id = try alloc.dupe(u8, "team-2"),
    };
    adoptServerCredential(&state, &other_team);
    other_team.deinit(alloc);
    try std.testing.expect(!warmer.state.armed);
    try std.testing.expectEqual(epoch0 + 1, active.session_rt.warmingEpoch());

    // Different account and different source also cancel warming.
    rearm(active, warmer);
    var other_acct: credentials.Credential = .{
        .token = try alloc.dupe(u8, "tok-acct2"),
        .source = .fx_login,
        .account_id = try alloc.dupe(u8, "acct-2"),
        .team_id = try alloc.dupe(u8, "team-2"),
    };
    adoptServerCredential(&state, &other_acct);
    other_acct.deinit(alloc);
    try std.testing.expect(!warmer.state.armed);

    rearm(active, warmer);
    var other_source: credentials.Credential = .{
        .token = try alloc.dupe(u8, "tok-env"),
        .source = .ai_gateway_api_key,
    };
    adoptServerCredential(&state, &other_source);
    other_source.deinit(alloc);
    try std.testing.expect(!warmer.state.armed);

    // Switching to host_managed cancels warming; repeating it is a no-op.
    const prev_acct = state.account_id;
    const prev_team = state.gateway_team;
    defer if (prev_acct) |v| alloc.free(v);
    defer if (prev_team) |v| alloc.free(v);
    rearm(active, warmer);
    state.cfg.auth_mode = .host_managed;
    try std.testing.expect(try selectCredentialForProvider(&state, .gateway));
    try std.testing.expect(!warmer.state.armed);
    const epoch_hm = active.session_rt.warmingEpoch();
    rearm(active, warmer);
    try std.testing.expect(try selectCredentialForProvider(&state, .gateway));
    try std.testing.expect(warmer.state.armed);
    try std.testing.expectEqual(epoch_hm, active.session_rt.warmingEpoch());

    // Config commits disarm only on actual change.
    rearm(active, warmer);
    try commitActiveSessionModel(alloc, active, "anthropic/claude-opus-5.5");
    try std.testing.expect(warmer.state.armed);
    try commitActiveSessionModel(alloc, active, "anthropic/claude-sonnet-5.5");
    try std.testing.expect(!warmer.state.armed);

    rearm(active, warmer);
    try commitActiveSessionEffort(alloc, active, .auto);
    try std.testing.expect(warmer.state.armed);
    try commitActiveSessionEffort(alloc, active, .literal("high"));
    try std.testing.expect(!warmer.state.armed);

    rearm(active, warmer);
    try commitActiveSessionFast(alloc, active, false);
    try std.testing.expect(warmer.state.armed);
    try commitActiveSessionFast(alloc, active, true);
    try std.testing.expect(!warmer.state.armed);

    rearm(active, warmer);
    try commitActiveSessionUltrafast(alloc, active, false);
    try std.testing.expect(warmer.state.armed);
    try commitActiveSessionUltrafast(alloc, active, true);
    try std.testing.expect(!warmer.state.armed);

    rearm(active, warmer);
    try commitActiveSessionProvider(alloc, active, .gateway, "anthropic/claude-sonnet-5.5");
    try std.testing.expect(warmer.state.armed);
    try commitActiveSessionProvider(alloc, active, .codex, "openai/gpt-5");
    try std.testing.expect(!warmer.state.armed);
}

/// Builds a minimal `ServerState` carrying an active session and a caller-owned
/// `policy`. Call `destroyActiveSession` (or clear `sandbox_policy` before
/// `deinit`) so `policy` is destroyed once by its owner.
fn testServerStateWithActiveSession(
    alloc: Allocator,
    session_id: []const u8,
    policy: if (host_target.is_wasm) void else *sandbox_policy.Policy,
) Allocator.Error!ServerState {
    const owned_id = try alloc.dupe(u8, session_id);
    errdefer alloc.free(owned_id);
    const owned_model = try alloc.dupe(u8, "test-model");
    errdefer alloc.free(owned_model);
    return .{
        .alloc = alloc,
        .cfg = prompt_handler.testServerConfig(),
        .writer = jsonrpc.Writer.initCallback(null, discardReply),
        .sandbox_policy = policy,
        .active_session = .{
            .session_id = owned_id,
            .sink = .none,
            .model = owned_model,
            .mode = "default",
            .workspace_root = "/Users/example",
            .api_key = &.{},
            .agent_step_limit = 1,
            .turn_settings = .{},
            .permission_mode = .ask,
            .permission_rules = .{},
            .session_rt = session_runtime.SessionRuntime.init(4),
            .cancel_flag = std.atomic.Value(bool).init(false),
        },
    };
}

test "destroyActiveSession forgets the active session's remote mark before freeing its id" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(fx_home);
    const policy = try sandbox_policy.load(alloc, fx_home, "/Users/example", null);
    defer policy.destroy();

    const active_id = "sid-active";
    const poison_survivor: [active_id.len]u8 = @splat(0xaa);
    const other_survivor = "other-session";

    var state = try testServerStateWithActiveSession(alloc, active_id, policy);
    defer destroyActiveSession(&state);

    const active = &state.active_session.?;
    try policy.remote.recordMark(active.session_id, 1, .declined);
    try policy.remote.recordMark(other_survivor, 1, .declined);
    try policy.remote.recordMark(&poison_survivor, 1, .declined);

    destroyActiveSession(&state);

    try std.testing.expect(state.active_session == null);
    try std.testing.expect(policy.remote.markFor(active_id, 1) == .none);
    try std.testing.expect(policy.remote.markFor(other_survivor, 1) == .declined);
    try std.testing.expect(policy.remote.markFor(&poison_survivor, 1) == .declined);
    try std.testing.expectEqual(@as(usize, 2), policy.remote.marks.items.len);
}

const acp_destroy_session_remote_marks_buffer_bytes = 512;
const max_fuzzed_session_id_bytes: usize = 64;
const max_fuzzed_victim_writes: usize = 8;
const max_fuzzed_survivors: usize = 8;

const RemoteMarkFuzzContext = struct {
    policy: if (host_target.is_wasm) void else *sandbox_policy.Policy,
};

fn decodeFuzzedTurnId(raw: u8) u64 {
    return if (raw == 0xff) std.math.maxInt(u64) else 1 + @as(u64, raw);
}

fn fuzzDestroyActiveSessionRemoteMarks(ctx: RemoteMarkFuzzContext, smith: *std.testing.Smith) !void {
    if (comptime host_target.is_wasm) return;
    const alloc = std.testing.allocator;
    const policy = ctx.policy;
    var buffer: [acp_destroy_session_remote_marks_buffer_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    const Cursor = struct {
        bytes: []const u8,
        pos: usize = 0,

        fn byte(self: *@This()) u8 {
            if (self.pos >= self.bytes.len) return 0;
            const value = self.bytes[self.pos];
            self.pos += 1;
            return value;
        }

        fn take(self: *@This(), len: usize) []const u8 {
            const avail = self.bytes.len -| self.pos;
            const count = @min(avail, len);
            const slice = self.bytes[self.pos .. self.pos + count];
            self.pos += count;
            return slice;
        }
    };
    const VictimWrite = struct {
        turn_id: u64,
        no_answer: bool,
    };
    const Survivor = struct {
        id: []const u8,
        turn_id: u64,
        no_answer: bool,
    };

    var cursor: Cursor = .{ .bytes = raw };
    const flags = cursor.byte();
    const survivors_first = (flags & 1) != 0;
    const victim_len = cursor.byte() % (max_fuzzed_session_id_bytes + 1);
    const victim = cursor.take(victim_len);

    var victim_copy_buf: [max_fuzzed_session_id_bytes]u8 = undefined;
    @memcpy(victim_copy_buf[0..victim.len], victim);
    const victim_copy = victim_copy_buf[0..victim.len];

    const write_count = cursor.byte() % (max_fuzzed_victim_writes + 1);
    var writes: [max_fuzzed_victim_writes]VictimWrite = undefined;
    for (0..write_count) |i| {
        writes[i] = .{
            .turn_id = decodeFuzzedTurnId(cursor.byte()),
            .no_answer = (cursor.byte() & 1) != 0,
        };
    }

    var poison_buf: [max_fuzzed_session_id_bytes]u8 = @splat(0xaa);
    const poison_id = poison_buf[0..victim.len];
    const poison_turn = decodeFuzzedTurnId(cursor.byte());
    const poison_no_answer = (cursor.byte() & 1) != 0;

    var survivors: [max_fuzzed_survivors + 1]Survivor = undefined;
    var survivor_count: usize = 0;
    if (!std.mem.eql(u8, poison_id, victim_copy)) {
        survivors[survivor_count] = .{
            .id = poison_id,
            .turn_id = poison_turn,
            .no_answer = poison_no_answer,
        };
        survivor_count += 1;
    }

    const extra_count = cursor.byte() % (max_fuzzed_survivors + 1);
    for (0..extra_count) |_| {
        const slen = cursor.byte() % (max_fuzzed_session_id_bytes + 1);
        const cand = cursor.take(slen);
        const turn_id = decodeFuzzedTurnId(cursor.byte());
        const no_answer = (cursor.byte() & 1) != 0;
        if (std.mem.eql(u8, cand, victim_copy)) continue;
        var duplicate = false;
        for (survivors[0..survivor_count]) |entry| {
            if (std.mem.eql(u8, entry.id, cand)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        survivors[survivor_count] = .{
            .id = cand,
            .turn_id = turn_id,
            .no_answer = no_answer,
        };
        survivor_count += 1;
    }

    try std.testing.expectEqual(@as(usize, 0), policy.remote.marks.items.len);
    var recorded_survivors: usize = 0;
    defer {
        policy.remote.forgetSession(victim_copy);
        for (survivors[0..recorded_survivors]) |entry| policy.remote.forgetSession(entry.id);
        // Release the reused backing buffer each iteration so the fuzz runner's per-iteration leak check passes.
        policy.remote.marks.clearAndFree(alloc);
    }

    var state = try testServerStateWithActiveSession(alloc, victim_copy, policy);
    defer destroyActiveSession(&state);
    const active = &state.active_session.?;

    if (survivors_first) {
        for (survivors[0..survivor_count]) |entry| {
            recorded_survivors += 1;
            try policy.remote.recordMark(entry.id, entry.turn_id, if (entry.no_answer) .no_answer else .declined);
        }
    }
    for (writes[0..write_count]) |write| {
        try policy.remote.recordMark(active.session_id, write.turn_id, if (write.no_answer) .no_answer else .declined);
    }
    if (!survivors_first) {
        for (survivors[0..survivor_count]) |entry| {
            recorded_survivors += 1;
            try policy.remote.recordMark(entry.id, entry.turn_id, if (entry.no_answer) .no_answer else .declined);
        }
    }

    destroyActiveSession(&state);

    try std.testing.expect(state.active_session == null);
    try std.testing.expect(policy.remote.markFor(victim_copy, 0) == .none);
    for (writes[0..write_count]) |write| {
        try std.testing.expect(policy.remote.markFor(victim_copy, write.turn_id) == .none);
    }
    try std.testing.expectEqual(survivor_count, policy.remote.marks.items.len);
    for (survivors[0..survivor_count]) |entry| {
        const mark = policy.remote.markFor(entry.id, entry.turn_id);
        try std.testing.expect(if (entry.no_answer) mark == .no_answer else mark == .declined);
    }
}

test "destroyActiveSession forgets fuzzed active session remote marks while keeping survivors" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const fuzz_seed = @import("fuzz_seed");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(fx_home);
    const policy = try sandbox_policy.load(alloc, fx_home, "/Users/example", null);
    defer policy.destroy();

    const ctx: RemoteMarkFuzzContext = .{ .policy = policy };
    try std.testing.fuzz(ctx, fuzzDestroyActiveSessionRemoteMarks, .{
        .corpus = &(fuzz_seed.slices(.{
            "",
            "\x00\x0asid-active\x01\x00\x00\x00\x00\x00",
            "\x01\x04\xaa\xaa\xaa\xaa\x02\x00\x00\x01\x01\x00\x00\x00",
        }) ++ @import("fuzz_corpus").acp_destroy_session_forgets_remote_marks.*),
    });
}

test "every saved input of the acp_destroy_session_forgets_remote_marks fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").acp_destroy_session_forgets_remote_marks, acp_destroy_session_remote_marks_buffer_bytes);
}

const LibfxPromptWorker = struct {
    state: *ServerState,
    expected_session_id: []const u8,
    started: std.Io.Event = .unset,
    abort_wait: std.atomic.Value(bool) = .init(false),
    saw_cancel: std.atomic.Value(bool) = .init(false),
    saw_original_session: std.atomic.Value(bool) = .init(false),
    exited: std.atomic.Value(bool) = .init(false),

    fn run(self: *@This()) void {
        const io = io_mod.getIo();
        self.state.outbound_mutex.lockUncancelable(io);
        self.started.set(io);
        while (!self.abort_wait.load(.acquire)) {
            if (self.state.active_session) |*session| {
                if (session.cancel_flag.load(.acquire)) {
                    self.saw_cancel.store(true, .release);
                    break;
                }
            }
            self.state.outbound_cond.waitUncancelable(io, &self.state.outbound_mutex);
        }
        if (self.saw_cancel.load(.acquire)) {
            if (self.state.active_session) |*session| {
                self.saw_original_session.store(
                    std.mem.eql(u8, session.session_id, self.expected_session_id),
                    .release,
                );
            }
        }
        self.state.outbound_mutex.unlock(io);
        self.exited.store(true, .release);
    }

    fn wakeAndAbort(self: *@This()) void {
        const io = io_mod.getIo();
        self.abort_wait.store(true, .release);
        self.state.outbound_mutex.lockUncancelable(io);
        self.state.outbound_cond.broadcast(io);
        self.state.outbound_mutex.unlock(io);
    }

    fn waitUntilParked(self: *@This()) void {
        const io = io_mod.getIo();
        self.started.waitUncancelable(io);
        // Acquiring outbound_mutex after started guarantees the worker has entered waitUncancelable.
        self.state.outbound_mutex.lockUncancelable(io);
        self.state.outbound_mutex.unlock(io);
    }
};

fn attachWaitingPrompt(
    state: *ServerState,
    alloc: Allocator,
    worker: *LibfxPromptWorker,
    prompt_id: i64,
    thread: std.Thread,
) !void {
    const active = try alloc.create(ActivePrompt);
    errdefer alloc.destroy(active);
    const seed = jsonrpc.Message{
        .id = .{ .integer = prompt_id },
        .method = "session/prompt",
        .params_raw = "{}",
    };
    active.* = .{
        .state = state,
        .alloc = alloc,
        .msg = try cloneMessage(alloc, &seed),
        .mode = state.active_session.?.mode,
        .permission_mode = state.active_session.?.permission_mode,
        .thread = thread,
    };
    state.active_prompt = active;
    worker.waitUntilParked();
}

test "libfx/new cancels and reaps an active prompt before replacing the active session" {
    if (comptime host_target.is_wasm or @import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "libfx-new-active-prompt.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    var state = try sessions.initAcpSessionTestState(alloc, workspace, capture);
    defer state.deinit();
    state.initialized = true;
    state.cfg.minimal_kernel = true;
    state.cfg.allow_acp_mcp = false;
    state.cfg.allow_native_tools = false;

    var first_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "libfx/new",
        .params_raw = "{\"sessionId\":\"session-first\"}",
    };
    try sessions.handleNewLibfxSession(&state, alloc, &first_msg);

    var worker = LibfxPromptWorker{
        .state = &state,
        .expected_session_id = "session-first",
    };
    defer worker.wakeAndAbort();
    const thread = try std.Thread.spawn(.{}, LibfxPromptWorker.run, .{&worker});
    var attached = false;
    errdefer if (!attached) {
        worker.wakeAndAbort();
        thread.join();
    };
    try attachWaitingPrompt(&state, alloc, &worker, 10, thread);
    attached = true;

    var second_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "libfx/new",
        .params_raw = "{\"sessionId\":\"session-second\"}",
    };
    try sessions.handleNewLibfxSession(&state, alloc, &second_msg);

    try std.testing.expectEqual(@as(?*ActivePrompt, null), state.active_prompt);
    try std.testing.expect(worker.exited.load(.acquire));
    try std.testing.expect(worker.saw_cancel.load(.acquire));
    try std.testing.expect(worker.saw_original_session.load(.acquire));
    try std.testing.expectEqualStrings("session-second", state.active_session.?.session_id);
}

test "libfx/new randomized prompt and session sequence always reaps active prompts before replacement" {
    if (comptime host_target.is_wasm or @import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "libfx-new-seq.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    var state = try sessions.initAcpSessionTestState(alloc, workspace, capture);
    defer state.deinit();
    state.initialized = true;
    state.cfg.minimal_kernel = true;
    state.cfg.allow_acp_mcp = false;
    state.cfg.allow_native_tools = false;

    var init_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "libfx/new",
        .params_raw = "{\"sessionId\":\"seq-0\"}",
    };
    try sessions.handleNewLibfxSession(&state, alloc, &init_msg);
    var current_sid = try alloc.dupe(u8, "seq-0");
    defer alloc.free(current_sid);

    var worker_storage: LibfxPromptWorker = undefined;
    var worker_live = false;
    defer if (worker_live) worker_storage.wakeAndAbort();

    var prng = std.Random.DefaultPrng.init(0x2026_c4e8_319f_70a3);
    const rng = prng.random();
    var next_id: i64 = 2;
    var gen: usize = 1;

    for (0..32) |_| {
        const op = rng.uintLessThan(u8, 4);
        switch (op) {
            0 => {
                // Start a waiting prompt when none is running.
                if (state.active_prompt == null) {
                    worker_storage = .{
                        .state = &state,
                        .expected_session_id = current_sid,
                    };
                    const thread = try std.Thread.spawn(.{}, LibfxPromptWorker.run, .{&worker_storage});
                    errdefer if (state.active_prompt == null) {
                        worker_storage.wakeAndAbort();
                        thread.join();
                    };
                    try attachWaitingPrompt(&state, alloc, &worker_storage, next_id, thread);
                    worker_live = true;
                    next_id += 1;
                }
            },
            1, 2 => {
                // Replace the session through dispatch or handleNewLibfxSession.
                const next_sid = try alloc.print("seq-{d}", .{gen});
                defer alloc.free(next_sid);
                gen += 1;
                const params = try alloc.print("{{\"sessionId\":\"{s}\"}}", .{next_sid});
                defer alloc.free(params);
                var msg = jsonrpc.Message{
                    .id = .{ .integer = next_id },
                    .method = "libfx/new",
                    .params_raw = params,
                };
                next_id += 1;
                const had_prompt = worker_live;
                if (op == 1) {
                    try sessions.handleNewLibfxSession(&state, alloc, &msg);
                } else {
                    try dispatch(&state, alloc, &msg);
                }
                try std.testing.expectEqual(@as(?*ActivePrompt, null), state.active_prompt);
                if (had_prompt) {
                    try std.testing.expect(worker_storage.exited.load(.acquire));
                    try std.testing.expect(worker_storage.saw_cancel.load(.acquire));
                    try std.testing.expect(worker_storage.saw_original_session.load(.acquire));
                    worker_live = false;
                }
                try std.testing.expectEqualStrings(next_sid, state.active_session.?.session_id);
                const duped_sid = try alloc.dupe(u8, next_sid);
                alloc.free(current_sid);
                current_sid = duped_sid;
            },
            else => {
                // Cancel and reap the running prompt before any session change.
                if (state.active_prompt != null) {
                    cancelAndReapActivePrompt(&state);
                    try std.testing.expect(state.active_prompt == null);
                    try std.testing.expect(worker_storage.exited.load(.acquire));
                    worker_live = false;
                }
            },
        }
    }
}

test "cancelAndReapActivePrompt aborts host fetch only when a prompt is active" {
    if (comptime host_target.is_wasm or @import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const Probe = struct {
        aborts: usize = 0,
        cancelled_at_abort: bool = false,
        session: ?*ActiveSessionState = null,

        fn abort(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.aborts += 1;
            const session = self.session.?;
            self.cancelled_at_abort = session.cancel_flag.load(.seq_cst) and session.turn_cancel.load(.seq_cst);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "cancel-reap-abort.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    var state = try sessions.initAcpSessionTestState(alloc, workspace, capture);
    defer state.deinit();
    state.initialized = true;
    state.cfg.minimal_kernel = true;
    state.cfg.allow_acp_mcp = false;
    state.cfg.allow_native_tools = false;
    var probe = Probe{};
    state.cfg.host_fetch_abort = .{ .context = &probe, .abort_fn = Probe.abort };

    var init_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "libfx/new",
        .params_raw = "{\"sessionId\":\"abort-check\"}",
    };
    try sessions.handleNewLibfxSession(&state, alloc, &init_msg);
    probe.session = &state.active_session.?;

    cancelAndReapActivePrompt(&state);
    try std.testing.expectEqual(@as(usize, 0), probe.aborts);

    state.active_session.?.cancel_flag.store(false, .seq_cst);
    state.active_session.?.turn_cancel.store(false, .seq_cst);
    var worker = LibfxPromptWorker{
        .state = &state,
        .expected_session_id = "abort-check",
    };
    defer worker.wakeAndAbort();
    const thread = try std.Thread.spawn(.{}, LibfxPromptWorker.run, .{&worker});
    var attached = false;
    errdefer if (!attached) {
        worker.wakeAndAbort();
        thread.join();
    };
    try attachWaitingPrompt(&state, alloc, &worker, 2, thread);
    attached = true;

    cancelAndReapActivePrompt(&state);
    try std.testing.expectEqual(@as(usize, 1), probe.aborts);
    try std.testing.expect(probe.cancelled_at_abort);
    try std.testing.expectEqual(@as(?*ActivePrompt, null), state.active_prompt);
    try std.testing.expect(worker.exited.load(.acquire));
}

test "makeCredentialForRoute uses only explicit override in minimal kernel" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FX_DISABLE_KEYCHAIN", "1");
    try env_map.put("VERCEL_OIDC_TOKEN", "ambient-oidc-placeholder");
    try env_map.put("AI_GATEWAY_API_KEY", "ambient-gateway-placeholder");
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();

    var state = ServerState{
        .alloc = alloc,
        .cfg = prompt_handler.testServerConfig(),
        .writer = jsonrpc.Writer.initCallback(null, discardReply),
    };
    state.cfg.auth_mode = .local;
    state.cfg.provider_auth_mode = .host_managed;
    const transport = state.cfg.gateway_provider.oauth_transport;

    state.cfg.minimal_kernel = true;
    state.cfg.credential_override = null;
    try std.testing.expectError(error.ProviderCredentialUnavailable, makeCredentialForRoute(&state, alloc, transport, .gateway, null));
    try std.testing.expectError(error.ProviderCredentialUnavailable, makeCredentialForRoute(&state, alloc, transport, .gateway, .ai_gateway_api_key));

    state.cfg.credential_override = "explicit-gateway-placeholder";
    var explicit = try makeCredentialForRoute(&state, alloc, transport, .gateway, null);
    defer explicit.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.ai_gateway_api_key, explicit.source);
    try std.testing.expectEqualStrings("explicit-gateway-placeholder", explicit.token);

    state.cfg.minimal_kernel = false;
    state.cfg.credential_override = null;
    var oidc = try makeCredentialForRoute(&state, alloc, transport, .gateway, null);
    defer oidc.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.vercel_oidc_token, oidc.source);
    try std.testing.expectEqualStrings("ambient-oidc-placeholder", oidc.token);

    _ = env_map.swapRemove("VERCEL_OIDC_TOKEN");
    state.cfg.minimal_kernel = true;
    try std.testing.expectError(error.ProviderCredentialUnavailable, makeCredentialForRoute(&state, alloc, transport, .gateway, null));

    state.cfg.minimal_kernel = false;
    var api_key = try makeCredentialForRoute(&state, alloc, transport, .gateway, null);
    defer api_key.deinit(alloc);
    try std.testing.expectEqual(types.CredentialSource.ai_gateway_api_key, api_key.source);
    try std.testing.expectEqualStrings("ambient-gateway-placeholder", api_key.token);
}
